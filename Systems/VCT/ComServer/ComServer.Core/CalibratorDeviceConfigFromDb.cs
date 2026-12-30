using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.Common;
using System.Data.SqlClient;
using System.Linq;
using Maba.DAL.BaseDAL;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;

namespace Maba.VCT.CommServer.Core
{
    /// <summary>
    /// On ComServer startup, overrides the per-instrument-family measurement configuration
    /// (<see cref="HardwareBL_Settings"/>: scan rate, interval, channels) with the values the
    /// coordinator saved for this station's masters via <c>dbo.AssignMeasurmentDevicesToCalibrator</c>.
    /// <para>
    /// The selector is each family bucket's local <see cref="HardwareBL_DeviceType.Masters"/> MabaID
    /// (e.g. "21-260") — that is what pins THIS station to a specific physical master, so we read the
    /// DB config of exactly that device (<c>dbo.MeasurementDevices.MabaID</c>) and its assigned
    /// sensors/channels (<c>dbo.GetSensorsConfiguredByCalibrator</c>). The BL then drives the
    /// instrument (RATE / INTVL / FUNC-per-channel) from these values.
    /// </para>
    /// <para>
    /// Fail-open: any missing config, unreachable DB, or unmatched master leaves the local
    /// HydraBL_Settings.json values untouched. Nothing is written back to disk — the override is
    /// in-memory for the running process only.
    /// </para>
    /// Connection note: this class does not open links. Serial/GPIB masters use the tunnel from VCT.json;
    /// network (IP) loggers are dialled from their MeasurementDevices.IP address by
    /// <see cref="CalibratorLoggerSettingsFromDb"/> (MBA-1071). A serial logger's port is found by discovery;
    /// no COM port is kept in the database (MBA-1129). Any other protocol is logged and the VCT.json tunnel is kept.
    /// MBA-1129: this writes each family's block only. A unit that runs its own copy of the setup (two units of
    /// one model configured by serial) keeps the page's last Confirm.
    /// </summary>
    public static class CalibratorDeviceConfigFromDb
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

        /// <summary>Maps the DB FlowRate free-text ('איטי'/'מהיר', 'slow'/'fast') to the BL rate enum.</summary>
        private static HardwareBL_DeviceType.MeasurementRates? ParseRate(string flowRate)
        {
            if (string.IsNullOrWhiteSpace(flowRate))
            {
                return null;
            }

            var f = flowRate.Trim();
            if (f.IndexOf("מהיר", StringComparison.Ordinal) >= 0
                || f.IndexOf("fast", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return HardwareBL_DeviceType.MeasurementRates.FAST;
            }

            if (f.IndexOf("איטי", StringComparison.Ordinal) >= 0
                || f.IndexOf("slow", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return HardwareBL_DeviceType.MeasurementRates.SLOW;
            }

            return null;
        }

        /// <summary>Parses "0,1,2,..." lists (one per sensor) into a distinct, ordered channel list.</summary>
        private static List<int> ParseChannels(IEnumerable<string> channelLists)
        {
            var set = new SortedSet<int>();
            foreach (var list in channelLists)
            {
                if (string.IsNullOrWhiteSpace(list))
                {
                    continue;
                }

                foreach (var part in list.Split(','))
                {
                    if (int.TryParse(part.Trim(), out var ch))
                    {
                        set.Add(ch);
                    }
                }
            }

            return set.ToList();
        }

        private static bool IsSerialLikeProtocol(string protocol)
        {
            if (string.IsNullOrWhiteSpace(protocol))
            {
                return false;
            }

            var p = protocol.Trim();
            return p.IndexOf("232", StringComparison.Ordinal) >= 0      // RS-232 / RS-232 + LAN
                || p.IndexOf("serial", StringComparison.OrdinalIgnoreCase) >= 0
                || p.IndexOf("COM", StringComparison.OrdinalIgnoreCase) >= 0
                || p.IndexOf("USB", StringComparison.OrdinalIgnoreCase) >= 0;   // USB-serial adapter
        }

        /// <summary>
        /// For every family bucket that names a local master MabaID, replaces its scan rate, interval
        /// and channel set with the coordinator-saved DB config for that master.
        /// </summary>
        /// <param name="keepWebConfigAfter">
        /// MBA-1113: for a sign-in reload, <see cref="HardwareBL_Settings.CurrentWebConfigStamp"/> when the sign-in
        /// arrived. A family the web app configured after it keeps the page's rate, interval and channels. Null at
        /// startup, where nothing has been configured yet.
        /// </param>
        /// <param name="isCancelled">
        /// MBA-1113 (review of CS #150): true once the server that queued this reload has stopped. Checked just before
        /// each write, so a reload still waiting on SQL never writes into the next start's settings.
        /// </param>
        /// <param name="onFamilyChanged">
        /// MBA-1113 (review of CS #150, round 2): called with a family's name right after the database changed its
        /// rate, interval or channels, before the next family's queries run. A live logger of that family is scanning
        /// with the old channel list until it is re-initialised, and a later family's query can take up to its
        /// command timeout, so the re-init must not wait for the whole load.
        /// </param>
        /// <returns>The families whose rate, interval or channels this changed (empty when none).</returns>
        public static List<string> TryApplyToHardwareSettings(
            HardwareBL_Settings settings, long? keepWebConfigAfter = null, Func<bool> isCancelled = null,
            Action<string> onFamilyChanged = null)
        {
            var changed = new List<string>();
            if (settings == null)
            {
                return changed;
            }

            if (IsExplicitlyDisabled())
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] SkipCalibratorLoggerFromDatabase is set; using HydraBL_Settings.json only.");
                return changed;
            }

            var email = GetCalibratorEmail();
            if (string.IsNullOrEmpty(email))
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No CalibratorUserEmail; measurement config from HydraBL_Settings.json only.");
                return changed;
            }

