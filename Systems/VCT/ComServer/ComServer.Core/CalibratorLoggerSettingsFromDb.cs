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

        /*  MBA-1071: the network-logger list is loaded at sign-in and re-read on a timer (RefreshNetworkLoggers), from
            two threads, so it is guarded. networkLoadedFor is the calibrator whose loggers settings.Tunnels holds now
            (null = none loaded); networkLoadFailing keeps a database outage from logging on every refresh. */
        private static readonly object NetworkLock = new object();
        private static string networkLoadedFor;
        private static bool networkLoadFailing;

        /// <summary>
        /// MBA-1071: replaces the in-memory "DB ..." network tunnels with this calibrator's network loggers. The
        /// rediscovery pass dials every configured network tunnel that has no link yet, so the loggers are connected
        /// within one pass - at startup, after the calibrator signs in, or after they save a logger in the app (the
        /// refresh timer). A link already open to a logger that is no longer this calibrator's stays open until it
        /// drops or the server restarts. Logs only when the list or the calibrator changed.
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

            lock (NetworkLock)
            {
                var sameCalibrator = string.Equals(networkLoadedFor, email, StringComparison.OrdinalIgnoreCase);
                var before = DescribeNetworkLoggers(settings.Tunnels);
                var skipped = new List<string>();
                var replaced = DatabaseTunnels.Replace(settings.Tunnels, loggers, skipped.Add);
                var after = DescribeNetworkLoggers(replaced);

                var wasFailing = networkLoadFailing;
                networkLoadFailing = false;
                if (sameCalibrator && before.SequenceEqual(after))
                {
                    if (wasFailing)
                    {
                        VCT.Libs.Trace.Tracer.Info("[DB->HW] Network loggers for {0} read again; unchanged.", email);
                    }
                    return; // the usual refresh: nothing changed, keep the tunnels (and their links) as they are
                }

                settings.Tunnels = replaced;
                networkLoadedFor = email;

                foreach (var msg in skipped)
                {
                    VCT.Libs.Trace.Tracer.Info("[DB->HW] Network {0}.", msg);
                }

                VCT.Libs.Trace.Tracer.Info(
                    "[DB->HW] Network loggers for {0}: {1}", email, after.Count == 0 ? "none" : string.Join(", ", after));

                var dropped = before.Select(MabaIdOf).Except(after.Select(MabaIdOf)).ToList();
                if (dropped.Count > 0)
                {
                    VCT.Libs.Trace.Tracer.Info(
                        "[DB->HW] No longer this calibrator's: {0}. An open link to them stays until it drops or the server restarts.",
                        string.Join(", ", dropped));
                }
            }
        }

        /// <summary>
        /// MBA-1071 (review of #129): the network loggers could not be read for <paramref name="email"/>. If the
        /// tunnels belong to another calibrator (a sign-in whose load failed) they are dropped, so this station does
        /// not keep dialling, and holding, a colleague's single-client logger; the refresh timer retries. If they are
        /// this calibrator's own (a database blip on a refresh) they are kept.
        /// </summary>
        private static void OnNetworkLoadFailed(VCTSettings settings, string email, string reason)
        {
            lock (NetworkLock)
            {
                var current = DescribeNetworkLoggers(settings.Tunnels);
                var ownedByOther = current.Count > 0
                    && !string.Equals(networkLoadedFor, email, StringComparison.OrdinalIgnoreCase);
                if (ownedByOther)
                {
                    settings.Tunnels = DatabaseTunnels.Replace(settings.Tunnels, null);
                    VCT.Libs.Trace.Tracer.Info(
                        "[DB->HW] Could not read the network loggers for {0} ({1}). {2}'s network loggers are no longer dialled: {3}. Retrying on the next refresh.",
                        email ?? "(nobody signed in)", reason, networkLoadedFor, string.Join(", ", current.Select(MabaIdOf)));
                    networkLoadedFor = null;
                }
                else if (!networkLoadFailing)
                {
                    VCT.Libs.Trace.Tracer.Info(
                        "[DB->HW] Could not read the network loggers for {0} ({1}); {2}. Retrying on the next refresh.",
                        email ?? "(nobody signed in)", reason, current.Count == 0 ? "none dialled" : "keeping " + string.Join(", ", current.Select(MabaIdOf)));
                }

                networkLoadFailing = true;
            }
        }

        /// <summary>"MABA-no host:port" for each database tunnel, in order.</summary>
        private static List<string> DescribeNetworkLoggers(Tunnel[] tunnels)
        {
            return (tunnels ?? new Tunnel[0]).Where(DatabaseTunnels.IsFromDatabase)
                .Select(t => t.Name.Substring(DatabaseTunnels.NamePrefix.Length) + " " + t.TcpClientAddress + ":" + t.TcpClientPort)
                .ToList();
        }

        private static string MabaIdOf(string described)
        {
            var space = described.IndexOf(' ');
            return space < 0 ? described : described.Substring(0, space);
        }

        /// <summary>
        /// MBA-1071 (review of #129): re-reads the signed-in calibrator's network loggers. Called on a timer by the
        /// ComServer, so a logger the calibrator saves in the app after signing in is dialled without a restart or a
        /// new sign-in. Quiet unless the list changes. Serial settings are not touched.
        /// </summary>
        public static void RefreshNetworkLoggers(VCTSettings settings)
        {
            if (settings == null || IsExplicitlyDisabled())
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
                    ApplyNetworkLoggers(conn, email, settings);
                }
            }
            catch (Exception ex)
            {
                OnNetworkLoadFailed(settings, email, ex.Message);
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
                OnNetworkLoadFailed(settings, email, "no SQL connection string");
                return;
            }

            var networkHandled = false;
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
                        OnNetworkLoadFailed(settings, email, ex.Message);
                    }
                    networkHandled = true;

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
                if (!networkHandled)
                {
                    OnNetworkLoadFailed(settings, email, ex.Message); // the database could not be opened
                }
                VCT.Libs.Trace.Tracer.Info("[DB->HW] Failed to load/apply calibrator logger settings: {0}", ex.Message);
            }
        }
    }
}
