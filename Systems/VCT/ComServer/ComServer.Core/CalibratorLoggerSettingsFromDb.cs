using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.Common;
using System.Data.SqlClient;
using Maba.DAL.BaseDAL;
using Maba.VCT.Core.Settings;

namespace Maba.VCT.CommServer.Core
{
    /// <summary>
    /// Loads this station's network loggers from SQL (dbo.GetStationNetworkLoggers, MBA-1071) into in-memory tunnels
    /// of <see cref="VCTSettings"/>: at startup, before hardware opens, and on a timer.
    /// <para>
    /// MBA-1129: it no longer applies a saved COM port to the serial tunnel. No station ever used that port (Jira
    /// 39336): it was read only with a calibrator e-mail, which a station does not have at startup, and a sign-in
    /// applied it after the serial ports were already open - its only effect was to claim that port, so rediscovery
    /// skipped it. VCT finds serial loggers itself (<c>*IDN?</c> on every port); one that does not answer is pinned by
    /// hand with a serial tunnel in the station's <c>VCT.json</c>.
    /// </para>
    /// </summary>
    public static class CalibratorLoggerSettingsFromDb
    {
        private static string GetConnectionString()
        {
            return ConfigurationManager.ConnectionStrings["KyulanSyncDB"]?.ConnectionString
                ?? ConfigurationManager.ConnectionStrings["REMOTE_DATABASE_URL"]?.ConnectionString;
        }

        private static bool IsExplicitlyDisabled()
        {
            var v = ConfigurationManager.AppSettings["SkipCalibratorLoggerFromDatabase"];
            return string.Equals(v, "true", StringComparison.OrdinalIgnoreCase)
                || string.Equals(v, "1", StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>
        /// MBA-1071: the network-logger list is loaded at startup and on a timer (RefreshNetworkLoggers), from two
        /// threads. What a result does to the tunnels - and that one arriving after the server stopped is ignored - is
        /// decided by <see cref="NetworkLoggerLoads"/> (VCT.Core, unit-tested). One per server start, so a stop/start
        /// in the same process starts from a clean state. The list is this station's, so its owner key is the station
        /// name, not the signed-in calibrator.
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
            LoadNetworkLoggers(station =>
            {
                using (var cmd = new SqlCommand("dbo.GetStationNetworkLoggers", conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.CommandTimeout = NetworkLoggersQueryTimeoutSeconds;
                    cmd.Parameters.Add("@WorkstationName", SqlDbType.NVarChar, 128).Value = station;
                    return cmd.ExecuteReader();
                }
            }, settings, loads);
        }

        /// <summary>
        /// MBA-1079: the same list on a station in relay mode (no connection string), read through the station app. At
        /// startup nobody has signed in yet, so the first read usually fails ("no session") and is logged once; the
        /// refresh timer reads it again, and the first read after a sign-in fills it.
        /// </summary>
        private static void LoadNetworkLoggersThroughStationApp(VCTSettings settings, NetworkLoggerLoads loads)
        {
            LoadNetworkLoggers(
                station => StationAppReader.Read(
                    "stationNetworkLoggers",
                    new Dictionary<string, object> { ["workstationName"] = station },
                    TimeSpan.FromSeconds(StationAppQueryTimeoutSeconds)),
                settings,
                loads);
        }

        // the relay adds the trip to the server; still inside a refresh interval
        private const int StationAppQueryTimeoutSeconds = 25;

        private static void LoadNetworkLoggers(Func<string, DbDataReader> open, VCTSettings settings, NetworkLoggerLoads loads)
        {
            var station = Environment.MachineName;
            try
            {
                var loggers = new List<KeyValuePair<string, string>>();
                using (var r = open(station))
                {
                    while (r.Read())
                    {
                        loggers.Add(new KeyValuePair<string, string>(r["MabaID"] as string, r["IP"] as string));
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
        /// leaves the list. Quiet unless the list changes. The timer starts after the startup load and never overlaps
        /// itself, so two reads of the list never race.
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
                if (StationAppReader.IsActive) LoadNetworkLoggersThroughStationApp(settings, loads);
                else loads.Failed(settings, Environment.MachineName, "no SQL connection string");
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
        /// The startup load: this station's network loggers, before hardware opens, so the first pass dials them.
        /// Serial tunnels stay as <c>VCT.json</c> has them (MBA-1129: no COM port is read from the database).
        /// </summary>
        public static void LoadNetworkLoggersAtStartup(VCTSettings settings, NetworkLoggerLoads networkLoads)
        {
            if (settings == null || networkLoads == null)
            {
                return;
            }

            if (IsExplicitlyDisabled())
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] SkipCalibratorLoggerFromDatabase is set; no network loggers from the database.");
                return;
            }

            var cs = GetConnectionString();
            if (string.IsNullOrEmpty(cs))
            {
                if (StationAppReader.IsActive)
                {
                    VCT.Libs.Trace.Tracer.Info("[DB->HW] No SQL connection string: this station's network loggers come through the station app ({0}).", StationAppReader.BaseUrl);
                    LoadNetworkLoggersThroughStationApp(settings, networkLoads);
                    return;
                }
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No SQL connection string; cannot load this station's network loggers.");
                networkLoads.Failed(settings, Environment.MachineName, "no SQL connection string");
                return;
            }

            try
            {
                using (var conn = new SqlConnection(cs))
                {
                    conn.Open();
                    LoadNetworkLoggers(conn, settings, networkLoads);
                }
            }
            catch (Exception ex)
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] Failed to load this station's network loggers: {0}", ex.Message);
                networkLoads.Failed(settings, Environment.MachineName, ex.Message);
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
    }
}
