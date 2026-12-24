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
        /// MBA-1071: the network-logger list is loaded at startup, at sign-in and on a timer (RefreshNetworkLoggers),
        /// from two threads. What a result does to the tunnels - and that one arriving after the server stopped is
        /// ignored - is decided by <see cref="NetworkLoggerLoads"/> (VCT.Core, unit-tested). One per server start, so a
        /// stop/start in the same process starts from a clean state. The list is this station's, so its owner key is
        /// the station name, not the signed-in calibrator.
        /// </summary>
        public static NetworkLoggerLoads CreateNetworkLoads()
        {
            return new NetworkLoggerLoads(() => Environment.MachineName, msg => VCT.Libs.Trace.Tracer.Info("[DB->HW] {0}", msg));
        }

        // one query; connect (15 s) plus this fits well inside a refresh interval
        private const int NetworkLoggersQueryTimeoutSeconds = 10;

        /// <summary>
        /// MBA-1071: replaces the in-memory "DB ..." network tunnels with the network loggers last set up on this station
        /// (dbo.GetStationNetworkLoggers, by Environment.MachineName - the name the app saves with, MBA-1122), read on
        /// <paramref name="conn"/> (open). Whoever is signed in does not matter: one calibrator account is often on several
        /// stations at once (Nofar, Jira 39310), so a sign-in does not reload it. The rediscovery pass dials every
        /// configured network tunnel that has no link yet, and closes the link of a logger that left the list (set up on
        /// another station since), so the new station can connect to it.
        /// </summary>
        private static void LoadNetworkLoggers(SqlConnection conn, VCTSettings settings, NetworkLoggerLoads loads)
        {
            var station = Environment.MachineName;
            try
            {
                var loggers = new List<KeyValuePair<string, string>>();
                using (var cmd = new SqlCommand("dbo.GetStationNetworkLoggers", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.CommandTimeout = NetworkLoggersQueryTimeoutSeconds;
                    cmd.Parameters.Add("@WorkstationName", SqlDbType.NVarChar, 128).Value = station;
                    using (var r = cmd.ExecuteReader())
                    {
                        while (r.Read())
                        {
                            loggers.Add(new KeyValuePair<string, string>(r["MabaID"] as string, r["IP"] as string));
                        }
                    }
                }

                loads.Loaded(settings, station, loggers);
            }
            catch (Exception ex)
            {
                loads.Failed(settings, station, ex.Message);
            }
        }

        /// <summary>
        /// MBA-1071: re-reads this station's network loggers on its own connection. Called on a timer by the ComServer,
        /// so a logger saved in the app on this station is dialled without a restart, and one set up on another station
        /// leaves the list. Quiet unless the list changes. Serial settings are not touched. The timer starts after the
        /// startup load and never overlaps itself, so two reads of the list never race.
        /// </summary>
        public static void RefreshNetworkLoggers(VCTSettings settings, NetworkLoggerLoads loads)
        {
            if (settings == null || loads == null || IsExplicitlyDisabled())
            {
                return;
            }

            var cs = GetConnectionString();
            if (string.IsNullOrEmpty(cs))
            {
                loads.Failed(settings, Environment.MachineName, "no SQL connection string");
                return;
            }

            try
            {
                using (var conn = new SqlConnection(cs))
                {
                    conn.Open();
                    LoadNetworkLoggers(conn, settings, loads);
                }
            }
            catch (Exception ex)
            {
                loads.Failed(settings, Environment.MachineName, ex.Message);
            }
        }

        /// <summary>
        /// Updates the first serial tunnel with COM port and baud from DB, if the calibrator is known and the DB is
        /// reachable. With <paramref name="networkLoads"/> (startup only, MBA-1071) it first loads this station's network
        /// loggers on the same connection, so an unreachable database costs one connect timeout, not two. A sign-in
        /// passes null: the network list is the station's and does not change with who is signed in (review of #166).
        /// </summary>
        public static void TryApplyToVctSettings(VCTSettings settings, NetworkLoggerLoads networkLoads)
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
            if (networkLoads == null && string.IsNullOrEmpty(email))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No CalibratorUserEmail (appSettings or CALIBRATOR_USER_EMAIL); serial from VCT.json only.");
                return;
            }

            var cs = GetConnectionString();
            if (string.IsNullOrEmpty(cs))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No SQL connection string; cannot load calibrator loggers.");
                networkLoads?.Failed(settings, Environment.MachineName, "no SQL connection string");
                return;
            }

            try
            {
                using (var conn = new SqlConnection(cs))
                {
                    try
                    {
                        conn.Open();
                    }
                    catch (Exception ex)
                    {
                        networkLoads?.Failed(settings, Environment.MachineName, ex.Message);
                        throw; // logged below
                    }

                    if (networkLoads != null)
                    {
                        LoadNetworkLoggers(conn, settings, networkLoads);
                    }

                    if (string.IsNullOrEmpty(email))
                    {
                        VCT.Libs.Trace.Tracer.Info("[DB->HW] No CalibratorUserEmail (appSettings or CALIBRATOR_USER_EMAIL); serial from VCT.json only.");
                        return;
                    }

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
