using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Maba.DAL.BaseDAL.Records;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Journal
{
    /// <summary>One journaled scan as the browser is sent it: corrected values and the PC time.</summary>
    public sealed class FeedReading
    {
        public long Seq;
        public string SessionId;
        public int LoggerRef;
        /// <summary>The logger's serial as identified (the host's SN, e.g. "FLUKE,2625A").</summary>
        public string Serial;
        /// <summary>The logger's MABA id when a client has named it, else null.</summary>
        public string MabaId;
        /// <summary>The reading's time on the PC clock.</summary>
        public DateTime Time;
        public List<int> Channels = new List<int>();
        public List<double> Values = new List<double>();
        /// <summary>A scan held while no session was open: its hold stamp (the row's 9th element), else 0.</summary>
        public long HeldAt;
        /// <summary>
        /// MBA-1012 5d: the sensor each channel of this logger belonged to when the scan was taken, from the
        /// session's LoggerSetup events before its seq (minus the sensors removed since), as the browser named
        /// them in its SensorsAssociations. Null when the journal has no setup for the logger then - the reading
        /// is then labelled as today, from the connection's own associations.
        /// </summary>
        public IReadOnlyDictionary<int, Device.ChannelLabel> Labels;
    }

    /// <summary>
    /// MBA-1012 6a: one scan as it is copied to the database - every channel of the scan's configuration,
    /// including the ones the graph leaves out (no reading, or no certificate to correct it with).
    /// </summary>
    public sealed class SampleScan
    {
        public long Seq;
        public string SessionId;
        /// <summary>The database's logger key: its MABA id when the session knows it, else its serial and the station (<c>FLUKE,2625A@STATION</c>).</summary>
        public string LoggerKey;
        public string Serial;
        /// <summary>The scan's time on the station clock (as the live path shows it).</summary>
        public DateTime Time;
        /// <summary>The same instant in UTC.</summary>
        public DateTime TimeUtc;
        public List<SampleChannel> Channels = new List<SampleChannel>();
    }

    /// <summary>One channel of a <see cref="SampleScan"/>.</summary>
    public sealed class SampleChannel
    {
        public int Channel;
        /// <summary>The sensor VCT programmed on the channel (its certificate corrects the value), else the browser's label.</summary>
        public string Sensor;
        /// <summary>As read; null with a flag.</summary>
        public double? Raw;
        /// <summary>Corrected as the live path corrects it; null when there is no reading or nothing to correct it with.</summary>
        public double? Value;
        public string Units;
        /// <summary>"D" disconnected, "M" missing from the reply, as journaled; null for a reading.</summary>
        public string Flag;
    }

    /// <summary>
    /// MBA-1012: turns a journal sample row back into the reading the live path broadcast - the
    /// channels, each value corrected with the certificate the journal recorded for its sensor at that
    /// seq, and the time on the PC clock from the logger's clock offset in that epoch. Same arithmetic
    /// as the live path (<see cref="CorrectionMath"/>), so a reading served from the journal - live,
    /// after a reconnect or after a restart - is the number the screen showed.
    /// <para>
    /// Fed every event of the session in seq order (<see cref="ApplyEvent"/>). Not thread-safe: the
    /// owner (<see cref="JournalFeed"/>) serialises access.
    /// </para>
    /// </summary>
    public sealed class JournalReadingBuilder
    {
        private sealed class LoggerRecord
        {
            public string Serial;
            public string MabaId;
        }

        private struct ClockEntry
        {
            public long Seq;
            public bool NewEpoch;
            public double? Offset;
            /// <summary>MBA-1012 6a: the station's UTC offset when the entry was written (its pc stamp), else null.</summary>
            public TimeSpan? Zone;
            /// <summary>MBA-1012 6a: when the entry was written (its pc stamp), else null.</summary>
            public DateTimeOffset? At;
        }

        private readonly Dictionary<int, JObject> _configs = new Dictionary<int, JObject>();
        private readonly Dictionary<int, LoggerRecord> _loggers = new Dictionary<int, LoggerRecord>();
        /// <summary>Each logger's LoggerBound events in seq order: the binding in effect at a seq.</summary>
        private readonly Dictionary<int, List<KeyValuePair<long, LoggerRecord>>> _bindings = new Dictionary<int, List<KeyValuePair<long, LoggerRecord>>>();
        private readonly Dictionary<int, List<ClockEntry>> _clock = new Dictionary<int, List<ClockEntry>>();
        /// <summary>One CertificateLoaded record, with its table converted once, on first use.</summary>
        private sealed class CertificateEntry
        {
            public long Seq;
            public JToken Certificate;
            public List<CorrectionValues> Rows;
        }

        private readonly Dictionary<string, List<CertificateEntry>> _certificates =
            new Dictionary<string, List<CertificateEntry>>(StringComparer.OrdinalIgnoreCase);

        /// <summary>One change of a logger's channel labels; null labels = the logger has no setup from here on.</summary>
        private struct LabelEntry
        {
            public long Seq;
            /// <summary>When it was written (the event's <c>pc</c>, station local time); null when not known.</summary>
            public DateTime? At;
            public IReadOnlyDictionary<int, Device.ChannelLabel> Labels;
        }

        /// <summary>MBA-1012 5d: each logger's channel labels over the session, by MABA id, in seq order.</summary>
        private readonly Dictionary<string, List<LabelEntry>> _labels =
            new Dictionary<string, List<LabelEntry>>(StringComparer.OrdinalIgnoreCase);

        public string SessionId { get; set; }

        /// <summary>MBA-1012 6a: names the station in the database key of a logger without a MABA id.</summary>
        public string StationName { get; set; } = Environment.MachineName;

        /// <summary>One event of the session, in seq order.</summary>
        /// <param name="pc">The event's <c>pc</c> stamp (when VCT wrote it), or null. Dates the label changes (MBA-1012 5d).</param>
        public void ApplyEvent(long seq, string type, JObject data, JToken pc = null)
        {
            if (data == null) return;
            var at = StampOf(pc);
            // MBA-1012 6c (review of #133): a setup carried into a new session was in effect before that session
            // opened - the scan that opened it was measured earlier. Without a stamp it counts by seq, from the start.
            if ((bool?)data["carried"] == true && (type == "LoggerSetup" || type == "LoggerRemoved")) at = null;
            switch (type)
            {
                case "LoggerBound":
                {
                    int r = (int)data["ref"];
                    var record = new LoggerRecord { Serial = (string)data["serial"], MabaId = (string)data["mabaId"] };
                    _loggers[r] = record;
                    // MBA-1012 6a (review of #131): a scan's database key is the binding of its own seq
                    if (!_bindings.TryGetValue(r, out var bindings)) _bindings[r] = bindings = new List<KeyValuePair<long, LoggerRecord>>();
                    bindings.Add(new KeyValuePair<long, LoggerRecord>(seq, record));
                    break;
                }
                case "ScanConfig":
                    if (data["config"] is JObject config)
                    {
                        _configs[(int)data["ver"]] = config;
                    }
                    break;
                case "ClockOffset":
                {
                    int r = (int)data["logger"];
                    if (!_clock.TryGetValue(r, out var list)) _clock[r] = list = new List<ClockEntry>();
                    list.Add(new ClockEntry
                    {
                        Seq = seq,
                        NewEpoch = (bool?)data["newEpoch"] ?? true,
                        Offset = data["offsetSec"] == null || data["offsetSec"].Type == JTokenType.Null ? (double?)null : (double)data["offsetSec"],
                        Zone = ZoneOf(pc),
                        At = pc?.Type == JTokenType.String && DateTimeOffset.TryParse((string)pc, CultureInfo.InvariantCulture, DateTimeStyles.None, out var written)
                            ? written : (DateTimeOffset?)null,
                    });
                    break;
                }
                case "CertificateLoaded":
                {
                    var sensor = (string)data["sensor"];
                    if (string.IsNullOrEmpty(sensor)) break;
                    if (!_certificates.TryGetValue(sensor, out var list)) _certificates[sensor] = list = new List<CertificateEntry>();
                    list.Add(new CertificateEntry { Seq = seq, Certificate = data["certificate"] });
                    break;
                }
                case "LoggerSetup":
                {
                    var loggerId = Id(data["loggerId"]);
                    if (loggerId.Length == 0) break;
                    AddLabels(loggerId, seq, at, LabelsOf(loggerId, data));
                    break;
                }
                case "LoggerRemoved":
                {
                    var loggerId = Id(data["loggerId"]);
                    if (loggerId.Length > 0) AddLabels(loggerId, seq, at, null);
                    break;
                }
                case "SensorRemoved":
                {
                    // As SessionState: the sensor leaves the named logger, or every logger when none is named.
                    // Read as text only (review of #123): a malformed field must not stop the feed loading the session.
                    var sensorId = Id(data["sensorId"]);
                    if (sensorId.Length == 0) break;
                    var onlyLogger = Id(data["loggerId"]);
                    foreach (var loggerId in _labels.Keys.ToList())
                    {
                        if (onlyLogger.Length > 0 && !string.Equals(loggerId, onlyLogger, StringComparison.OrdinalIgnoreCase)) continue;
                        var current = _labels[loggerId][_labels[loggerId].Count - 1].Labels;
                        if (current == null) continue;
                        var kept = current.Where(l => !string.Equals((l.Value.DeviceId ?? "").Trim(), sensorId, StringComparison.OrdinalIgnoreCase))
                            .ToDictionary(l => l.Key, l => l.Value);
                        if (kept.Count != current.Count) AddLabels(loggerId, seq, at, kept);
                    }
                    break;
                }
            }
        }

        private void AddLabels(string loggerId, long seq, DateTime? at, IReadOnlyDictionary<int, Device.ChannelLabel> labels)
        {
            if (!_labels.TryGetValue(loggerId, out var list)) _labels[loggerId] = list = new List<LabelEntry>();
            list.Add(new LabelEntry { Seq = seq, At = at, Labels = labels });
        }

        /// <summary>A text field, trimmed; empty when absent or not text.</summary>
        private static string Id(JToken token)
        {
            return token?.Type == JTokenType.String ? ((string)token).Trim() : "";
        }

        /// <summary>The UTC offset a pc stamp was written with, else null.</summary>
        private static TimeSpan? ZoneOf(JToken pc)
        {
            if (pc?.Type != JTokenType.String) return null;
            return DateTimeOffset.TryParse((string)pc, CultureInfo.InvariantCulture, DateTimeStyles.None, out var stamp)
                ? stamp.Offset
                : (TimeSpan?)null;
        }

        /// <summary>An event's <c>pc</c> stamp (written with its offset) as station local time, or null.</summary>
        private static DateTime? StampOf(JToken pc)
        {
            if (pc?.Type != JTokenType.String) return null;
            return DateTimeOffset.TryParse((string)pc, CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out var stamp)
                ? stamp.LocalDateTime
                : (DateTime?)null;
        }

        /// <summary>
        /// The labels a LoggerSetup gives its logger's channels - the SensorsAssociations the browser sent with
        /// it (<c>associations</c>), exactly what the live path labels them with; or, for a setup written
        /// without them, its <c>sensors</c> (the sensor is its own batch, as the app sends it). A channel two
        /// sensors claim keeps the later one, as live. An association naming another logger is skipped (review
        /// of #123): the app sends only the setup's own, but a channel number means nothing across loggers.
        /// </summary>
        private static Dictionary<int, Device.ChannelLabel> LabelsOf(string loggerId, JObject data)
        {
            var labels = new Dictionary<int, Device.ChannelLabel>();
            if (data["associations"] is JArray associations && associations.Count > 0)
            {
                foreach (var a in associations.OfType<JObject>())
                {
                    var own = Id(a["loggerId"]);
                    if (own.Length > 0 && !string.Equals(own, loggerId, StringComparison.OrdinalIgnoreCase)) continue;
                    var label = new Device.ChannelLabel(Text(a["deviceId"]), Text(a["loggerId"]) ?? loggerId, Text(a["batchId"]),
                        Text(a["units"]), Text(a["resolution"]));
                    foreach (var ch in HardwareBL_Settings.ParseChannels(Text(a["batchChannels"]))) labels[ch] = label;
                }
                return labels;
            }
            if (data["sensors"] is JArray sensors)
            {
                foreach (var s in sensors.OfType<JObject>())
                {
                    var sensorId = Text(s["sensorId"]);
                    var label = new Device.ChannelLabel(sensorId, loggerId, sensorId, Text(s["units"]), Text(s["resolution"]));
                    foreach (var ch in HardwareBL_Settings.ParseChannels(Text(s["channels"]))) labels[ch] = label;
                }
            }
            return labels;
        }

        /// <summary>A text or number field as text; null when absent or empty.</summary>
        private static string Text(JToken token)
        {
            if (token == null || token.Type == JTokenType.Null) return null;
            var text = token.Type == JTokenType.String ? (string)token : token.ToString(Newtonsoft.Json.Formatting.None);
            return string.IsNullOrEmpty(text) ? null : text;
        }

        /// <summary>
        /// The labels of logger <paramref name="mabaId"/> when the reading was measured, or null. A change counts
        /// from the moment it was written (its <c>pc</c>), compared with the reading's time on the station clock -
        /// not by seq (review of #123): scans read back from a logger's memory are journaled after the fact, with
        /// seqs later than a setup that came in while the link was down, but they were measured under the setup
        /// before it. A change with no stamp falls back to seq order.
        /// </summary>
        private IReadOnlyDictionary<int, Device.ChannelLabel> LabelsAt(string mabaId, long seq, DateTime time)
        {
            if (string.IsNullOrWhiteSpace(mabaId) || !_labels.TryGetValue(mabaId.Trim(), out var list)) return null;
            IReadOnlyDictionary<int, Device.ChannelLabel> found = null;
            foreach (var entry in list)
            {
                if (entry.At.HasValue ? entry.At.Value <= time : entry.Seq < seq) found = entry.Labels;
            }
            return found;
        }

        /// <summary>
        /// The reading a sample row (<c>[seq, loggerRef, epoch, loggerTime, pcTime, configVer, [raw], {flags}]</c>,
        /// checksum removed) stands for. False when nothing in it can be shown: an unknown configuration
        /// or family, or no channel left after the rules below.
        /// <list type="bullet">
        /// <item>A channel with no raw value (flag D or M) is left out, as the live path leaves out a
        /// disconnected channel - it never reaches the graph as a number.</item>
        /// <item>Hydra 2625A: corrected with its sensor's certificate table; a channel whose sensor has
        /// no certificate recorded yet is left out (the live path held it back too).</item>
        /// <item>DAQ-9600: DC volts as read; a thermocouple through its table, a PT-100 through ITS-90 -
        /// a value either cannot convert is left out, as live.</item>
        /// </list>
        /// </summary>
        public bool TryBuild(JArray row, out FeedReading reading)
        {
            reading = null;
            if (row == null || row.Count < 8) return false;

            long seq = (long)row[0];
            int loggerRef = (int)row[1];
            long epoch = (long)row[2];
            int configVer = (int)row[5];
            var raw = row[6] as JArray;
            if (raw == null || !_configs.TryGetValue(configVer, out var config)) return false;

            var channels = config["channels"] as JArray;
            if (channels == null) return false;
            var family = (string)config["family"];

            DateTime time;
            if (!TryTime(seq, loggerRef, epoch, row[3], row[4], out time)) return false;

            _loggers.TryGetValue(loggerRef, out var logger);
            reading = new FeedReading
            {
                Seq = seq,
                SessionId = SessionId,
                LoggerRef = loggerRef,
                Serial = logger?.Serial,
                MabaId = logger?.MabaId,
                Time = time,
                HeldAt = row.Count > 8 && row[8].Type == JTokenType.Integer ? (long)row[8] : 0,
                Labels = LabelsAt(logger?.MabaId, seq, time),
            };

            for (int i = 0; i < channels.Count && i < raw.Count; i++)
            {
                if (raw[i].Type == JTokenType.Null) continue;
                var channelSpec = channels[i] as JObject;
                if (channelSpec == null) continue;
                int channel = (int)channelSpec["ch"];
                double value = (double)raw[i];
                string sensor = (string)channelSpec["sensor"];

                if (!TryCorrect(family, config, sensor, seq, value, out double corrected)) continue;
                reading.Channels.Add(channel);
                reading.Values.Add(corrected);
            }

            if (reading.Channels.Count == 0)
            {
                reading = null;
                return false;
            }
            return true;
        }

        /// <summary>
        /// MBA-1012 6a: the scan a sample row stands for, every channel of its configuration with its raw value,
        /// corrected value (as <see cref="TryBuild"/> corrects it), flag, sensor and units. False when the row
        /// cannot be read (an unknown configuration, a time that cannot be worked out) or has no channel.
        /// <para>
        /// UTC: a scan timed by the logger's clock gets its exact UTC from the clock entry its time came from
        /// (review of #131). A scan timed by the PC (DAQ-9600) goes through <paramref name="zone"/>; a time in the
        /// hour that repeats when the clocks go back is the first pass unless that is not later than
        /// <paramref name="lastUtcByLogger"/>'s time for the same logger (rows come in seq order, so the second pass
        /// follows the first). The caller keeps that map across the rows of one answer, and seeds it from the
        /// answer before (JournalFeed).
        /// </para>
        /// </summary>
        public bool TryBuildSample(JArray row, TimeZoneInfo zone, IDictionary<string, DateTime> lastUtcByLogger, out SampleScan scan)
        {
            scan = null;
            if (row == null || row.Count < 8) return false;

            long seq = (long)row[0];
            int loggerRef = (int)row[1];
            long epoch = (long)row[2];
            int configVer = (int)row[5];
            var raw = row[6] as JArray;
            if (raw == null || !_configs.TryGetValue(configVer, out var config)) return false;
            var channels = config["channels"] as JArray;
            if (channels == null) return false;
            var family = (string)config["family"];
            if (!TryTime(seq, loggerRef, epoch, row[3], row[4], out var time)) return false;

            var logger = BindingAt(loggerRef, seq);
            // Review of #131: a logger without a MABA id is known by its model's serial ("FLUKE,2625A"), the same
            // on every 2625A, so its key also names the station; two such loggers on one station stay one key.
            var loggerKey = !string.IsNullOrWhiteSpace(logger?.MabaId) ? Cut(logger.MabaId, MaxLoggerKeyLength) : UnboundKey(logger?.Serial, loggerRef);
            var flags = row[7] as JObject;
            var labels = LabelsAt(logger?.MabaId, seq, time);

            scan = new SampleScan
            {
                Seq = seq,
                SessionId = SessionId,
                LoggerKey = loggerKey,
                Serial = Cut(logger?.Serial, MaxLoggerKeyLength),
                Time = time,
                TimeUtc = LoggerClockUtc(seq, loggerRef, epoch, row[3], time) ?? ToUtc(time, zone, lastUtcByLogger, loggerKey),
            };
            // Review of #131: the station's wall clock at that instant. A logger-clock time keeps the offset measured
            // before the clocks went back until it is measured again; the cycles are kept in wall-clock time.
            scan.Time = TimeZoneInfo.ConvertTimeFromUtc(scan.TimeUtc, zone);
            if (lastUtcByLogger != null) lastUtcByLogger[loggerKey] = scan.TimeUtc;

            for (int i = 0; i < channels.Count; i++)
            {
                var channelSpec = channels[i] as JObject;
                if (channelSpec == null) continue;
                int channel = (int)channelSpec["ch"];
                string sensor = (string)channelSpec["sensor"];
                Device.ChannelLabel label = null;
                labels?.TryGetValue(channel, out label);

                double? value = null;
                double? rawValue = i < raw.Count && raw[i].Type != JTokenType.Null ? (double)raw[i] : (double?)null;
                // Review of #131: NaN or infinity is no reading - JSON would carry it as text and the database refuses it
                if (rawValue.HasValue && !IsFinite(rawValue.Value)) rawValue = null;
                if (rawValue.HasValue && TryCorrect(family, config, sensor, seq, rawValue.Value, out double corrected) && IsFinite(corrected)) value = corrected;
                var flag = flags?[channel.ToString(CultureInfo.InvariantCulture)];

                scan.Channels.Add(new SampleChannel
                {
                    Channel = channel,
                    Sensor = Cut(!string.IsNullOrWhiteSpace(sensor) ? sensor : label?.DeviceId, 50),
                    Raw = rawValue,
                    Value = value,
                    Units = Cut(label?.Units, 30),
                    Flag = flag?.Type == JTokenType.String ? (string)flag : (rawValue.HasValue ? null : "M"),
                });
            }
            // review of #131: a scan with no channel holds nothing to copy, and the database refuses an empty scan
            if (scan.Channels.Count == 0)
            {
                scan = null;
                return false;
            }
            return true;
        }

        /// <summary>
        /// The binding of <paramref name="loggerRef"/> in effect at <paramref name="seq"/>: its last LoggerBound before
        /// it, else its first (a scan held before its logger was bound). Null when it was never bound.
        /// </summary>
        private LoggerRecord BindingAt(int loggerRef, long seq)
        {
            if (!_bindings.TryGetValue(loggerRef, out var list) || list.Count == 0) return null;
            LoggerRecord found = null;
            foreach (var entry in list)
            {
                if (entry.Key > seq) break;
                found = entry.Value;
            }
            return found ?? list[0].Value;
        }

        /// <summary>Text cut to the database column's width (review of #131: one over-long field refuses a whole chunk).</summary>
        private static string Cut(string text, int max)
        {
            if (string.IsNullOrWhiteSpace(text)) return null;
            text = text.Trim();
            return text.Length <= max ? text : text.Substring(0, max);
        }

        private static bool IsFinite(double value) => !double.IsNaN(value) && !double.IsInfinity(value);

        /// <summary>
        /// MBA-1012 6a: whether a sample row is timed by the PC and falls in the hour that repeats when the clocks go
        /// back - the only rows whose UTC depends on the scan before them.
        /// </summary>
        public static bool IsAmbiguousPcTimed(JArray row, TimeZoneInfo zone)
        {
            if (row == null || row.Count < 5) return false;
            if (row[3] != null && row[3].Type == JTokenType.String && !string.IsNullOrEmpty((string)row[3])) return false;
            if (row[4] == null || row[4].Type != JTokenType.String) return false;
            return DateTime.TryParseExact((string)row[4], SessionJournal.TimeFormat, CultureInfo.InvariantCulture, DateTimeStyles.None, out var pc)
                && zone.IsAmbiguousTime(DateTime.SpecifyKind(pc, DateTimeKind.Unspecified));
        }

        /// <summary>The database holds a logger key of at most this many characters.</summary>
        internal const int MaxLoggerKeyLength = 64;

        /// <summary>A logger without a MABA id: its serial (else its journal ref) and the station, cut to fit the key.</summary>
        private string UnboundKey(string serial, int loggerRef)
        {
            var station = "@" + (StationName ?? string.Empty);
            if (station.Length > MaxLoggerKeyLength / 2) station = station.Substring(0, MaxLoggerKeyLength / 2);
            var name = !string.IsNullOrWhiteSpace(serial) ? serial.Trim() : "ref-" + loggerRef.ToString(CultureInfo.InvariantCulture);
            if (name.Length + station.Length > MaxLoggerKeyLength) name = name.Substring(0, MaxLoggerKeyLength - station.Length);
            return name + station;
        }

        /// <summary>The UTC instant of a station time; see <see cref="TryBuildSample"/> for the repeated hour.</summary>
        private static DateTime ToUtc(DateTime local, TimeZoneInfo zone, IDictionary<string, DateTime> lastUtcByLogger, string loggerKey)
        {
            var unspecified = DateTime.SpecifyKind(local, DateTimeKind.Unspecified);
            DateTime utc;
            if (zone.IsAmbiguousTime(unspecified))
            {
                // The larger offset is the first pass (summer time), the smaller the second.
                var offsets = zone.GetAmbiguousTimeOffsets(unspecified).OrderByDescending(o => o).ToArray();
                utc = DateTime.SpecifyKind(unspecified - offsets[0], DateTimeKind.Utc);
                if (lastUtcByLogger != null && lastUtcByLogger.TryGetValue(loggerKey, out var last) && utc <= last)
                {
                    utc = DateTime.SpecifyKind(unspecified - offsets[offsets.Length - 1], DateTimeKind.Utc);
                }
            }
            else if (zone.IsInvalidTime(unspecified))
            {
                // The hour skipped when the clocks go forward cannot be on a station clock; taken as standard time.
                utc = DateTime.SpecifyKind(unspecified - zone.BaseUtcOffset, DateTimeKind.Utc);
            }
            else
            {
                utc = TimeZoneInfo.ConvertTimeToUtc(unspecified, zone);
            }
            return utc;
        }

        /// <summary>
        /// Review of #131: the exact UTC of a scan timed by the logger's own clock. Its PC time is the logger time
        /// plus the clock offset of an entry of its epoch, measured against the PC clock as it read then; that
        /// entry's pc stamp says the station's UTC offset at that moment, so the hour that repeats when the clocks
        /// go back needs no guess. With no offset measured, the init set the logger clock to the PC's: the epoch's
        /// own entry says the offset. Null for a scan timed by the PC, or an entry written without a zone.
        /// </summary>
        private DateTime? LoggerClockUtc(long seq, int loggerRef, long epoch, JToken loggerTime, DateTime time)
        {
            if (loggerTime == null || loggerTime.Type != JTokenType.String || string.IsNullOrEmpty((string)loggerTime)) return null;
            if (!_clock.TryGetValue(loggerRef, out var list)) return null;
            ClockEntry? before = null, after = null, start = null;
            foreach (var entry in list)
            {
                if (entry.Seq < epoch) continue;
                if (entry.NewEpoch && entry.Seq > epoch) break;
                if (entry.Seq == epoch) start = entry;
                if (!entry.Offset.HasValue) continue;
                if (entry.Seq < seq) before = entry;
                else if (after == null) after = entry;
            }
            var used = before ?? after ?? start;
            if (used?.Zone == null) return null;
            return DateTime.SpecifyKind(time - used.Value.Zone.Value, DateTimeKind.Utc);
        }

        private bool TryCorrect(string family, JObject config, string sensor, long seq, double value, out double corrected)
        {
            corrected = 0;
            if (string.Equals(family, "Hydra2", StringComparison.OrdinalIgnoreCase))
            {
                var rows = RowsAt(sensor, seq);
                if (rows == null) return false;
                // As the live path: the table's answer whatever its status.
                corrected = CorrectionMath.TemperatureTable(rows, value).Item1;
                return true;
            }

            if (string.Equals(family, "Daq9600", StringComparison.OrdinalIgnoreCase))
            {
                var function = (string)config["function"];
                if (string.Equals(function, "VoltageDc", StringComparison.OrdinalIgnoreCase))
                {
                    corrected = value;
                    return true;
                }
                Tuple<double, CorrectionStatus> result;
                if (string.Equals(function, "Thermocouple", StringComparison.OrdinalIgnoreCase))
                {
                    var rows = RowsAt(sensor, seq);
                    if (rows == null) return false;
                    result = CorrectionMath.TemperatureTable(rows, value);
                }
                else
                {
                    var coefficients = CertificateAt(sensor, seq)?.Certificate?["its90"]?.ToObject<SensorCoefficients>();
                    if (coefficients == null) return false;
                    result = CorrectionMath.ResistanceToCelsiusIts90(value, coefficients);
                }
                if (result.Item2 == CorrectionStatus.WrongValue) return false;
                corrected = result.Item1;
                return true;
            }

            return false;
        }

        /// <summary>The certificate recorded for <paramref name="sensor"/> last before <paramref name="seq"/>, or null.</summary>
        private CertificateEntry CertificateAt(string sensor, long seq)
        {
            if (string.IsNullOrEmpty(sensor) || !_certificates.TryGetValue(sensor, out var list)) return null;
            CertificateEntry found = null;
            foreach (var entry in list)
            {
                if (entry.Seq > seq) break;
                found = entry;
            }
            return found;
        }

        /// <summary>The table in effect at <paramref name="seq"/>, converted once per record and kept beside it.</summary>
        private List<CorrectionValues> RowsAt(string sensor, long seq)
        {
            var entry = CertificateAt(sensor, seq);
            var certificate = entry?.Certificate as JArray;
            if (certificate == null || certificate.Count == 0) return null;
            if (entry.Rows == null)
            {
                entry.Rows = certificate.OfType<JArray>()
                    .Select(r => new CorrectionValues((double)r[0], (double)r[1]) { HumidityValue = r.Count > 2 && r[2].Type != JTokenType.Null ? (double)r[2] : 0 })
                    .ToList();
            }
            return entry.Rows;
        }

        /// <summary>
        /// The PC time of a scan. An instrument without a clock journaled the PC time itself. A logger's
        /// own time is moved onto the PC clock as the live path does (half a second for the dropped
        /// fraction, plus the offset of that clock epoch): the offset last measured in the epoch before
        /// this seq, else the first measured later in it (the clock read after an init can come after
        /// the first scans), else none - the init has just set the logger clock to the PC's.
        /// </summary>
        private bool TryTime(long seq, int loggerRef, long epoch, JToken loggerTime, JToken pcTime, out DateTime time)
        {
            time = default(DateTime);
            if (loggerTime != null && loggerTime.Type == JTokenType.String && !string.IsNullOrEmpty((string)loggerTime))
            {
                if (!DateTime.TryParseExact((string)loggerTime, SessionJournal.TimeFormat, CultureInfo.InvariantCulture, DateTimeStyles.None, out var logger))
                    return false;
                time = logger.AddMilliseconds(500).AddSeconds(OffsetFor(loggerRef, epoch, seq) ?? 0);
                return true;
            }
            if (pcTime != null && pcTime.Type == JTokenType.String && !string.IsNullOrEmpty((string)pcTime))
            {
                return DateTime.TryParseExact((string)pcTime, SessionJournal.TimeFormat, CultureInfo.InvariantCulture, DateTimeStyles.None, out time);
            }
            return false;
        }

        /// <summary>How long a new clock epoch may wait for its offset before scans are served with none (the init sets the clock).</summary>
        internal static readonly TimeSpan ClockReadGrace = TimeSpan.FromMinutes(10);

        /// <summary>
        /// MBA-1012 6a (review of #131): whether a sample row's time is final, so it is copied once with the time it
        /// keeps. A logger-clock scan whose epoch has no measured offset yet would be copied with none and again,
        /// later, with it - a second database row. Not final while its epoch is the logger's latest, has no offset
        /// measured and began less than <see cref="ClockReadGrace"/> ago (a clock read that never comes leaves 0).
        /// A PC-timed scan is always final.
        /// </summary>
        public bool IsTimeFinal(JArray row, DateTimeOffset now)
        {
            if (row == null || row.Count < 5) return true;
            if (row[3] == null || row[3].Type != JTokenType.String || string.IsNullOrEmpty((string)row[3])) return true;
            int loggerRef = (int)row[1];
            long epoch = (long)row[2];
            if (!_clock.TryGetValue(loggerRef, out var list)) return true;
            ClockEntry? start = null;
            foreach (var entry in list)
            {
                if (entry.Seq < epoch) continue;
                if (entry.NewEpoch && entry.Seq > epoch) return true;
                if (entry.Offset.HasValue) return true;
                if (entry.Seq == epoch) start = entry;
            }
            if (start == null) return true;
            return start.Value.At.HasValue && now - start.Value.At.Value > ClockReadGrace;
        }

        private double? OffsetFor(int loggerRef, long epoch, long seq)
        {
            if (!_clock.TryGetValue(loggerRef, out var list)) return null;
            double? before = null, after = null;
            foreach (var entry in list)
            {
                if (entry.Seq < epoch) continue;
                if (entry.NewEpoch && entry.Seq > epoch) break; // the next epoch
                if (!entry.Offset.HasValue) continue;
                if (entry.Seq < seq) before = entry.Offset;
                else if (after == null) after = entry.Offset;
            }
            return before ?? after;
        }
    }
}
