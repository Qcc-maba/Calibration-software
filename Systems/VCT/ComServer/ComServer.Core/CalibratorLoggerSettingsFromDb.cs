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
        /// MBA-1071: the network-logger list is loaded at sign-in and re-read on a timer (RefreshNetworkLoggers), from
        /// two threads. Which result wins - and that a result read for a calibrator who is no longer signed in, or
        /// after the server stopped, is ignored - is decided by <see cref="NetworkLoggerLoads"/> (VCT.Core,
        /// unit-tested). One per server start, so a stop/start in the same process starts from a clean state.
        /// </summary>
        public static NetworkLoggerLoads CreateNetworkLoads()
        {
            return new NetworkLoggerLoads(GetCalibratorEmail, msg => VCT.Libs.Trace.Tracer.Info("[DB->HW] {0}", msg));
        }

        // one query; connect (15 s) plus this fits well inside a refresh interval
        private const int NetworkLoggersQueryTimeoutSeconds = 10;

        /// <summary>
        /// MBA-1071: replaces the in-memory "DB ..." network tunnels with this calibrator's network loggers. The
        /// rediscovery pass dials every configured network tunnel that has no link yet, so the loggers are connected
        /// within one pass - at startup, after the calibrator signs in, or after they save a logger in the app (the
        /// refresh timer). A link already open to a logger that is no longer this calibrator's stays open until it
        /// drops or the server restarts.
        /// </summary>
        private static void ApplyNetworkLoggers(SqlConnection conn, string email, VCTSettings settings, NetworkLoggerLoads loads)
        {
            var loggers = new List<KeyValuePair<string, string>>();
            using (var cmd = new SqlCommand(OwnedNetworkLoggersSql, conn))
            {
                cmd.CommandTimeout = NetworkLoggersQueryTimeoutSeconds;
                cmd.Parameters.Add("@Email", SqlDbType.NVarChar, 100).Value = email;
                using (var r = cmd.ExecuteReader())
                {
                    while (r.Read())
                    {
                        loggers.Add(new KeyValuePair<string, string>(r["MabaID"] as string, r["IP"] as string));
                    }
                }
            }

            loads.Loaded(settings, email, loggers);
        }

        /// <summary>See <see cref="NetworkLoggerLoads.Failed"/>. No <paramref name="loads"/>: network loggers are not handled.</summary>
        private static void OnNetworkLoadFailed(VCTSettings settings, string email, string reason, NetworkLoggerLoads loads)
        {
            loads?.Failed(settings, email, reason);
        }

        /// <summary>
        /// MBA-1071 (review of #129): re-reads the signed-in calibrator's network loggers. Called on a timer by the
        /// ComServer, so a logger the calibrator saves in the app after signing in is dialled without a restart or a
        /// new sign-in. Quiet unless the list changes. Serial settings are not touched.
        /// </summary>
        public static void RefreshNetworkLoggers(VCTSettings settings, NetworkLoggerLoads loads)
        {
            if (settings == null || loads == null || IsExplicitlyDisabled())
            {
                return;
            }

            var email = GetCalibratorEmail();
            var cs = GetConnectionString();
            if (string.IsNullOrEmpty(email) || string.IsNullOrEmpty(cs))
            {
                return;
            }

            try
            {
                using (var conn = new SqlConnection(cs))
                {
                    conn.Open();
                    ApplyNetworkLoggers(conn, email, settings, loads);
                }
            }
            catch (Exception ex)
            {
                OnNetworkLoadFailed(settings, email, ex.Message, loads);
            }
        }

        /// <summary>
        /// If the calibrator is known and DB is reachable: loads their network loggers (MBA-1071), and updates the first
        /// serial tunnel with COM port and baud from DB.
        /// </summary>
        public static void TryApplyToVctSettings(VCTSettings settings, NetworkLoggerLoads loads)
        {
            if (settings == null)
            {
                return;
            }

            if (IsExplicitlyDisabled())
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] SkipCalibratorLoggerFromDatabase is set; using VCT.json only "
                    + "(serial settings from VCT.json, no network loggers from the database).");
                return;
            }

            var email = GetCalibratorEmail();
            if (string.IsNullOrEmpty(email))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No CalibratorUserEmail (appSettings or CALIBRATOR_USER_EMAIL); serial from VCT.json only.");
                return; // only before anyone signs in: CalibratorSession never goes back to no e-mail, so nothing to drop
            }

            var cs = GetConnectionString();
            if (string.IsNullOrEmpty(cs))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No SQL connection string; cannot load calibrator loggers.");
                OnNetworkLoadFailed(settings, email, "no SQL connection string", loads);
                return;
            }

            var networkHandled = false;
            try
            {
                using (var conn = new SqlConnection(cs))
                {
                    conn.Open();

                    if (loads != null)
                    {
                        try
                        {
                            ApplyNetworkLoggers(conn, email, settings, loads);
                        }
                        catch (Exception ex)
                        {
                            // the serial part below must still run
                            OnNetworkLoadFailed(settings, email, ex.Message, loads);
                        }
                    }
                    networkHandled = true;

                    if (settings.Tunnels == null || settings.Tunnels.Length == 0)
                    {
                        return;
                    }

                    var station = Environment.MachineName;
                    ComLoggerRow picked;
                    try
                    {
                        picked = ReadComLogger(conn, email, station);
                    }
                    catch (SqlException ex) when (IsUnknownParameterError(ex.Number))
                    {
                        // MBA-1122: a database without the per-station port yet; the logger row, as before
                        VCT.Libs.Trace.Tracer.Info("[DB->HW] GetLogersConfiguredByCalibrator has no @WorkstationName yet; "
                            + "reading the port from the logger row.");
                        picked = ReadComLogger(conn, email, null);
                    }

                    int? loggerDeviceId = picked?.LoggerDeviceId;
                    string comPort = picked?.ComPort;
                    string protocol = picked?.Protocol;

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
                        "[DB->HW] Applied logger from DB for {0}: protocol={1}, port={2} ({4}), baud={3} (GetLogersConfiguredByCalibrator + GetAllCalibrationDevices).",
                        email,
                        protocol,
                        comPort,
                        baud,
                        picked.SavedOnStation ? "saved on " + station : "logger row");
                }
            }
            catch (Exception ex)
            {
                if (!networkHandled)
                {
                    OnNetworkLoadFailed(settings, email, ex.Message, loads); // the database could not be opened
                }
                VCT.Libs.Trace.Tracer.Info("[DB->HW] Failed to load/apply calibrator logger settings: {0}", ex.Message);
            }
        }

        /// <summary>
        /// MBA-1122 (review of #159): whether a call failed only because the procedure does not have a parameter yet -
        /// 8145 "is not a parameter for procedure" (an unknown name: what an older GetLogersConfiguredByCalibrator
        /// raises for @WorkstationName) or 8144 "too many arguments specified".
        /// </summary>
        public static bool IsUnknownParameterError(int sqlErrorNumber)
        {
            return sqlErrorNumber == 8145 || sqlErrorNumber == 8144;
        }

        private sealed class ComLoggerRow
        {
            public int LoggerDeviceId;
            public string ComPort;
            public string Protocol;
            public bool SavedOnStation;
        }

        /// <summary>
        /// The serial logger whose port this station opens: the first COM logger the calibrator owns, preferring one
        /// whose port was saved on this station (MBA-1122, <c>PortSavedOnStation</c>). A COM port belongs to the PC the
        /// logger is plugged into; with no <paramref name="station"/>, or a database without the per-station port, the
        /// port is the one on the logger row, as before. Null when the calibrator owns no COM logger.
        /// </summary>
        private static ComLoggerRow ReadComLogger(SqlConnection conn, string email, string station)
        {
            ComLoggerRow first = null;
            using (var cmd = new SqlCommand("dbo.GetLogersConfiguredByCalibrator", conn))
            {
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.Add("@LoggedInUserEmail", SqlDbType.NVarChar, 256).Value = email;
                if (!string.IsNullOrWhiteSpace(station))
                {
                    cmd.Parameters.Add("@WorkstationName", SqlDbType.NVarChar, 128).Value = station;
                }

                using (var r = cmd.ExecuteReader())
                {
                    var savedOnStationOrdinal = -1;
                    for (var i = 0; i < r.FieldCount; i++)
                    {
                        if (string.Equals(r.GetName(i), "PortSavedOnStation", StringComparison.OrdinalIgnoreCase))
                        {
                            savedOnStationOrdinal = i;
                        }
                    }

                    while (r.Read())
                    {
                        if (r.IsDBNull(r.GetOrdinal("LoggerMeasurementDeviceId")))
                        {
                            continue;
                        }

                        var proto = r["CommunicationProtocol"] as string;
                        var details = r["CommunicationDetails"] as string;
                        if (!IsComProtocol(proto) || !LooksLikeComPort(details))
                        {
                            continue;
                        }

                        var row = new ComLoggerRow
                        {
                            LoggerDeviceId = r.GetInt32(r.GetOrdinal("LoggerMeasurementDeviceId")),
                            ComPort = details.Trim().ToUpperInvariant(),
                            Protocol = proto,
                            SavedOnStation = savedOnStationOrdinal >= 0
                                && !r.IsDBNull(savedOnStationOrdinal)
                                && Convert.ToBoolean(r.GetValue(savedOnStationOrdinal)),
                        };
                        if (row.SavedOnStation)
                        {
                            return row;
                        }
                        if (first == null)
                        {
                            first = row;
                        }
                    }
                }
            }
            return first;
        }
    }
}
