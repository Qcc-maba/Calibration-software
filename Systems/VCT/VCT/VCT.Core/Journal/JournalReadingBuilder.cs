using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Maba.DAL.BaseDAL.Records;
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
        }

        private readonly Dictionary<int, JObject> _configs = new Dictionary<int, JObject>();
        private readonly Dictionary<int, LoggerRecord> _loggers = new Dictionary<int, LoggerRecord>();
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

        public string SessionId { get; set; }

        /// <summary>One event of the session, in seq order.</summary>
        public void ApplyEvent(long seq, string type, JObject data)
        {
            if (data == null) return;
            switch (type)
            {
                case "LoggerBound":
                {
                    int r = (int)data["ref"];
                    _loggers[r] = new LoggerRecord { Serial = (string)data["serial"], MabaId = (string)data["mabaId"] };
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
            }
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
