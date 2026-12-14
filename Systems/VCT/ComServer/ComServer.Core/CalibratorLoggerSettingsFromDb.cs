using System;
using System.Collections.Generic;
using System.Configuration;
using System.Linq;
using System.Data;
using System.Data.SqlClient;
using System.Text.RegularExpressions;
using Maba.VCT.ComLayer;
using Maba.VCT.Core.Settings;

namespace Maba.VCT.CommServer.Core
{
    /// <summary>
    /// On ComServer startup, loads logger communication settings assigned to a calibrator from SQL
    /// (dbo.GetLogersConfiguredByCalibrator — same assignments written by dbo.AssignMeasurmentDevicesToCalibrator)
    /// and applies them to the serial <see cref="Tunnel"/> in <see cref="VCTSettings"/> before hardware opens.
    /// </summary>
    public static class CalibratorLoggerSettingsFromDb
    {
        private static string GetConnectionString()
        {
            return ConfigurationManager.ConnectionStrings["KyulanSyncDB"]?.ConnectionString
                ?? ConfigurationManager.ConnectionStrings["REMOTE_DATABASE_URL"]?.ConnectionString;
        }

        private static string GetCalibratorEmail()
        {
            /*  The signed-in user wins. It arrives from the web app over the WebSocket (see
                CalibratorSession) and is the only source that is correct when two technicians
                share a station. The settings below are the fallback for runs with no UI at all:
                a Windows service, or --dump-calibrator-loggers from the command line. */
            var fromSession = Maba.VCT.Common.CalibratorSession.Email;
            if (!string.IsNullOrWhiteSpace(fromSession))
            {
                return fromSession;
            }

            var fromConfig = ConfigurationManager.AppSettings["CalibratorUserEmail"];
            if (!string.IsNullOrWhiteSpace(fromConfig))
            {
                return fromConfig.Trim();
            }

            var fromEnv = Environment.GetEnvironmentVariable("CALIBRATOR_USER_EMAIL");
            return string.IsNullOrWhiteSpace(fromEnv) ? null : fromEnv.Trim();
        }

        private static bool IsExplicitlyDisabled()
        {
            var v = ConfigurationManager.AppSettings["SkipCalibratorLoggerFromDatabase"];
            return string.Equals(v, "true", StringComparison.OrdinalIgnoreCase)
                || string.Equals(v, "1", StringComparison.OrdinalIgnoreCase);
        }

        private static bool IsComProtocol(string protocol)
        {
            if (string.IsNullOrWhiteSpace(protocol))
            {
                return false;
            }

            var p = protocol.Trim();
            return p.Equals("COM", StringComparison.OrdinalIgnoreCase)
                || p.IndexOf("serial", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private static bool LooksLikeComPort(string details)
        {
            if (string.IsNullOrWhiteSpace(details))
            {
                return false;
            }

            return Regex.IsMatch(details.Trim(), @"^COM\d+$", RegexOptions.IgnoreCase);
        }

        private static int ParseBaudFromConnection(string connection)
        {
            if (string.IsNullOrWhiteSpace(connection))
            {
                return 9600;
            }

            var m = Regex.Match(connection, @"\d+");
            if (!m.Success || !int.TryParse(m.Value, out var baud) || baud <= 0)
            {
                return 9600;
            }

            return baud;
        }

        /// <summary>
        /// MBA-1071: the network loggers this calibrator owns - the ones they were the last to save in the app's logger
        /// setup (SensorToLoggerRelation.UpdateUserID, last save wins since MBA-1056) with Connection 'IP' and their
        /// address in MeasurementDevices.IP. Relations with no owner (saved before MBA-902) are left out on purpose:
        /// the logger setup popup shows them to everyone, but every station would then dial the same logger.
        /// </summary>
        private const string OwnedNetworkLoggersSql = @"
SELECT DISTINCT md.MabaID, LTRIM(RTRIM(md.IP)) AS IP
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON mc.Id = md.MainClassId AND mc.NameEnglish = 'Data logger'
JOIN dbo.SensorToLoggerRelation AS srl ON srl.LoggerMeasurementDeviceId = md.ID AND srl.IsDeleted = 0
JOIN dbo.GetSourceFilterByEmail(@Email) AS u ON u.UserId = srl.UpdateUserID
WHERE md.IsDeleted = 0
  AND LTRIM(RTRIM(md.[Connection])) = 'IP'
  AND NULLIF(LTRIM(RTRIM(md.IP)), '') IS NOT NULL
ORDER BY md.MabaID;";

        /// <summary>
        /// MBA-1071: replaces the in-memory "DB ..." network tunnels with this calibrator's network loggers. The
        /// rediscovery pass dials every configured network tunnel that has no link yet, so the loggers are connected
        /// within one pass - at startup, or after the calibrator signs in. A link already open to a logger that is no
        /// longer this calibrator's (another one signed in) stays open until it drops or the server restarts.
        /// </summary>
        private static void ApplyNetworkLoggers(SqlConnection conn, string email, VCTSettings settings)
        {
            var loggers = new List<KeyValuePair<string, string>>();
            using (var cmd = new SqlCommand(OwnedNetworkLoggersSql, conn))
            {
                cmd.Parameters.Add("@Email", SqlDbType.NVarChar, 100).Value = email;
                using (var r = cmd.ExecuteReader())
                {
                    while (r.Read())
                    {
                        loggers.Add(new KeyValuePair<string, string>(r["MabaID"] as string, r["IP"] as string));
                    }
                }
            }

            var before = (settings.Tunnels ?? new Tunnel[0]).Where(DatabaseTunnels.IsFromDatabase).Select(t => t.Name).ToList();
            settings.Tunnels = DatabaseTunnels.Replace(
                settings.Tunnels, loggers, msg => VCT.Libs.Trace.Tracer.Info("[DB->HW] Network {0}.", msg));
            var after = settings.Tunnels.Where(DatabaseTunnels.IsFromDatabase).ToList();

            VCT.Libs.Trace.Tracer.Info(
                "[DB->HW] Network loggers for {0}: {1}",
                email,
                after.Count == 0
                    ? "none"
                    : string.Join(", ", after.Select(t => t.Name.Substring(DatabaseTunnels.NamePrefix.Length) + " " + t.TcpClientAddress + ":" + t.TcpClientPort)));

            var dropped = before.Except(after.Select(t => t.Name)).ToList();
            if (dropped.Count > 0)
            {
                VCT.Libs.Trace.Tracer.Info(
                    "[DB->HW] No longer this calibrator's: {0}. An open link to them stays until it drops or the server restarts.",
                    string.Join(", ", dropped.Select(n => n.Substring(DatabaseTunnels.NamePrefix.Length))));
            }
        }

        /// <summary>
        /// If the calibrator is known and DB is reachable: loads their network loggers (MBA-1071), and updates the first
        /// serial tunnel with COM port and baud from DB.
        /// </summary>
        public static void TryApplyToVctSettings(VCTSettings settings)
        {
            if (settings == null)
            {
                return;
            }

            if (IsExplicitlyDisabled())
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] SkipCalibratorLoggerFromDatabase is set; using VCT.json serial settings only.");
                return;
            }

            var email = GetCalibratorEmail();
            if (string.IsNullOrEmpty(email))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No CalibratorUserEmail (appSettings or CALIBRATOR_USER_EMAIL); serial from VCT.json only.");
                return;
            }

