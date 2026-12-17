using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using Maba.DAL.BaseDAL.Records;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core
{
    /// <summary>
    /// MBA-634 (Jira 39082): manual chamber calibration. With no logger, the calibrator types each reading of
    /// the Master Instrument; the browser sends it as a journal event like any other change it makes:
    /// <code>
    /// {"op":"Event","id":"...","type":"ManualReading","data":{"readingId","orderDetailsItemId","master","channel","point","time","value","units"}}
    /// {"op":"Event","id":"...","type":"ManualReadingDeleted","data":{"readingId","orderDetailsItemId"}}
    /// </code>
    /// An edit is a newer ManualReading with the same readingId; nothing is deleted from the journal.
    /// <para>
    /// The value is the instrument's raw reading. VCT corrects it as it corrects a logger's: with the master's
    /// certificate, through <see cref="CorrectionMath"/>. The session pins the certificate (MBA-1012 decision 1, Jira
    /// 38696): the first reading of a master the session has no certificate for loads it from the database
    /// (<see cref="ManualCertificateSource"/>) and journals it as CertificateLoaded, before the reading. VCT writes
    /// into the reading's data what it decided - <c>corrected</c> (the number, or null), <c>correction</c>
    /// (<c>certificate</c>, <c>noCertificate</c>: none on file, <c>unavailable</c>: the database could not be read),
    /// <c>time</c> as station local time and <c>utc</c> - so the browsers, the resume and the database copy all read
    /// the same answer, and the raw value with the journaled certificate can always recompute it.
    /// </para>
    /// </summary>
    public partial class ServerCore
    {
        /// <summary>
        /// MBA-634: loads a master's certificate rows from the database, as <c>[[temperature, deviation, humidity], ...]</c>
        /// - an empty list when the database says it has none, null when it could not be read. Set by the host at
        /// start-up (it is the host that references the database layer); left null, manual readings are journaled
        /// uncorrected, marked <c>unavailable</c>.
        /// </summary>
        public static Func<string, JArray> ManualCertificateSource { get; set; }

        /// <summary>How long a reading waits for its master's certificate before it is journaled without one.</summary>
        internal static TimeSpan ManualCertificateTimeout = TimeSpan.FromSeconds(15);

        /// <summary>
        /// How long a master with no certificate (none on file, or a failed read) is not asked again. A calibrator
        /// types a reading every few minutes; without this an unreachable database would hold every one of them for
        /// <see cref="ManualCertificateTimeout"/>.
        /// </summary>
        internal static TimeSpan ManualCertificateRetry = TimeSpan.FromMinutes(5);

        private static readonly ConcurrentDictionary<string, DateTime> ManualCertificateMisses =
            new ConcurrentDictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        internal const int MaxManualTextLength = 64;
        internal const int MaxManualPointLength = 100;
        internal const int MaxManualUnitsLength = 30;
        internal const int MaxManualChannel = 999;

        internal const string ManualReadingEvent = "ManualReading";
        internal const string ManualReadingDeletedEvent = "ManualReadingDeleted";

        /// <summary>The fields VCT reads from a ManualReading; null when they are all there and right.</summary>
        internal static string ValidateManualReading(JObject data)
        {
            if (!IsShortText(data["readingId"], MaxManualTextLength)) return "ManualReading needs readingId (text, up to " + MaxManualTextLength + ")";
            if (data["orderDetailsItemId"]?.Type != JTokenType.Integer || (long)data["orderDetailsItemId"] <= 0)
                return "ManualReading needs orderDetailsItemId";
            if (!IsShortText(data["master"], MaxManualTextLength)) return "ManualReading needs master (the Master Instrument's MABA id)";
            if (data["channel"]?.Type != JTokenType.Integer || (long)data["channel"] < 1 || (long)data["channel"] > MaxManualChannel)
                return "ManualReading channel must be a whole number from 1 to " + MaxManualChannel;
            if (!IsOptionalText(data["point"], MaxManualPointLength)) return "ManualReading point must be text up to " + MaxManualPointLength;
            if (!IsOptionalText(data["units"], MaxManualUnitsLength)) return "ManualReading units must be text up to " + MaxManualUnitsLength;
            if (ParseLocalTime(data["time"]) == null) return "ManualReading time must be a time like 2026-12-17T08:30:00";
            // Empty and non-numeric values are refused here too (MBA-634 criterion 8), not only on the page.
            var value = data["value"];
            if (value == null || (value.Type != JTokenType.Integer && value.Type != JTokenType.Float)) return "ManualReading value must be a number";
            var number = (double)value;
            if (double.IsNaN(number) || double.IsInfinity(number)) return "ManualReading value must be a number";
            return null;
        }

        /// <summary>The fields VCT reads from a ManualReadingDeleted; null when they are there.</summary>
        internal static string ValidateManualReadingDeleted(JObject data)
        {
            if (!IsShortText(data["readingId"], MaxManualTextLength)) return "ManualReadingDeleted needs readingId";
            if (data["orderDetailsItemId"]?.Type != JTokenType.Integer || (long)data["orderDetailsItemId"] <= 0)
                return "ManualReadingDeleted needs orderDetailsItemId";
            return null;
        }

        private static bool IsShortText(JToken token, int max)
        {
            return token?.Type == JTokenType.String && !string.IsNullOrWhiteSpace((string)token) && ((string)token).Trim().Length <= max;
        }

        private static bool IsOptionalText(JToken token, int max)
        {
            return token == null || token.Type == JTokenType.Null || (token.Type == JTokenType.String && ((string)token).Length <= max);
        }

        /// <summary>
        /// MBA-634: what VCT adds to a ManualReading before it is journaled - the master's certificate in the session
        /// (loaded and journaled first when the session has none), the corrected value, and the time as station local
        /// time with its UTC. Whatever the browser sent in those fields is replaced. Runs outside the journal's lock:
        /// the certificate may come from the database.
        /// </summary>
        internal void PrepareManualReading(Journal.SessionJournal journal, JObject data)
        {
            var master = ((string)data["master"]).Trim();
            data["master"] = master;
            data["readingId"] = ((string)data["readingId"]).Trim();
            data.Remove("corrected");
            data.Remove("correction");

            var time = ParseLocalTime(data["time"]).Value;
            data["time"] = time.ToString(Journal.SessionJournal.TimeFormat, CultureInfo.InvariantCulture);
            data["utc"] = ToStationUtc(time).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

            // A reading may open the session (as a logger's first record does): the certificate must be in that one.
            journal.EnsureSession("manual reading");
            var certificate = journal.CertificateOf(master) as JArray;
            string status = null;
            if (certificate == null || certificate.Count == 0)
            {
                var loaded = LoadManualCertificate(master);
                if (loaded != null && loaded.Count > 0)
                {
                    journal.RecordCertificate(master, loaded);
                    certificate = loaded;
                }
                else
                {
                    certificate = null;
                    status = loaded == null ? "unavailable" : "noCertificate";
                }
            }

            var value = (double)data["value"];
            var corrected = certificate == null ? (double?)null : CorrectManualReading(certificate, value);
            data["corrected"] = corrected.HasValue ? new JValue(corrected.Value) : JValue.CreateNull();
            data["correction"] = corrected.HasValue ? "certificate" : (status ?? "unavailable");
        }

        /// <summary>
        /// MBA-634: a typed reading corrected with a certificate as journaled (<c>[[temperature, deviation, humidity], ...]</c>):
        /// the same arithmetic as a logger's reading (<see cref="CorrectionMath.TemperatureTable"/>, the table sorted by
        /// temperature as the database layer sorts it). Null when the table holds no usable row.
        /// </summary>
        internal static double? CorrectManualReading(JArray certificate, double value)
        {
            var rows = certificate.OfType<JArray>()
                .Where(r => r.Count >= 2 && IsNumber(r[0]) && IsNumber(r[1]))
                .Select(r => new CorrectionValues((double)r[0], (double)r[1]) { HumidityValue = r.Count > 2 && IsNumber(r[2]) ? (double)r[2] : 0 })
                .OrderBy(r => r.TemperatureValue)
                .ToList();
            if (rows.Count == 0) return null;
            var result = CorrectionMath.TemperatureTable(rows, value);
            if (result.Item2 == CorrectionStatus.WrongValue) return null;
            return result.Item1;
        }

        private static bool IsNumber(JToken token)
        {
            return token != null && (token.Type == JTokenType.Integer || token.Type == JTokenType.Float);
        }

        /// <summary>
        /// The master's certificate rows from the database, waiting at most <see cref="ManualCertificateTimeout"/>.
        /// Null when it could not be read; empty when there is none on file. A master that had none is not asked
        /// again for <see cref="ManualCertificateRetry"/>.
        /// </summary>
        private static JArray LoadManualCertificate(string master)
        {
            var source = ManualCertificateSource;
            if (source == null) return null;
            if (ManualCertificateMisses.TryGetValue(master, out var missedAt) && DateTime.UtcNow - missedAt < ManualCertificateRetry) return null;

            JArray rows = null;
            try
            {
                var task = Task.Run(() => source(master));
                if (task.Wait(ManualCertificateTimeout)) rows = task.Result;
                else Libs.Trace.Tracer.Info("[Journal] certificate of master '{0}' not read within {1} s", master, ManualCertificateTimeout.TotalSeconds);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] certificate of master '{0}' not read: {1}", master, ex.GetBaseException().Message);
                rows = null;
            }

            if (rows == null || rows.Count == 0) ManualCertificateMisses[master] = DateTime.UtcNow;
            else ManualCertificateMisses.TryRemove(master, out _);
            return rows;
        }

        /// <summary>Forgets the masters that had no certificate, so the next reading asks the database again (tests).</summary>
        internal static void ResetManualCertificateMisses()
        {
            ManualCertificateMisses.Clear();
        }

        /// <summary>
        /// A station local time in UTC. In the hour that repeats when the clocks go back, the first pass is taken -
        /// a typed time cannot say which one it meant.
        /// </summary>
        private DateTime ToStationUtc(DateTime local)
        {
            var zone = StationZone ?? TimeZoneInfo.Local;
            var unspecified = DateTime.SpecifyKind(local, DateTimeKind.Unspecified);
            if (zone.IsInvalidTime(unspecified)) unspecified = unspecified.AddHours(1);
            var offset = zone.IsAmbiguousTime(unspecified) ? zone.GetAmbiguousTimeOffsets(unspecified).Max() : zone.GetUtcOffset(unspecified);
            return DateTime.SpecifyKind(unspecified - offset, DateTimeKind.Utc);
        }

        /// <summary>
        /// MBA-634: the answer to a saved ManualReading also says what VCT made of it - the corrected value and why
        /// there is none - so the page shows it at once, before the feed brings the event back.
        /// </summary>
        private static void AddManualReadingAnswer(Journal.SessionJournal journal, string eventId, JObject reply)
        {
            if (journal == null || !journal.TryGetManualReadingByEvent(eventId, out var reading)) return;
            reply["readingId"] = reading["readingId"];
            reply["corrected"] = reading["corrected"];
            reply["correction"] = reading["correction"];
        }
    }
}