            var cs = GetConnectionString();
            var throughStationApp = string.IsNullOrEmpty(cs) && StationAppReader.IsActive;
            if (string.IsNullOrEmpty(cs) && !throughStationApp)
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] No SQL connection string; cannot load calibrator device config.");
                return changed;
            }

            // The BL families we can drive, each keyed by the MabaID it declares as its master.
            var buckets = new (string Name, HardwareBL_DeviceType Type)[]
            {
                ("Hydra2", settings.Hydra2type),
                ("Hydra3", settings.Hydra3type),
                ("Agilent", settings.Agilent),
                ("Additel", settings.Additel),
                ("Optidew", settings.Optidew),
                ("TTI22", settings.TTI22),
                ("Instek", settings.Instek),
            };

            try
            {
                SqlConnection conn = null;
                try
                {
                    IDeviceConfigReads reads;
                    if (throughStationApp)
                    {
                        // MBA-1079: relay mode - the same two queries, run at the server for the signed-in calibrator
                        reads = new StationAppDeviceConfigReads();
                    }
                    else
                    {
                        conn = new SqlConnection(cs);
                        conn.Open();
                        reads = new SqlDeviceConfigReads(conn, email);
                    }

                    foreach (var bucket in buckets)
                    {
                        var mabaId = bucket.Type?.Masters?.FirstOrDefault();
                        if (string.IsNullOrWhiteSpace(mabaId))
                        {
                            continue;
                        }

                        if (ApplyBucketFromDb(reads, bucket.Name, mabaId.Trim(), bucket.Type, keepWebConfigAfter, isCancelled))
                        {
                            changed.Add(bucket.Name);
                            NotifyFamilyChanged(onFamilyChanged, bucket.Name);
                        }
                    }
                }
                finally
                {
                    conn?.Dispose();
                }
            }
            catch (Exception ex)
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] Failed to load/apply calibrator device config: {0}", ex.Message);
            }

            return changed;
        }

        /// <summary>
        /// MBA-1113: tells the caller a family changed. Its failure is logged and never stops the remaining families
        /// from loading.
        /// </summary>
        public static void NotifyFamilyChanged(Action<string> onFamilyChanged, string familyName)
        {
            if (onFamilyChanged == null) return;
            try
            {
                onFamilyChanged(familyName);
            }
            catch (Exception ex)
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] {0}: could not request its re-initialisation: {1}", familyName, ex.Message);
            }
        }

        /// <summary>
        /// Writes the database's rate, interval and channels to a family, each one unless, on a sign-in reload, the web
        /// app set that field after the sign-in (MBA-1113, reviews of app #314 and CS #150). The reload runs in the
        /// background, so the page's LoggerConfiguration can be applied while its queries run; the page does not send
        /// it again, so overwriting it would leave the logger on the database's setup. Per field: a SensorsAssociation
        /// sets channels only, and the database still sets the rate and interval. Checked and written under the gate
        /// the web configuration takes, so neither lands between the check and the write.
        /// </summary>
        /// <returns>What the database changed ("rate=SLOW, channels=[5,6,7]"), or null when it changed nothing.</returns>
        public static string ApplyMeasurementConfig(
            string familyName,
            HardwareBL_DeviceType type,
            HardwareBL_DeviceType.MeasurementRates? rate,
            int? interval,
            List<int> channels,
            long? keepWebConfigAfter,
            Func<bool> isCancelled = null)
        {
            lock (HardwareBL_Settings.WebConfigGate)
            {
                if (isCancelled != null && isCancelled())
                {
                    VCT.Libs.Trace.Tracer.Info("[DB->HW] {0}: the server stopped during the reload; nothing applied.", familyName);
                    return null;
                }

                bool KeptForWeb(long stamp) => keepWebConfigAfter.HasValue && stamp > keepWebConfigAfter.Value;
                var applied = new List<string>();
                var kept = new List<string>();

                if (rate.HasValue)
                {
                    if (KeptForWeb(type.RateStamp)) kept.Add("rate");
                    else if (type.MeasurementRate != rate.Value)
                    {
                        type.MeasurementRate = rate.Value;
                        applied.Add("rate=" + rate.Value);
                    }
                }

                if (interval.HasValue && interval.Value > 0)
                {
                    if (KeptForWeb(type.IntervalStamp)) kept.Add("interval");
                    else if (type.Interval != interval.Value)
                    {
                        type.Interval = interval.Value;
                        applied.Add("interval=" + interval.Value);
                    }
                }

                if (channels != null && channels.Count > 0)
                {
                    if (KeptForWeb(type.ChannelsStamp)) kept.Add("channels");
                    else if (!channels.SequenceEqual(type.Channels ?? new List<int>()))
                    {
                        type.Channels = channels;
                        applied.Add("channels=[" + string.Join(",", channels) + "]");
                    }
                }

                if (kept.Count > 0)
                {
                    VCT.Libs.Trace.Tracer.Info(
                        "[DB->HW] {0}: set by the web app after the sign-in, kept: {1}.", familyName, string.Join(", ", kept));
                }

                return applied.Count == 0 ? null : string.Join(", ", applied);
            }
        }

        /// <returns>true when the database changed the family's rate, interval or channels.</returns>
        /// <summary>
        /// MBA-1079: the two reads a family's setup needs - by SQL on a station with a connection string, through the
        /// station app on one in relay mode. Same columns either way.
        /// </summary>
        internal interface IDeviceConfigReads
        {
            /// <summary>The data logger with this MABA number: ID, Model, FlowRate, Interval, Connection, IP.</summary>
            DbDataReader LoggerByMabaId(string mabaId);

            /// <summary>dbo.GetSensorsConfiguredByCalibrator for that logger: SensorMeasurementDeviceId, ChannelList, ...</summary>
            DbDataReader SensorsConfigured(int loggerId);
        }

        private sealed class SqlDeviceConfigReads : IDeviceConfigReads
        {
            private readonly SqlConnection _conn;
            private readonly string _email;

            public SqlDeviceConfigReads(SqlConnection conn, string email)
            {
                _conn = conn;
                _email = email;
            }

            public DbDataReader LoggerByMabaId(string mabaId)
            {
                using (var cmd = new SqlCommand(
                    @"SELECT TOP 1 ID, Model, FlowRate, Interval, [Connection], IP
                      FROM dbo.MeasurementDevices
                      WHERE MabaID = @MabaID AND MainClassId = 7 AND IsDeleted = 0", _conn))
                {
                    cmd.Parameters.Add("@MabaID", SqlDbType.NVarChar, 100).Value = mabaId;
                    return cmd.ExecuteReader();
                }
            }

            public DbDataReader SensorsConfigured(int loggerId)
            {
                using (var cmd = new SqlCommand("dbo.GetSensorsConfiguredByCalibrator", _conn))
                {
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.Add("@LoggedInUserEmail", SqlDbType.NVarChar, 100).Value = _email;
                    cmd.Parameters.Add("@LoggerMeasurementDeviceId", SqlDbType.Int).Value = loggerId;
                    return cmd.ExecuteReader();
                }
            }
        }

        /// <summary>
        /// MBA-1079: relay mode. The calibrator is the one whose session the station app holds (the last to sign in on
        /// this station) - the same person CalibratorSession names, since the page sends its e-mail as it signs in.
        /// </summary>
        private sealed class StationAppDeviceConfigReads : IDeviceConfigReads
        {
            public DbDataReader LoggerByMabaId(string mabaId)
            {
                return StationAppReader.Read("loggerByMabaId", new Dictionary<string, object> { ["mabaId"] = mabaId });
            }

            public DbDataReader SensorsConfigured(int loggerId)
            {
                return StationAppReader.Read("sensorsConfiguredByCalibrator", new Dictionary<string, object> { ["loggerMeasurementDeviceId"] = loggerId });
            }
        }

        private static bool ApplyBucketFromDb(
            IDeviceConfigReads reads,
            string familyName,
            string mabaId,
            HardwareBL_DeviceType type,
            long? keepWebConfigAfter,
            Func<bool> isCancelled)
        {
            // 1) Resolve the master (data logger) row + its saved rate/interval/protocol by MabaID.
            int loggerId;
            string model, flowRate, protocol, details;
            int? interval;

            using (var r = reads.LoggerByMabaId(mabaId))
            {
                if (!r.Read())
                {
                    VCT.Libs.Trace.Tracer.Info(
                        "[DB->HW] {0}: master MabaID '{1}' not found as a data logger; keeping local settings.",
                        familyName, mabaId);
                    return false;
                }

                loggerId = r.GetInt32(0);
                model = r.IsDBNull(1) ? null : r.GetString(1);
                flowRate = r.IsDBNull(2) ? null : r.GetString(2);
                interval = r.IsDBNull(3) ? (int?)null : r.GetInt32(3);
                protocol = r.IsDBNull(4) ? null : r.GetString(4);
                details = r.IsDBNull(5) ? null : r.GetString(5);
            }

            // 2) Read the sensors + channel lists assigned to that master.
            var channelLists = new List<string>();
            var sensorIds = new List<int>();
            using (var r = reads.SensorsConfigured(loggerId))
            {
                var idxSensor = r.GetOrdinal("SensorMeasurementDeviceId");
                var idxChannels = r.GetOrdinal("ChannelList");
                while (r.Read())
                {
                    if (!r.IsDBNull(idxSensor))
                    {
                        sensorIds.Add(r.GetInt32(idxSensor));
                    }

                    if (!r.IsDBNull(idxChannels))
                    {
                        channelLists.Add(r.GetString(idxChannels));
                    }
                }
            }

            // 3) Apply what the DB actually specifies; leave the rest as the local default.
            var rate = ParseRate(flowRate);
            var channels = ParseChannels(channelLists);
            var fromDb = ApplyMeasurementConfig(familyName, type, rate, interval, channels, keepWebConfigAfter, isCancelled);

            // 4) Connection: serial/GPIB masters keep their VCT.json tunnel. A network logger (protocol IP) is dialled from
            //    its DB address by CalibratorLoggerSettingsFromDb (MBA-1071); anything else is only reported.
            if (!IsSerialLikeProtocol(protocol)
                && !string.Equals((protocol ?? "").Trim(), "IP", StringComparison.OrdinalIgnoreCase))
            {
                VCT.Libs.Trace.Tracer.Info(
                    "[DB->HW] {0} (MabaID {1}): DB protocol '{2}' ({3}) is neither serial/GPIB nor IP; keeping the VCT.json tunnel. Measurement config still applied.",
                    familyName, mabaId, protocol ?? "(none)", details ?? "(no details)");
            }

            // MBA-1113 (review of CS #150): what is in effect now, and what of it came from the database - a field the
            // web app set after the sign-in was kept, so printing the database's value would misreport it
            VCT.Libs.Trace.Tracer.Info(
                "[DB->HW] {0}: master '{1}' (id {2}, model {3}) — in effect rate={4}, interval={5}, channels=[{6}]; changed from the database: {7}; sensors=[{8}], protocol={9}.",
                familyName,
                mabaId,
                loggerId,
                model ?? "?",
                type.MeasurementRate,
                type.Interval,
                string.Join(",", type.Channels ?? new List<int>()),
                fromDb ?? "nothing",
                string.Join(",", sensorIds),
                protocol ?? "(none)");

            return fromDb != null;
        }
    }
}