            var cs = GetConnectionString();
            if (string.IsNullOrEmpty(cs))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No SQL connection string; cannot load calibrator loggers.");
                return;
            }

            try
            {
                using (var conn = new SqlConnection(cs))
                {
                    conn.Open();

                    try
                    {
                        ApplyNetworkLoggers(conn, email, settings);
                    }
                    catch (Exception ex)
                    {
                        // the serial part below must still run
                        VCT.Libs.Trace.Tracer.Info("[DB->HW] Failed to load network loggers for {0}: {1}", email, ex.Message);
                    }

                    if (settings.Tunnels == null || settings.Tunnels.Length == 0)
                    {
                        return;
                    }

                    int? loggerDeviceId = null;
                    string comPort = null;
                    string protocol = null;

                    using (var cmd = new SqlCommand("dbo.GetLogersConfiguredByCalibrator", conn))
                    {
                        cmd.CommandType = CommandType.StoredProcedure;
                        cmd.Parameters.Add("@LoggedInUserEmail", SqlDbType.NVarChar, 256).Value = email;

                        using (var r = cmd.ExecuteReader())
                        {
                            while (r.Read())
                            {
                                if (r.IsDBNull(r.GetOrdinal("LoggerMeasurementDeviceId")))
                                {
                                    continue;
                                }

                                var id = r.GetInt32(r.GetOrdinal("LoggerMeasurementDeviceId"));
                                var proto = r["CommunicationProtocol"] as string;
                                var details = r["CommunicationDetails"] as string;

                                if (!IsComProtocol(proto) || !LooksLikeComPort(details))
                                {
                                    continue;
                                }

                                loggerDeviceId = id;
                                comPort = details.Trim().ToUpperInvariant();
                                protocol = proto;
                                break;
                            }
                        }
                    }

                    if (loggerDeviceId == null || comPort == null)
                    {
                        VCT.Libs.Trace.Tracer.Info(
                            "[DB->HW] No COM logger in GetLogersConfiguredByCalibrator for {0}; serial from VCT.json.",
                            email);
                        return;
                    }

                    var baud = 9600;
                    using (var cmd2 = new SqlCommand("dbo.GetAllCalibrationDevices", conn))
                    {
                        cmd2.CommandType = CommandType.StoredProcedure;
                        cmd2.Parameters.Add("@CalibrationDeviceId", SqlDbType.Int).Value = loggerDeviceId.Value;

                        using (var r2 = cmd2.ExecuteReader())
                        {
                            if (r2.Read())
                            {
                                var ord = r2.GetOrdinal("Connection");
                                var connectionStr = r2.IsDBNull(ord) ? null : r2.GetString(ord);
                                baud = ParseBaudFromConnection(connectionStr);
                            }
                        }
                    }

                    var tunnel = Array.Find(settings.Tunnels, t => !string.IsNullOrEmpty(t.SerialPortName));
                    if (tunnel == null)
                    {
                        VCT.Libs.Trace.Tracer.Info("[DB->HW] No serial tunnel in VCT.json; cannot apply DB COM settings.");
                        return;
                    }

                    tunnel.SerialPortName = comPort;
                    tunnel.SerialBaudRate = baud;

                    VCT.Libs.Trace.Tracer.Info(
                        "[DB->HW] Applied logger from DB for {0}: protocol={1}, port={2}, baud={3} (GetLogersConfiguredByCalibrator + GetAllCalibrationDevices).",
                        email,
                        protocol,
                        comPort,
                        baud);
                }
            }
            catch (Exception ex)
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] Failed to load/apply calibrator logger settings: {0}", ex.Message);
            }
        }
    }
}
