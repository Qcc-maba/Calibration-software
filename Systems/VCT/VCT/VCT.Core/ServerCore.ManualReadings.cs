using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Maba.DAL.BaseDAL.Records;
using Maba.VCT.Core.Device;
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
    /// certificate table, through <see cref="CorrectionMath"/>. The session pins the certificate (MBA-1012 decision 1,
    /// Jira 38696): the first reading of a master the session has no certificate for loads it from the database
    /// (<see cref="ManualCertificateSource"/>) and journals it as CertificateLoaded, before the reading. VCT writes into
    /// the reading's data what it decided - <c>corrected</c> (the number, or null), <c>correction</c>
    /// (<c>certificate</c>, <c>noCertificate</c>: no certificate table on file, <c>unavailable</c>: the database could
    /// not be read), <c>time</c> as station local time and <c>utc</c> - so the browsers, the resume and the database
    /// copy all read the same answer, and the raw value with the journaled certificate can always recompute it.
    /// </para>
    /// <para>
    /// Review of #143: these events are journaled one after another on their own queue, never on the client's message
    /// thread - a certificate may take up to <see cref="ManualCertificateTimeout"/> to load, and an edit must never be
    /// journaled before the version it replaces.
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

        /// <summary>A master that had no certificate: when, and whether the database said so (else the read failed).</summary>
        private struct CertificateMiss
        {
            public DateTime At;
            public bool NoneOnFile;
        }

        private static readonly ConcurrentDictionary<string, CertificateMiss> ManualCertificateMisses =
            new ConcurrentDictionary<string, CertificateMiss>(StringComparer.OrdinalIgnoreCase);

        internal const int MaxManualTextLength = 64;
        internal const int MaxManualPointLength = 100;
        internal const int MaxManualUnitsLength = 30;
        internal const int MaxManualChannel = 999;

        internal const string ManualReadingEvent = "ManualReading";
        internal const string ManualReadingDeletedEvent = "ManualReadingDeleted";

        /// <summary>Station local time as the contract has it: no offset, no Z (review of #143).</summary>
        private static readonly Regex PlainLocalTime =
            new Regex(@"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,7})?)?$", RegexOptions.CultureInvariant);

        /// <summary>The browser events (and the reads that must see them) still being handled, in the order they came.</summary>
        private sealed class EventQueue
        {
            public readonly object Lock = new object();
            public Task Tail = Task.CompletedTask;
            public int Pending;
        }

        private readonly EventQueue _eventQueue = new EventQueue();

        /// <summary>The browser events still being journaled; completes when none is left (tests wait on it).</summary>
        internal Task EventQueueOf(WebSocketDeviceHost client)
        {
            lock (_eventQueue.Lock) return _eventQueue.Tail;
        }

        /// <summary>
        /// MBA-634 (review of #143, rounds 1-3): browser events are journaled in the order they reached VCT, across every
        /// client - one journal, one order, which a tab's reconnect cannot break (a per-connection queue lost it). A manual
        /// event always goes on the queue, on the thread pool; anything else joins it while it holds something (so a
        /// ReportSent, a LoggerSetup or a GetSetup never overtakes a reading sent before it) and otherwise runs at once on
        /// the message thread, as before. A reading's certificate is fetched as soon as it arrives, beside the queue, so the
        /// queue only waits for what is really slow. Work that throws is handed to <paramref name="onError"/>.
        /// </summary>
        private void RunInEventQueue(bool mustQueue, Action work, Action<Exception> onError)
        {
            lock (_eventQueue.Lock)
            {
                if (mustQueue || _eventQueue.Pending > 0)
                {
                    _eventQueue.Pending++;
                    _eventQueue.Tail = _eventQueue.Tail.ContinueWith(_ =>
                    {
                        try
                        {
                            RunGuarded(work, onError);
                        }
                        finally
                        {
                            lock (_eventQueue.Lock) _eventQueue.Pending--;
                        }
                    }, TaskScheduler.Default);
                    return;
                }
            }
            RunGuarded(work, onError);
        }

        internal static void RunGuarded(Action work, Action<Exception> onError)
        {
            try
            {
                work();
            }
            catch (Exception ex)
            {
                try
                {
                    onError(ex);
                }
                catch (Exception answerError)
                {
                    Libs.Trace.Tracer.Info("[Journal] could not answer a failed browser message: {0}", answerError.Message);
                }
            }
        }

        /// <summary>The answer to a browser event whose handling threw: not written, send it again.</summary>
        internal static Action<Exception> RejectOnError(WebSocketDeviceHost client, string eventId)
        {
            return ex =>
            {
                Libs.Trace.Tracer.Info("[Journal] browser event '{0}' failed: {1}", eventId, ex.Message);
                Reply(client, new JObject { ["op"] = "EventRejected", ["id"] = eventId, ["error"] = "not written: " + ex.Message, ["retry"] = true });
            };
        }

        /// <summary>
        /// MBA-634 (review of #143, round 3): starts loading the master's certificate when the reading arrives, beside the
        /// ordered queue. Null when the open session holds one for the master already (or nothing to load).
        /// </summary>
        private static Task<JArray> PrefetchManualCertificate(Journal.SessionJournal journal, JObject data)
        {
            var master = data["master"]?.Type == JTokenType.String ? ((string)data["master"]).Trim() : null;
            if (string.IsNullOrEmpty(master) || ManualCertificateSource == null) return null;
            var held = journal.CertificateOf(master);
            if (held != null && (!(held is JArray table) || table.Count > 0)) return null;
            return LoadManualCertificateShared(master);
        }

        /// <summary>The certificate loads still running, one per master (review of #143, round 4).</summary>
        private static readonly ConcurrentDictionary<string, Lazy<Task<JArray>>> ManualCertificateLoads =
            new ConcurrentDictionary<string, Lazy<Task<JArray>>>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// MBA-634 (review of #143, round 4): the master's certificate load, shared by every reading that asks while it
        /// runs - a burst of readings for one master (a reconnect resending them) makes one database read, not one each.
        /// The entry goes once the load ends; by then the first reading puts the certificate in the session, or the
        /// miss is cached.
        /// </summary>
        private static Task<JArray> LoadManualCertificateShared(string master)
        {
            Lazy<Task<JArray>> mine = null;
            mine = new Lazy<Task<JArray>>(() => LoadManualCertificateAsync(master).ContinueWith(load =>
            {
                ((ICollection<KeyValuePair<string, Lazy<Task<JArray>>>>)ManualCertificateLoads)
                    .Remove(new KeyValuePair<string, Lazy<Task<JArray>>>(master, mine));
                return load.Result;
            }, TaskContinuationOptions.ExecuteSynchronously));
            return ManualCertificateLoads.GetOrAdd(master, mine).Value;
        }

        /// <summary>How many times a reading is prepared again when its session changed before it was written.</summary>
        private const int ManualSessionAttempts = 3;

        /// <summary>
        /// MBA-634 (review of #143): prepares a manual reading and journals it in the session its certificate is in - the
        /// write refuses another session, and the reading is prepared again in the open one. Answers it.
        /// </summary>
        private void RecordManualReading(WebSocketDeviceHost client, Journal.SessionJournal journal, string id, JObject data,
            Task<JArray> prefetched)
        {
            for (int attempt = 0; attempt < ManualSessionAttempts; attempt++)
            {
                // a retry of one already saved needs only its answer: no certificate lookup, nothing journaled again
                bool isRetry = journal.HasBrowserEvent(id);
                string preparedIn = isRetry ? null : PrepareManualReading(journal, data, prefetched);
                if (!isRetry && preparedIn == null)
                {
                    // no session can be opened: written later with its certificate, never now without it (round 3)
                    Reply(client, new JObject { ["op"] = "EventRejected", ["id"] = id, ["error"] = "no session can be opened yet", ["retry"] = true });
                    return;
                }
                var result = RecordAndAnswer(client, journal, id, ManualReadingEvent, data, true, preparedIn);
                if (result != Journal.SessionJournal.BrowserEventResult.SessionChanged) return;
            }
            Reply(client, new JObject { ["op"] = "EventRejected", ["id"] = id, ["error"] = "the session kept changing", ["retry"] = true });
        }

        /// <summary>The fields VCT reads from a ManualReading; null when they are all there and right.</summary>
        internal static string ValidateManualReading(JObject data)
        {
            if (!IsShortText(data["readingId"], MaxManualTextLength)) return "ManualReading needs readingId (text, up to " + MaxManualTextLength + ")";
            if (!IsWholeNumber(data["orderDetailsItemId"], 1, int.MaxValue)) return "ManualReading needs orderDetailsItemId";
            if (!IsShortText(data["master"], MaxManualTextLength)) return "ManualReading needs master (the Master Instrument's MABA id)";
            if (!IsWholeNumber(data["channel"], 1, MaxManualChannel))
                return "ManualReading channel must be a whole number from 1 to " + MaxManualChannel;
            if (!IsOptionalText(data["point"], MaxManualPointLength)) return "ManualReading point must be text up to " + MaxManualPointLength;
            if (!IsOptionalText(data["units"], MaxManualUnitsLength)) return "ManualReading units must be text up to " + MaxManualUnitsLength;
            if (!IsPlainLocalTime(data["time"]) || ParseLocalTime(data["time"]) == null)
                return "ManualReading time must be station local time like 2026-12-17T08:30:00, without an offset";
            // Empty and non-numeric values are refused here too (MBA-634 criterion 8), not only on the page.
            var value = data["value"];
            if (value == null || (value.Type != JTokenType.Integer && value.Type != JTokenType.Float)) return "ManualReading value must be a number";
            double number;
            try { number = (double)value; }
            catch (OverflowException) { return "ManualReading value must be a number"; }
            if (double.IsNaN(number) || double.IsInfinity(number)) return "ManualReading value must be a number";
            return null;
        }

        /// <summary>The fields VCT reads from a ManualReadingDeleted; null when they are there.</summary>
        internal static string ValidateManualReadingDeleted(JObject data)
        {
            if (!IsShortText(data["readingId"], MaxManualTextLength)) return "ManualReadingDeleted needs readingId";
            if (!IsWholeNumber(data["orderDetailsItemId"], 1, int.MaxValue)) return "ManualReadingDeleted needs orderDetailsItemId";
            return null;
        }

        /// <summary>A whole number from <paramref name="min"/> to <paramref name="max"/> - also when it is too big for a long.</summary>
        internal static bool IsWholeNumber(JToken token, long min, long max)
        {
            // Newtonsoft keeps a JSON integer as a long, and one too big for a long as a BigInteger
            if (!(token is JValue value) || token.Type != JTokenType.Integer || !(value.Value is long number)) return false;
            return number >= min && number <= max;
        }

        /// <summary>
        /// The time as the browser sent it is station local time: plain text without an offset, or what Newtonsoft made
        /// of such text (a Date of unspecified kind). One with Z or an offset is refused - it would be read on the
        /// machine's zone here and on the station's for its UTC (review of #143).
        /// </summary>
        private static bool IsPlainLocalTime(JToken token)
        {
            if (token == null) return false;
            if (token.Type == JTokenType.String) return PlainLocalTime.IsMatch(((string)token).Trim());
            if (token.Type == JTokenType.Date && token is JValue date)
            {
                return date.Value is DateTime time && time.Kind == DateTimeKind.Unspecified;
            }
            return false;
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
        /// time with its UTC. Whatever the browser sent in those fields is replaced. Runs on the manual queue, outside
        /// the journal's lock: the certificate may come from the database.
        /// </summary>
        /// <returns>The session the reading must be written in (where its certificate is), or null when none is open.</returns>
        internal string PrepareManualReading(Journal.SessionJournal journal, JObject data, Task<JArray> prefetched = null)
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
            // No session can be opened: the reading is refused for a retry anyway, so nothing is loaded for it.
            if (journal.EnsureSession("manual reading") == null)
            {
                data["corrected"] = JValue.CreateNull();
                data["correction"] = "unavailable";
                return null;
            }

            var held = journal.CertificateOf(master, out var session);
            JArray table = held as JArray;
            string status = null;
            if (held != null && table == null)
            {
                // Review of #143: the session corrects this sensor otherwise (a logger's ITS-90 coefficients). Never
                // overwrite that with a table; a typed reading in °C has no table to be corrected with here.
                Libs.Trace.Tracer.Info("[Journal] master '{0}' has a certificate in the session that is not a table: manual readings uncorrected", master);
                status = "noCertificate";
            }
            else if (table == null || table.Count == 0)
            {
                // loaded when the reading arrived, beside the queue (review of #143, round 3); else now
                var loaded = (prefetched ?? LoadManualCertificateShared(master)).GetAwaiter().GetResult();
                var recordedIn = loaded != null && loaded.Count > 0 ? journal.RecordCertificateIn(master, loaded) : null;
                if (recordedIn != null)
                {
                    table = loaded;
                    session = recordedIn;
                }
                else
                {
                    table = null;
                    // loaded but not journaled (no session, a write failure): uncorrected, as a failed read
                    status = loaded == null || loaded.Count > 0 ? "unavailable" : "noCertificate";
                }
            }

            var value = (double)data["value"];
            var corrected = table == null ? (double?)null : CorrectManualReading(table, value);
            data["corrected"] = corrected.HasValue ? new JValue(corrected.Value) : JValue.CreateNull();
            data["correction"] = corrected.HasValue ? "certificate" : (status ?? "unavailable");
            return session;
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
        /// again for <see cref="ManualCertificateRetry"/> - and keeps its answer meanwhile: "none on file" stays
        /// that, never turned into a failed read (review of #143). The wait holds no thread (review of #143, round 4):
        /// only the database read itself runs on the pool.
        /// </summary>
        private static async Task<JArray> LoadManualCertificateAsync(string master)
        {
            var source = ManualCertificateSource;
            if (source == null) return null;
            if (ManualCertificateMisses.TryGetValue(master, out var miss) && DateTime.UtcNow - miss.At < ManualCertificateRetry)
            {
                return miss.NoneOnFile ? new JArray() : null;
            }

            JArray rows = null;
            try
            {
                var read = Task.Run(() => source(master));
                if (await Task.WhenAny(read, Task.Delay(ManualCertificateTimeout)).ConfigureAwait(false) == read)
                {
                    rows = await read.ConfigureAwait(false);
                }
                else
                {
                    // a read that fails after it was given up on is observed here, never left unobserved
                    _ = read.ContinueWith(late => late.Exception, TaskContinuationOptions.OnlyOnFaulted);
                    Libs.Trace.Tracer.Info("[Journal] certificate of master '{0}' not read within {1} s", master, ManualCertificateTimeout.TotalSeconds);
                }
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] certificate of master '{0}' not read: {1}", master, ex.GetBaseException().Message);
                rows = null;
            }

            if (rows == null || rows.Count == 0) ManualCertificateMisses[master] = new CertificateMiss { At = DateTime.UtcNow, NoneOnFile = rows != null };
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
