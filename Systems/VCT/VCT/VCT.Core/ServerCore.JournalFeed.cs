using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Maba.VCT.Common;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.ComLayer.Com_Layer;
using Maba.VCT.Core.Device;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core
{
    /// <summary>
    /// MBA-1012 PR 3: browsers fed from the session journal.
    /// <para>
    /// A browser sends <c>{"op":"Subscribe","session":"&lt;id or null&gt;","fromSeq":N}</c> (-1: from
    /// now, what a page that has just opened sends; its last seq when it reconnects). VCT
    /// answers <c>{"op":"Subscribed","session":"&lt;id&gt;","afterSeq":N,"resumed":true|false}</c> -
    /// again whenever a new session starts - and then sends every reading after N, oldest first, then
    /// each new one as it is written. A reading goes out as the LoggerData line the browser already
    /// parses, labelled with that browser's own associations, with <c>Seq</c> and <c>Session</c>
    /// added. Without a journal VCT answers <c>{"op":"Subscribed","journal":false}</c> and the
    /// browser stays on the plain broadcast; an older VCT does not answer at all.
    /// </para>
    /// </summary>
    public partial class ServerCore
    {
        private Journal.JournalFeed _journalFeed;

        /// <summary>The feed over the journal on the bus, or null.</summary>
        internal Journal.JournalFeed JournalFeed => _journalFeed;

        private void StartJournalFeed(Journal.SessionJournal journal)
        {
            StopJournalFeed();
            if (journal == null) return;
            try
            {
                _journalFeed = new Journal.JournalFeed(journal);
            }
            catch (Exception ex)
            {
                _journalFeed = null;
                Libs.Trace.Tracer.Info("[Journal feed] NOT started: {0}", ex.Message);
            }
        }

        private void StopJournalFeed()
        {
            var feed = _journalFeed;
            _journalFeed = null;
            try
            {
                feed?.Dispose();
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal feed] Dispose: {0}", ex.Message);
            }
        }

        /// <summary>A JSON-envelope message from a browser (see <see cref="WebSocketDeviceHost.TryHandleEnvelope"/>).</summary>
        internal void HandleEnvelope(WebSocketDeviceHost client, JObject message)
        {
            var op = (string)message["op"];
            try
            {
                if (string.Equals(op, "Subscribe", StringComparison.OrdinalIgnoreCase))
                {
                    Subscribe(client, message);
                    return;
                }
                if (string.Equals(op, "Event", StringComparison.OrdinalIgnoreCase))
                {
                    RecordBrowserEvent(client, message);
                    return;
                }
                /*  MBA-1122: which station PC this is. The browser has no other way to learn the PC's name,
                    and saves send it so the USB/network choice is kept per station (MBA-1071 / MBA-1126;
                    MBA-1129 dropped the per-station COM port it was first added for). Read-only, nothing
                    journaled. An older VCT answers "unknown op", and the app then saves with no station. */
                if (string.Equals(op, "GetStation", StringComparison.OrdinalIgnoreCase))
                {
                    Reply(client, new JObject { ["op"] = "Station", ["name"] = Environment.MachineName });
                    return;
                }
                /*  MBA-1129: the instruments this station has identified, so the logger dialog can say whether the
                    chosen logger is connected and pre-select the one that is (matching the serial to the database).
                    Read-only, nothing journaled. An older VCT answers "unknown op"; the app then shows no status. */
                if (string.Equals(op, "GetDevices", StringComparison.OrdinalIgnoreCase))
                {
                    Reply(client, new JObject { ["op"] = "Devices", ["devices"] = DescribeDevices() });
                    return;
                }
                // MBA-634 (review of #143, round 3): these read or change what the events wrote, so they wait for the
                // events queued before them (and run at once when none is)
                Action read = null;
                if (string.Equals(op, "GetSetup", StringComparison.OrdinalIgnoreCase)) read = () => SendSetup(client);
                else if (string.Equals(op, "GetEvents", StringComparison.OrdinalIgnoreCase)) read = () => SendEvents(client, message);
                else if (string.Equals(op, "GetSamples", StringComparison.OrdinalIgnoreCase)) read = () => SendSamples(client, message);
                else if (string.Equals(op, "ListSessions", StringComparison.OrdinalIgnoreCase)) read = () => SendSessions(client);
                else if (string.Equals(op, "ConfirmSamples", StringComparison.OrdinalIgnoreCase)) read = () => ConfirmSamples(client, message);
                if (read != null)
                {
                    RunInEventQueue(false, read, ex =>
                    {
                        Libs.Trace.Tracer.Info("[WS RX] #{0} envelope '{1}' failed: {2}", client.SN, op, ex.Message);
                        Reply(client, new JObject { ["op"] = "Error", ["error"] = ex.Message, ["for"] = op });
                    });
                    return;
                }
                Libs.Trace.Tracer.Info("[WS RX] #{0} unknown envelope op '{1}'", client.SN, op);
                Reply(client, new JObject { ["op"] = "Error", ["error"] = "unknown op", ["for"] = op });
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[WS RX] #{0} envelope '{1}' failed: {2}", client.SN, op, ex.Message);
                Reply(client, new JObject { ["op"] = "Error", ["error"] = ex.Message, ["for"] = op });
            }
        }

        private void Subscribe(WebSocketDeviceHost client, JObject message)
        {
            var feed = _journalFeed;
            if (feed == null)
            {
                client.SetJournalSubscription(null);
                Reply(client, new JObject { ["op"] = "Subscribed", ["journal"] = false });
                return;
            }

            var session = message["session"]?.Type == JTokenType.String ? (string)message["session"] : null;
            // -1 (or any negative) = from now; absent = from the start of the session.
            long fromSeq = 0;
            var from = message["fromSeq"];
            if (from != null && (from.Type == JTokenType.Integer || from.Type == JTokenType.Float))
            {
                fromSeq = Math.Max(-1, (long)from);
            }
            // MBA-1012 5d: the open session from this time on (see JournalFeed.Subscribe); fromSeq is then not used.
            // A browser sends fromSeq -1 with it, so a VCT that does not know fromTime gives it "from now".
            DateTime? fromTime = null;
            var fromTimeToken = message["fromTime"];
            if (fromTimeToken != null && fromTimeToken.Type != JTokenType.Null)
            {
                fromTime = ParseLocalTime(fromTimeToken);
                if (fromTime == null)
                {
                    Reply(client, new JObject { ["op"] = "Error", ["error"] = "fromTime must be a time like 2026-12-10T08:30:00", ["for"] = "Subscribe" });
                    return;
                }
            }

            Libs.Trace.Tracer.Info("[Journal feed] #{0} subscribes: session {1}, after seq {2}{3} (open: {4})",
                client.SN, session ?? "none", fromSeq,
                fromTime.HasValue ? ", from " + fromTime.Value.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) : "",
                feed.SessionId ?? "none");
            client.SetJournalSubscription(null);
            var pending = new PendingSubscription();
            string startSession = null;
            long startSeq = 0;
            var subscription = feed.Subscribe(session, fromSeq, new ClientFeedSink(this, client, fromTime), (s, seq) =>
            {
                // Inside the feed's lock: from here on the plain broadcast skips what the feed sends.
                startSession = s;
                startSeq = seq;
                client.SetJournalSubscription(pending, s, seq);
            }, client.ConnectedAt, fromTime);
            pending.Inner = subscription;
            client.SetJournalSubscription(subscription, startSession, startSeq, disposePrevious: false);
        }

        /// <summary>Longest browser event data accepted, as JSON text.</summary>
        internal const int MaxBrowserEventLength = 256 * 1024;

        private static readonly System.Text.RegularExpressions.Regex BrowserEventType =
            new System.Text.RegularExpressions.Regex("^[A-Z][A-Za-z0-9]{2,40}$");

        /// <summary>
        /// MBA-1012 PR 5: <c>{"op":"Event","id":"&lt;browser's id&gt;","type":"LoggerSetup","data":{...}}</c>
        /// - one change the calibrator made, journaled before it counts. Answered
        /// <c>{"op":"EventSaved","id","seq","session"}</c> (also for a retry of one already saved, with its
        /// first seq) or <c>{"op":"EventRejected","id","error","retry"}</c>; <c>retry</c> true means the same
        /// event may be sent again later. Subscribed tabs then get it from the feed as
        /// <c>{"op":"Event",...}</c>. VCT acts on <c>LoggerRemoved</c> itself: a connected logger is read
        /// back and stopped.
        /// </summary>
        private void RecordBrowserEvent(WebSocketDeviceHost client, JObject message)
        {
            var id = message["id"]?.Type == JTokenType.String ? ((string)message["id"]).Trim() : null;
            var type = message["type"]?.Type == JTokenType.String ? ((string)message["type"]).Trim() : null;
            var data = message["data"] as JObject ?? new JObject();

            string error = null;
            if (string.IsNullOrEmpty(id) || id.Length > 64) error = "id missing or longer than 64";
            else if (type == null || !BrowserEventType.IsMatch(type)) error = "type must be a name like LoggerSetup";
            else if (Journal.SessionJournal.VctEventTypes.Contains(type)) error = "type " + type + " is written by VCT only";
            else if (data.ToString(Newtonsoft.Json.Formatting.None).Length > MaxBrowserEventLength) error = "data longer than " + MaxBrowserEventLength;
            else error = ValidateKnownBrowserEvent(type, data);
            if (error != null)
            {
                Reply(client, new JObject { ["op"] = "EventRejected", ["id"] = id, ["error"] = error, ["retry"] = false });
                return;
            }

            var journal = MainEventsBus?.Journal;
            if (journal == null)
            {
                Reply(client, new JObject { ["op"] = "EventRejected", ["id"] = id, ["error"] = "no journal on this station", ["retry"] = false });
                return;
            }

            // MBA-634 (review of #143): events are journaled in the order they came; manual readings and their deletes off
            // the message thread - a reading may wait for its master's certificate, fetched from now on beside the queue
            var isManualReading = string.Equals(type, ManualReadingEvent, StringComparison.Ordinal);
            var isManualEvent = isManualReading || string.Equals(type, ManualReadingDeletedEvent, StringComparison.Ordinal);
            var prefetched = isManualReading && !journal.HasBrowserEvent(id) ? PrefetchManualCertificate(journal, data) : null;
            RunInEventQueue(isManualEvent, () =>
            {
                // a closed session's manual copy is recorded in its folder, without opening a session for it
                // MBA-1094: and so is a closed session's sensors-table delivery
                var isManualConfirm = string.Equals(type, "ManualReadingsConfirmed", StringComparison.Ordinal);
                if (isManualConfirm || string.Equals(type, "SensorTablesConfirmed", StringComparison.Ordinal))
                {
                    var confirmed = isManualConfirm
                        ? journal.ConfirmClosedManual((string)data["session"], (long)data["upToSeq"])
                        : journal.ConfirmClosedSensorTables((string)data["session"], (long)data["upToSeq"]);
                    if (confirmed == Journal.SessionJournal.ClosedConfirmResult.Written)
                    {
                        Reply(client, new JObject { ["op"] = "EventSaved", ["id"] = id, ["seq"] = 0, ["session"] = (string)data["session"] });
                        return;
                    }
                    if (confirmed == Journal.SessionJournal.ClosedConfirmResult.Failed)
                    {
                        // review of #143, round 3: never answered saved (the page would not send it again), never written
                        // into a session opened for it
                        Reply(client, new JObject { ["op"] = "EventRejected", ["id"] = id, ["error"] = "the copy could not be recorded", ["retry"] = true });
                        return;
                    }
                }
                if (isManualReading) RecordManualReading(client, journal, id, data, prefetched);
                else RecordAndAnswer(client, journal, id, type, data, false, null);
            }, RejectOnError(client, id));
        }

        /// <summary>
        /// Journals one checked browser event and answers it (EventSaved / EventRejected). With
        /// <paramref name="expectedSession"/>, nothing is written or answered when another session is open
        /// (<see cref="Journal.SessionJournal.BrowserEventResult.SessionChanged"/>): the caller prepares it again.
        /// </summary>
        private Journal.SessionJournal.BrowserEventResult RecordAndAnswer(WebSocketDeviceHost client, Journal.SessionJournal journal,
            string id, string type, JObject data, bool isManualReading, string expectedSession)
        {
            var result = journal.RecordBrowserEvent(id, type, data, expectedSession, out var seq, out var sessionId);
            switch (result)
            {
                case Journal.SessionJournal.BrowserEventResult.SessionChanged:
                    return result;
                case Journal.SessionJournal.BrowserEventResult.Saved:
                case Journal.SessionJournal.BrowserEventResult.AlreadySaved:
                    Libs.Trace.Tracer.Info("[Journal] #{0} browser event {1} '{2}' {3} at seq {4}", client.SN, type, id,
                        result == Journal.SessionJournal.BrowserEventResult.Saved ? "saved" : "already saved", seq);
                    var saved = new JObject { ["op"] = "EventSaved", ["id"] = id, ["seq"] = seq, ["session"] = sessionId };
                    if (isManualReading) AddManualReadingAnswer(journal, id, saved);
                    Reply(client, saved);
                    if (result == Journal.SessionJournal.BrowserEventResult.Saved)
                    {
                        // review of #143, round 3: answered already - a failure here is logged, never a second answer
                        try
                        {
                            ActOnBrowserEvent(type, data);
                        }
                        catch (Exception ex)
                        {
                            Libs.Trace.Tracer.Info("[Journal] acting on browser event {0} '{1}' failed: {2}", type, id, ex.Message);
                        }
                    }
                    break;
                default:
                    Reply(client, new JObject
                    {
                        ["op"] = "EventRejected",
                        ["id"] = id,
                        ["error"] = result == Journal.SessionJournal.BrowserEventResult.NoSession ? "no session can be opened yet" : "not written",
                        ["retry"] = true,
                    });
                    break;
            }
            return result;
        }

        /// <summary>The fields VCT itself relies on, for the event types it reads; any other type is kept as sent.</summary>
        internal static string ValidateKnownBrowserEvent(string type, JObject data)
        {
            switch (type)
            {
                case "LoggerSetup":
                    if (data["loggerId"]?.Type != JTokenType.String || string.IsNullOrWhiteSpace((string)data["loggerId"])) return "LoggerSetup needs loggerId";
                    foreach (var field in new[] { "rate", "interval", "channels" })
                    {
                        if (!IsTextOrNumber(data[field])) return "LoggerSetup " + field + " must be text";
                    }
                    if (data["sensors"] != null && !(data["sensors"] is JArray)) return "LoggerSetup sensors must be a list";
                    // MBA-1012 5d (review of #123): VCT labels replayed readings from these, as the live path from the
                    // SensorsAssociations they copy.
                    if (data["associations"] != null && data["associations"].Type != JTokenType.Null)
                    {
                        if (!(data["associations"] is JArray associations)) return "LoggerSetup associations must be a list";
                        if (associations.Any(a => !(a is JObject) || a["deviceId"]?.Type != JTokenType.String || string.IsNullOrWhiteSpace((string)a["deviceId"])))
                            return "every LoggerSetup association needs deviceId";
                        if (associations.Any(a => !IsTextOrNumber(a["loggerId"]) || !IsTextOrNumber(a["batchId"]) || !IsTextOrNumber(a["batchChannels"])
                            || !IsTextOrNumber(a["units"]) || !IsTextOrNumber(a["resolution"])))
                            return "LoggerSetup association loggerId, batchId, batchChannels, units and resolution must be text";
                    }
                    if (data["sensors"] is JArray sensors)
                    {
                        if (sensors.Any(s => !(s is JObject) || s["sensorId"]?.Type != JTokenType.String || string.IsNullOrWhiteSpace((string)s["sensorId"])))
                            return "every LoggerSetup sensor needs sensorId";
                        if (sensors.Any(s => !IsTextOrNumber(s["channels"]) || !IsTextOrNumber(s["units"]) || !IsTextOrNumber(s["resolution"])))
                            return "LoggerSetup sensor channels, units and resolution must be text";
                    }
                    return null;
                case "LoggerRemoved":
                    return data["loggerId"]?.Type == JTokenType.String && !string.IsNullOrWhiteSpace((string)data["loggerId"]) ? null : "LoggerRemoved needs loggerId";
                case "ReportSent":
                    // MBA-1012 6c: the device whose report went out; the session ends once every device with a cycle has one
                    if (data["orderDetailsItemId"]?.Type != JTokenType.Integer || (long)data["orderDetailsItemId"] <= 0)
                        return "ReportSent needs orderDetailsItemId";
                    if (data["reportNumber"] != null && data["reportNumber"].Type != JTokenType.Null && data["reportNumber"].Type != JTokenType.String)
                        return "ReportSent reportNumber must be text";
                    return null;
                case ManualReadingEvent:
                    return ValidateManualReading(data);
                case ManualReadingDeletedEvent:
                    return ValidateManualReadingDeleted(data);
                case "ManualReadingsConfirmed":
                    // MBA-634: how far a session's manual readings are in the database; retention waits for it
                    if (data["session"]?.Type != JTokenType.String || !IsWholeNumber(data["upToSeq"], 0, long.MaxValue))
                        return "ManualReadingsConfirmed needs session and upToSeq";
                    return null;
                case "SensorTableState":
                    // MBA-1094: one device's sensors-table rows as the station has them; retention waits for their delivery
                    if (data["orderDetailsItemId"]?.Type != JTokenType.Integer || (long)data["orderDetailsItemId"] <= 0)
                        return "SensorTableState needs orderDetailsItemId";
                    if (!(data["rows"] is JArray stateRows) || stateRows.Any(r => !(r is JObject)))
                        return "SensorTableState needs rows";
                    return null;
                case "SensorTablesConfirmed":
                    // MBA-1094: how far a session's sensors-table states are in the database
                    if (data["session"]?.Type != JTokenType.String || !IsWholeNumber(data["upToSeq"], 0, long.MaxValue))
                        return "SensorTablesConfirmed needs session and upToSeq";
                    return null;
                case "SensorRemoved":
                    if (data["loggerId"] != null && data["loggerId"].Type != JTokenType.Null && data["loggerId"].Type != JTokenType.String)
                        return "SensorRemoved loggerId must be text";
                    return data["sensorId"]?.Type == JTokenType.String && !string.IsNullOrWhiteSpace((string)data["sensorId"]) ? null : "SensorRemoved needs sensorId";
                default:
                    return null;
            }
        }

        /// <summary>Absent, null, text or a number: what the setup's fields are read as.</summary>
        private static bool IsTextOrNumber(JToken token)
        {
            return token == null || token.Type == JTokenType.Null || token.Type == JTokenType.String
                || token.Type == JTokenType.Integer || token.Type == JTokenType.Float;
        }

        /// <summary>
        /// MBA-1012 PR 5 (Jira 38697): a logger removed from the session that is still connected is read
        /// back - what it holds up to now is kept - and stopped, so nothing is recorded after the removal.
        /// Found by the MABA id the browsers named it by, or - after a restart, before any browser has -
        /// by the serial the session bound to that id. One not connected now is held stopped when it is
        /// identified again (HardwareDeviceHost.ApplyJournalOnIdentification).
        /// </summary>
        private void ActOnBrowserEvent(string type, JObject data)
        {
            if (!string.Equals(type, "LoggerRemoved", StringComparison.Ordinal)) return;
            var loggerId = ((string)data["loggerId"]).Trim();
            var serials = new HashSet<string>(MainEventsBus?.Journal?.SerialsOf(loggerId) ?? new List<string>(), StringComparer.Ordinal);
            var devices = new List<Device.HardwareDeviceHost>();
            DeviceHost_Slim.MyReadLock(list =>
            {
                devices.AddRange(list.Values.Where(d => d != null
                    && (string.Equals(d.LastKnownLoggerId, loggerId, StringComparison.OrdinalIgnoreCase) || serials.Contains(d.SN))));
            });
            foreach (var device in devices)
            {
                if (device.ScanStopped) continue;
                Libs.Trace.Tracer.Info("[Journal] logger {0} (SN={1}) removed from the session: reading back what it holds, then stopping it", loggerId, device.SN);
                device.RequestStopScanning("removed from the session");
            }
        }

        /// <summary>
        /// MBA-1012 PR 5: <c>{"op":"GetSetup"}</c> - the open session's logger setup, rebuilt from the
        /// journal (each logger's last LoggerSetup, minus the removals since). Answered
        /// <c>{"op":"Setup","journal":true,"session","hasSetup","loggers":[...]}</c>; the page sends a reconnect's
        /// setup from this, never from a copy in its own memory, so a removed logger cannot come back.
        /// <c>hasSetup</c> tells an empty list after every logger was removed from a session never set up,
        /// where the page falls back to its own copy.
        /// </summary>
        private void SendSetup(WebSocketDeviceHost client)
        {
            var journal = MainEventsBus?.Journal;
            if (journal == null)
            {
                Reply(client, new JObject { ["op"] = "Setup", ["journal"] = false });
                return;
            }
            var loggers = journal.GetSetup(out var sessionId, out var hasSetup);
            Reply(client, new JObject
            {
                ["op"] = "Setup",
                ["journal"] = true,
                ["session"] = sessionId,
                ["hasSetup"] = hasSetup,
                ["loggers"] = new JArray(loggers),
            });
        }

        /// <summary>Most events one GetEvents answer carries, and the default.</summary>
        internal const int MaxEventsPerAnswer = 1000;
        internal const int DefaultEventsPerAnswer = 200;
        /// <summary>About how much event text one GetEvents answer carries (one event always goes, up to <see cref="MaxBrowserEventLength"/>).</summary>
        internal const int MaxEventsAnswerChars = 1024 * 1024;

        /// <summary>
        /// MBA-1012 5d: <c>{"op":"GetEvents","types":["CycleState",...],"fromSeq":N,"limit":N,"session":"..."}</c> - the open
        /// session's events of those types after seq N (absent: from its start), oldest first, without the
        /// readings. A page reads back what the calibrator did on this station without replaying them.
        /// Answered <c>{"op":"Events","journal":true,"session","events":[{seq,pc,type,id?,data}],"more","lastSeq","restarted"}</c>;
        /// when <c>more</c> is true the page asks again from <c>lastSeq</c>, naming the <c>session</c> of the first
        /// page. <c>restarted</c> true: that session is no longer the open one, so this answer is the open one's
        /// from its start and what the page read before is dropped. A browser event's id is its
        /// <c>id</c>, not part of its data, as the feed sends it. <c>types</c> is required, so a page never
        /// pulls every event by mistake; any type can be asked for, VCT's own included.
        /// </summary>
        private void SendEvents(WebSocketDeviceHost client, JObject message)
        {
            var journal = MainEventsBus?.Journal;
            if (journal == null)
            {
                Reply(client, new JObject { ["op"] = "Events", ["journal"] = false });
                return;
            }

            var types = (message["types"] as JArray)?.Where(t => t.Type == JTokenType.String)
                .Select(t => ((string)t).Trim()).Where(t => t.Length > 0).ToList();
            if (types == null || types.Count == 0)
            {
                Reply(client, new JObject { ["op"] = "Error", ["error"] = "types must list the event types wanted", ["for"] = "GetEvents" });
                return;
            }
            long fromSeq = 0;
            var from = message["fromSeq"];
            if (from != null && (from.Type == JTokenType.Integer || from.Type == JTokenType.Float)) fromSeq = Math.Max(0, (long)from);
            int limit = DefaultEventsPerAnswer;
            var limitToken = message["limit"];
            if (limitToken != null && limitToken.Type == JTokenType.Integer) limit = (int)Math.Max(1, Math.Min(MaxEventsPerAnswer, (long)limitToken));
            // Review of #122: a seq means nothing outside its session. A page that names the session its
            // earlier pages came from, when that is no longer the open one, is answered from the start of
            // the open one, with restarted: true, so it drops what it read and never mixes two sessions.
            var askedSession = message["session"]?.Type == JTokenType.String ? (string)message["session"] : null;

            var typeSet = new HashSet<string>(types, StringComparer.Ordinal);
            IList<JObject> found;
            string sessionId;
            bool more;
            long lastSeq;
            bool restarted = false;
            // MBA-634 (review of #143): "closedSession" reads a closed session still on disk instead of the open one, so
            // the page can copy the manual readings of a session that closed before they were all in the database.
            var closedSession = message["closedSession"]?.Type == JTokenType.String ? (string)message["closedSession"] : null;
            if (closedSession != null)
            {
                found = journal.ReadClosedEvents(closedSession, fromSeq, typeSet, limit, MaxEventsAnswerChars, out more, out lastSeq);
                if (found == null)
                {
                    Reply(client, new JObject { ["op"] = "Error", ["error"] = "no closed session " + closedSession + " on this station", ["for"] = "GetEvents" });
                    return;
                }
                sessionId = closedSession;
            }
            else
            {
                found = journal.ReadEvents(fromSeq, typeSet, limit, MaxEventsAnswerChars, out sessionId, out more, out lastSeq);
                if (askedSession != null && fromSeq > 0 && !string.Equals(askedSession, sessionId, StringComparison.Ordinal))
                {
                    restarted = true;
                    found = journal.ReadEvents(0, typeSet, limit, MaxEventsAnswerChars, out sessionId, out more, out lastSeq);
                }
            }
            var events = new JArray();
            foreach (var evt in found)
            {
                var data = evt["data"] as JObject ?? new JObject();
                var item = new JObject { ["seq"] = evt["seq"], ["pc"] = evt["pc"], ["type"] = evt["type"] };
                if (data["eventId"]?.Type == JTokenType.String)
                {
                    data = (JObject)data.DeepClone();
                    item["id"] = data["eventId"];
                    data.Remove("eventId");
                }
                item["data"] = data;
                events.Add(item);
            }
            Reply(client, new JObject
            {
                ["op"] = "Events",
                ["journal"] = true,
                ["session"] = sessionId,
                ["events"] = events,
                ["more"] = more,
                ["lastSeq"] = lastSeq,
                ["restarted"] = restarted,
                ["closed"] = closedSession != null,
            });
        }

        /// <summary>Most scans one GetSamples answer carries, and the default.</summary>
        internal const int MaxSamplesPerAnswer = 2000;
        internal const int DefaultSamplesPerAnswer = 500;
        /// <summary>About how much journal text one GetSamples answer is built from; the answer is about twice that.</summary>
        internal const int MaxSamplesAnswerChars = 512 * 1024;

        /// <summary>The station's time zone, for the samples' UTC (tests set another).</summary>
        internal TimeZoneInfo StationZone { get; set; } = TimeZoneInfo.Local;

        /// <summary>
        /// MBA-1012 6a: <c>{"op":"GetSamples","fromSeq":N,"limit":N,"session":"..."}</c> - the open session's scans
        /// after seq N (absent: from its start), oldest first, ready to copy to the database: every channel of the
        /// scan with its raw value, corrected value (null when there is none), flag, sensor and units, and the
        /// scan's station time and UTC. Answered
        /// <c>{"op":"Samples","journal":true,"session","scans":[{seq,logger,serial,time,utc,channels:[{ch,sensor,raw,value,units,flag}]}],"more","lastSeq","restarted","db"}</c>
        /// (db, 6c-2: the database the session began on, PROD / STAGE, null before 6c-2),
        /// paged as GetEvents (a page naming a session that is no longer open gets the open one from its start,
        /// with <c>restarted</c>). <c>busy</c> true: the session's files are still being read - ask again shortly.
        /// <c>skipped</c> counts the rows of the page that could not be built (no configuration for them, a time
        /// that cannot be read, no channel), with up to 20 of their seqs in <c>skippedSeqs</c>.
        /// </summary>
        private void SendSamples(WebSocketDeviceHost client, JObject message)
        {
            var journal = MainEventsBus?.Journal;
            var feed = _journalFeed;
            if (journal == null || feed == null)
            {
                Reply(client, new JObject { ["op"] = "Samples", ["journal"] = false });
                return;
            }

            long fromSeq = 0;
            var from = message["fromSeq"];
            if (from != null && (from.Type == JTokenType.Integer || from.Type == JTokenType.Float)) fromSeq = Math.Max(0, (long)from);
            int limit = DefaultSamplesPerAnswer;
            var limitToken = message["limit"];
            if (limitToken != null && limitToken.Type == JTokenType.Integer) limit = (int)Math.Max(1, Math.Min(MaxSamplesPerAnswer, (long)limitToken));
            var askedSession = message["session"]?.Type == JTokenType.String ? (string)message["session"] : null;

            // MBA-1012 6c: a page naming a closed session still on disk gets that session (its last samples are copied
            // after it closed); any other session that is not the open one starts the open one over, as before
            if (askedSession != null && !string.Equals(askedSession, journal.SessionId, StringComparison.Ordinal)
                && SendClosedSessionSamples(client, journal, askedSession, fromSeq, limit))
            {
                return;
            }

            var rows = journal.ReadSamples(fromSeq, limit, MaxSamplesAnswerChars, out var sessionId, out var more, out var lastSeq, out var damaged);
            bool restarted = false;
            if (askedSession != null && fromSeq > 0 && !string.Equals(askedSession, sessionId, StringComparison.Ordinal))
            {
                restarted = true;
                rows = journal.ReadSamples(0, limit, MaxSamplesAnswerChars, out sessionId, out more, out lastSeq, out damaged);
            }

            IList<long> skipped = new List<long>();
            long notReadySeq = 0;
            var scans = sessionId == null ? new List<Journal.SampleScan>()
                : feed.BuildSamples(sessionId, rows, StationZone, out skipped, out notReadySeq, DateTimeOffset.Now);
            if (scans != null && notReadySeq != 0)
            {
                // review of #131: a logger-clock scan whose clock offset is not measured yet is copied once it is; the
                // page ends before it (busy when it is the first), so its time is never copied twice
                if (scans.Count == 0 && skipped.Count == 0) scans = null;
                else
                {
                    lastSeq = Math.Max(scans.Count > 0 ? scans[scans.Count - 1].Seq : 0, skipped.Count > 0 ? skipped.Max() : 0);
                    more = true;
                }
            }
            if (scans == null)
            {
                Reply(client, new JObject { ["op"] = "Samples", ["journal"] = true, ["busy"] = true, ["session"] = sessionId });
                return;
            }

            var answer = SamplesAnswer(sessionId, scans, skipped, damaged, more, lastSeq, restarted);
            // MBA-1012 6c-2: the database the session belongs to; the page copies it only to that one
            answer["db"] = journal.DatabaseOf(sessionId);
            Reply(client, answer);
        }

        private static JObject SamplesAnswer(string sessionId, IList<Journal.SampleScan> scans, IList<long> skipped, int damaged,
            bool more, long lastSeq, bool restarted, bool closed = false)
        {
            var items = new JArray();
            foreach (var scan in scans)
            {
                items.Add(new JObject
                {
                    ["seq"] = scan.Seq,
                    ["logger"] = scan.LoggerKey,
                    ["serial"] = scan.Serial,
                    ["time"] = scan.Time.ToString("yyyy-MM-dd'T'HH:mm:ss.fff", CultureInfo.InvariantCulture),
                    ["utc"] = scan.TimeUtc.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture),
                    ["channels"] = new JArray(scan.Channels.Select(c => new JObject
                    {
                        ["ch"] = c.Channel,
                        ["sensor"] = c.Sensor,
                        ["raw"] = c.Raw,
                        ["value"] = c.Value,
                        ["units"] = c.Units,
                        ["flag"] = c.Flag,
                    })),
                });
            }
            var answer = new JObject
            {
                ["op"] = "Samples",
                ["journal"] = true,
                ["session"] = sessionId,
                ["scans"] = items,
                // review of #131: rows that could not be built are passed over, never silently
                // and damaged lines, whose seq may not even be readable (review of #131)
                ["skipped"] = skipped.Count + damaged,
                ["skippedSeqs"] = new JArray(skipped.Take(20)),
                ["more"] = more,
                ["lastSeq"] = lastSeq,
                ["restarted"] = restarted,
            };
            if (closed) answer["closed"] = true;
            return answer;
        }

        /*  MBA-1012 6c: the builder of the closed session a browser is copying, loaded once from that session's
            events. A closed session gets nothing more, so every row's time is final. The per-logger UTC history
            (PC-timed scans in the hour that repeats) follows the pages in order; a page asked out of order starts it
            again. */
        private sealed class ClosedSamplesBuilder
        {
            public string Session;
            public Journal.JournalReadingBuilder Builder;
            public Dictionary<string, DateTime> LastUtc = new Dictionary<string, DateTime>(StringComparer.Ordinal);
            public long NextSeq;
        }

        private readonly object _closedSamplesLock = new object();
        private ClosedSamplesBuilder _closedSamples;

        /// <summary>
        /// MBA-1012 6c: answers GetSamples for <paramref name="sessionId"/> when it is a closed session on disk, with
        /// <c>"closed":true</c>. False (nothing sent) when it is not one.
        /// </summary>
        private bool SendClosedSessionSamples(WebSocketDeviceHost client, Journal.SessionJournal journal, string sessionId, long fromSeq, int limit)
        {
            ClosedSamplesBuilder cache;
            lock (_closedSamplesLock)
            {
                cache = _closedSamples;
                if (cache == null || !string.Equals(cache.Session, sessionId, StringComparison.Ordinal))
                {
                    var lines = journal.ReadClosedSessionEvents(sessionId);
                    if (lines == null) return false;
                    var builder = new Journal.JournalReadingBuilder { SessionId = sessionId };
                    foreach (var text in lines)
                    {
                        if (Journal.SessionJournal.ParseLine(Journal.JournalLine.Verify(text)) is JObject evt)
                        {
                            builder.ApplyEvent((long)evt["seq"], (string)evt["type"], evt["data"] as JObject, evt["pc"]);
                        }
                    }
                    cache = new ClosedSamplesBuilder { Session = sessionId, Builder = builder };
                    _closedSamples = cache;
                }
            }

            var rows = journal.ReadClosedSessionSamples(sessionId, fromSeq, limit, MaxSamplesAnswerChars, out var more, out var lastSeq, out var damaged);
            var scans = new List<Journal.SampleScan>(rows.Count);
            var skipped = new List<long>();
            lock (_closedSamplesLock)
            {
                // this request's own history: the cached one only when the page follows the last served
                var lastUtc = fromSeq == cache.NextSeq
                    ? new Dictionary<string, DateTime>(cache.LastUtc, StringComparer.Ordinal)
                    : new Dictionary<string, DateTime>(StringComparer.Ordinal);
                if (fromSeq != cache.NextSeq && fromSeq > 0 && rows.Any(r => Journal.JournalReadingBuilder.IsAmbiguousPcTimed(r, StationZone)))
                {
                    // review of #133: a PC-timed scan in the hour that repeats needs the scans before it, as the open
                    // session's WarmSampleHistory does - the rows up to this page are built first (only then)
                    WarmClosedHistory(journal, sessionId, cache.Builder, fromSeq, lastUtc);
                }
                foreach (var row in rows)
                {
                    long seq = row != null && row.Count > 0 && row[0].Type == JTokenType.Integer ? (long)row[0] : -1;
                    try
                    {
                        if (cache.Builder.TryBuildSample(row, StationZone, lastUtc, out var scan)) scans.Add(scan);
                        else skipped.Add(seq);
                    }
                    catch (Exception ex)
                    {
                        skipped.Add(seq);
                        Libs.Trace.Tracer.Info("[Journal] closed session {0}: sample row {1} not built: {2}", sessionId, seq, ex.Message);
                    }
                }
                cache.LastUtc = lastUtc;
                cache.NextSeq = lastSeq;
            }
            var answer = SamplesAnswer(sessionId, scans, skipped, damaged, more, lastSeq, restarted: false, closed: true);
            answer["db"] = journal.DatabaseOf(sessionId);
            Reply(client, answer);
            return true;
        }

        /// <summary>Builds a closed session's rows up to <paramref name="beforeSeq"/> into <paramref name="lastUtc"/>, a page at a time.</summary>
        private void WarmClosedHistory(Journal.SessionJournal journal, string sessionId, Journal.JournalReadingBuilder builder,
            long beforeSeq, Dictionary<string, DateTime> lastUtc)
        {
            long from = 0;
            while (from < beforeSeq)
            {
                var rows = journal.ReadClosedSessionSamples(sessionId, from, MaxSamplesPerAnswer, MaxSamplesAnswerChars, out var more, out var last, out _);
                foreach (var row in rows)
                {
                    if (row == null || row.Count == 0 || row[0].Type != JTokenType.Integer || (long)row[0] > beforeSeq) return;
                    try { builder.TryBuildSample(row, StationZone, lastUtc, out _); } catch { /* counted when served */ }
                }
                if (!more || last <= from) return;
                from = last;
            }
        }

        /// <summary>
        /// MBA-1012 6c: <c>{"op":"ListSessions"}</c> - the open session and the closed ones still on disk, oldest
        /// first. Answered <c>{"op":"Sessions","journal":true,"open","sessions":[{session,closedAt,closeReason,lastSampleSeq,confirmedUpTo,db}]}</c>
        /// (db, 6c-2: PROD / STAGE, null for a session begun before 6c-2);
        /// a session whose confirmedUpTo is below its lastSampleSeq still has samples to copy (GetSamples naming it).
        /// </summary>
        private void SendSessions(WebSocketDeviceHost client)
        {
            var journal = MainEventsBus?.Journal;
            if (journal == null)
            {
                Reply(client, new JObject { ["op"] = "Sessions", ["journal"] = false });
                return;
            }
            Reply(client, new JObject
            {
                ["op"] = "Sessions",
                ["journal"] = true,
                ["open"] = journal.SessionId,
                // MBA-634: the open session's database, so its manual readings go only to that one (as 6c-2's samples)
                ["openDb"] = journal.SessionId == null ? null : journal.DatabaseOf(journal.SessionId),
                ["sessions"] = new JArray(journal.ListClosedSessions()),
            });
        }

        /// <summary>
        /// MBA-1012 6c: <c>{"op":"ConfirmSamples","session","upToSeq"}</c> - a closed session's samples are in the
        /// database up to that seq (the open session's are confirmed by the SamplesConfirmed event). Answered
        /// <c>{"op":"SamplesConfirmed","session","upToSeq","ok"}</c>; ok false when the session is not on this station.
        /// </summary>
        private void ConfirmSamples(WebSocketDeviceHost client, JObject message)
        {
            var journal = MainEventsBus?.Journal;
            var session = message["session"]?.Type == JTokenType.String ? (string)message["session"] : null;
            var upTo = message["upToSeq"]?.Type == JTokenType.Integer ? (long?)message["upToSeq"] : null;
            if (journal == null || session == null || !upTo.HasValue || upTo.Value < 0)
            {
                Reply(client, new JObject { ["op"] = "Error", ["error"] = journal == null ? "no journal on this station" : "ConfirmSamples needs session and upToSeq", ["for"] = "ConfirmSamples" });
                return;
            }
            bool ok = journal.ConfirmSamples(session, upTo.Value);
            Reply(client, new JObject { ["op"] = "SamplesConfirmed", ["session"] = session, ["upToSeq"] = upTo.Value, ["ok"] = ok });
        }

        /// <summary>
        /// A time a browser sends, as the station's local time: <c>2026-12-10T08:30:00</c> is taken as local,
        /// one with an offset or Z is converted. Null when it is not a time.
        /// </summary>
        internal static DateTime? ParseLocalTime(JToken token)
        {
            // The envelope is parsed with Newtonsoft's defaults, which already turn an ISO time into a Date:
            // no offset = Unspecified (taken as local), Z = Utc, an offset = converted to Local.
            if (token is JValue date && token.Type == JTokenType.Date)
            {
                if (date.Value is DateTimeOffset offset) return offset.LocalDateTime;
                var value = (DateTime)date.Value;
                return value.Kind == DateTimeKind.Utc ? value.ToLocalTime() : DateTime.SpecifyKind(value, DateTimeKind.Unspecified);
            }
            if (token == null || token.Type != JTokenType.String) return null;
            var text = ((string)token).Trim();
            if (text.Length == 0) return null;
            if (!DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.AssumeLocal, out var parsed)) return null;
            return parsed.LocalDateTime;
        }

        private static void Reply(WebSocketDeviceHost client, JObject message)
        {
            var com = client.InternalComLayer;
            if (com == null || !com.IsConnected) return;
            com.SendString(message.ToString(Newtonsoft.Json.Formatting.None));
        }

        /// <summary>
        /// MBA-1129: one entry per identified device, for <c>{"op":"GetDevices"}</c>:
        /// <c>{"sn","model","serial","family","link","tunnel","connected","loggerId"}</c>. <c>serial</c> is the unit serial
        /// in the SN (<see cref="DeviceUnitSn"/>; null when the instrument reports none, e.g. a 2625A whose serial was
        /// never written, or the 34401A), <c>link</c> the port or address it is on, <c>tunnel</c> the tunnel's name
        /// ("DB 31-83" for a network logger loaded from the database), <c>loggerId</c> the MABA id the station has
        /// learnt for it, if any. A device whose link dropped stays listed, not connected, until it is identified again.
        /// </summary>
        internal JArray DescribeDevices()
        {
            var hosts = new List<HardwareDeviceHost>();
            DeviceHost_Slim.MyReadLock(list => hosts.AddRange(list.Values));

            var devices = new JArray();
            var settings = HardwareBL_Settings.Read();
            var identifiedLinks = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var h in hosts.Where(h => h != null && !string.IsNullOrEmpty(h.SN)).OrderBy(h => h.SN, StringComparer.Ordinal))
            {
                var com = h.InternalComLayer;
                devices.Add(new JObject
                {
                    ["sn"] = h.SN,
                    ["model"] = DeviceUnitSn.ModelOf(h.SN),
                    ["serial"] = DeviceUnitSn.SerialOf(h.SN),
                    ["family"] = h.BL?.SettingsFamily,
                    ["link"] = DescribeLink(com),
                    ["tunnel"] = com?.ParentTunnel?.Name,
                    ["connected"] = h.IsConnected,
                    ["loggerId"] = h.LastKnownLoggerId,
                    // MBA-1129
                    ["identified"] = true,
                    ["boundLoggerId"] = LoggerUnitBindings.LoggerIdOfDevice(h.SN),
                    ["config"] = settings.HasUnitConfig(h.BL?.SettingsFamily, h.SN) ? "unit" : "family",
                    ["conflictLink"] = DescribeLink(h.OtherLiveLink),
                });
                var link = DescribeLink(com);
                if (link != null) identifiedLinks.Add(link);
                var other = DescribeLink(h.OtherLiveLink);
                if (other != null) identifiedLinks.Add(other);
            }

            /*  MBA-1129: links that are up but whose device is not identified yet - identification waits for the first
                Status:Start on a station with configured tunnels. A network logger loaded from the database is dialled
                at startup and its tunnel names it ("DB 31-83"), so it is listed by its MABA id. A serial port that port
                discovery heard is listed below, with its reply. */
            var pending = new List<IDeviceHost>();
            DeviceHost_Pending_Slim.MyReadLock(list => pending.AddRange(list.Where(p => p?.D != null && !p.Remove).Select(p => p.D)));
            foreach (var p in pending.OfType<HardwareDeviceHost>())
            {
                if (!p.IsConnected) continue;
                var com = p.InternalComLayer;
                var link = DescribeLink(com);
                if (link == null || identifiedLinks.Contains(link) || _discoveredIdentities.ContainsKey(link)) continue;
                var tunnel = com?.ParentTunnel;
                var fromDatabase = Settings.DatabaseTunnels.IsFromDatabase(tunnel);
                devices.Add(new JObject
                {
                    ["sn"] = null,
                    ["model"] = null,
                    ["serial"] = null,
                    ["family"] = null,
                    ["link"] = link,
                    ["tunnel"] = tunnel?.Name,
                    ["connected"] = true,
                    ["loggerId"] = fromDatabase ? Settings.DatabaseTunnels.MabaIdOf(tunnel) : null,
                    ["identified"] = false,
                    ["boundLoggerId"] = null,
                    ["config"] = null,
                    ["conflictLink"] = null,
                    ["idn"] = null,
                });
                identifiedLinks.Add(link);
            }

            /*  MBA-1129: units port discovery heard answer *IDN? that are not identified yet. On a station with configured
                tunnels identification waits for the first Status:Start, so at the first Confirm the dialog would see no
                unit at all; their discovery reply already says which model and serial they are. Only ports that still
                exist and that no identified device uses. */
            var present = ListPresentSerialPorts?.Invoke();
            foreach (var found in _discoveredIdentities.ToArray().OrderBy(kv => kv.Key, StringComparer.OrdinalIgnoreCase))
            {
                if (identifiedLinks.Contains(found.Key)) continue;
                if (present != null && !present.Contains(found.Key)) continue;
                _discoveredUnitReplies.TryGetValue(found.Key, out var unitReply);
                var sn = SnFromIdentification(found.Value, unitReply);
                devices.Add(new JObject
                {
                    ["sn"] = sn,
                    ["model"] = sn != null ? DeviceUnitSn.ModelOf(sn) : null,
                    ["serial"] = sn != null ? DeviceUnitSn.SerialOf(sn) : null,
                    ["family"] = sn != null ? settings.FamilyKeyBySN(sn) : null,
                    ["link"] = found.Key,
                    ["tunnel"] = null,
                    ["connected"] = true,
                    ["loggerId"] = null,
                    ["identified"] = false,
                    ["boundLoggerId"] = sn != null ? LoggerUnitBindings.LoggerIdOfDevice(sn) : null,
                    ["config"] = null,
                    ["conflictLink"] = null,
                    ["idn"] = found.Value,
                });
            }
            return devices;
        }

        /// <summary>MBA-1129: the *IDN? reply port discovery read on each serial port, by port name.</summary>
        private readonly System.Collections.Concurrent.ConcurrentDictionary<string, string> _discoveredIdentities =
            new System.Collections.Concurrent.ConcurrentDictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// MBA-1149: the reply port discovery read to the unit query (a 34401A's <c>CAL:STR?</c>) on each serial port, by
        /// port name; only for ports whose instrument has one (<see cref="ComLayer.TransportDiscovery.UnitQueryFor"/>).
        /// </summary>
        private readonly System.Collections.Concurrent.ConcurrentDictionary<string, string> _discoveredUnitReplies =
            new System.Collections.Concurrent.ConcurrentDictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// MBA-1129: keeps the reply port discovery read on <paramref name="port"/>, for GetDevices - with, for a 34401A,
        /// its reply to <c>CAL:STR?</c> (MBA-1149), so the dialog sees the unit's serial before it is identified.
        /// </summary>
        internal void RememberDiscoveredIdentity(string port, string identification, string unitReply = null)
        {
            if (string.IsNullOrWhiteSpace(port) || string.IsNullOrWhiteSpace(identification)) return;
            var key = port.Trim();
            var newSn = SnFromIdentification(identification, unitReply);

            // review of #190: the SN now also depends on the unit reply, which can differ from one pass to the next -
            // forget the SN noted for the port's previous reply, or a setup would wait for a serial no longer seen
            if (_discoveredIdentities.TryGetValue(key, out var previousIdentity))
            {
                _discoveredUnitReplies.TryGetValue(key, out var previousUnitReply);
                var previousSn = SnFromIdentification(previousIdentity, previousUnitReply);
                if (previousSn != null && !string.Equals(previousSn, newSn, StringComparison.Ordinal))
                    HardwareBL_Settings.ForgetUnitSeenBeforeIdentification(previousSn);
            }

            _discoveredIdentities[key] = identification.Trim();
            if (string.IsNullOrWhiteSpace(unitReply)) _discoveredUnitReplies.TryRemove(key, out _);
            else _discoveredUnitReplies[key] = unitReply.Trim();
            // review of #181: a setup for this unit's serial waits for it instead of going to another logger's unit
            HardwareBL_Settings.NoteUnitSeenBeforeIdentification(newSn);
        }

        /// <summary>
        /// Review of #181: forgets the reply port discovery read on <paramref name="port"/> - its link closed, or a later
        /// probe of the port got no reply - so GetDevices no longer lists a unit that stopped answering.
        /// </summary>
        internal void ForgetDiscoveredIdentity(string port)
        {
            if (string.IsNullOrWhiteSpace(port)) return;
            _discoveredUnitReplies.TryRemove(port.Trim(), out var unitReply);
            if (_discoveredIdentities.TryRemove(port.Trim(), out var reply))
                HardwareBL_Settings.ForgetUnitSeenBeforeIdentification(SnFromIdentification(reply, unitReply));
        }

        /// <summary>
        /// MBA-1129: the SN identification would give a discovery reply - "FLUKE,2625A_0021337", "DAQ-9600_GEY150853",
        /// "34401A_MY41052233" (from <paramref name="unitReply"/>, its <c>CAL:STR?</c> reply, MBA-1149) - for the families
        /// that carry a unit serial; otherwise the reply's first two fields (vendor and model), or null.
        /// </summary>
        internal static string SnFromIdentification(string reply, string unitReply = null)
        {
            if (string.IsNullOrWhiteSpace(reply)) return null;
            var text = reply.Trim();
            if (text.IndexOf("DAQ-9600", StringComparison.OrdinalIgnoreCase) >= 0)
                return HardwareDeviceHost.Daq9600Sn(text);
            if (HardwareDeviceHost.IsHp34401a(text))
                return DeviceUnitSn.Hp34401aSn(unitReply);
            var fluke = text.IndexOf("FLUKE", StringComparison.Ordinal);
            if (fluke >= 0)
                return DeviceUnitSn.FlukeSn(text.Substring(fluke));
            var parts = text.Split(',');
            return parts.Length >= 2 ? parts[0].Trim() + "," + parts[1].Trim() : null;
        }

        /// <summary>MBA-1129: the COM ports present now, for GetDevices; replaceable in tests.</summary>
        internal Func<HashSet<string>> ListPresentSerialPorts = PresentSerialPorts;

        /// <summary>The COM ports Windows lists now, or null when they cannot be read (then none is filtered out).</summary>
        private static HashSet<string> PresentSerialPorts()
        {
            try
            {
                return new HashSet<string>(System.IO.Ports.SerialPort.GetPortNames(), StringComparer.OrdinalIgnoreCase);
            }
            catch (Exception)
            {
                return null;
            }
        }

        /// <summary>The port ("COM4") or address ("10.3.3.43:3490") a device is on, else the link's title.</summary>
        private static string DescribeLink(ComLayer.IComLayer com)
        {
            if (com == null) return null;
            if (com is ComLayer.SerialCom serial) return serial.PortName;
            return com.Title;
        }

        /// <summary>
        /// The LoggerData lines for one journal reading, labelled for <paramref name="client"/> exactly
        /// as <see cref="BroadcastToWebSockets"/> labels a live one, with Seq and Session added.
        /// </summary>
        internal List<string> BuildFeedLines(WebSocketDeviceHost client, Journal.FeedReading reading)
        {
            var parts = new List<string>(reading.Channels.Count * 2);
            for (int i = 0; i < reading.Channels.Count && i < reading.Values.Count; i++)
            {
                parts.Add(reading.Channels[i].ToString(CultureInfo.InvariantCulture));
                parts.Add(reading.Values[i].ToString(CultureInfo.InvariantCulture));
            }

            var serial = reading.Serial ?? string.Empty;
            var defaults = new ChannelLabel(serial, serial, "LIVE",
                HardwareBL_Settings.Read().DefaultUnitsForDeviceSN(serial), "2");
            Device.HardwareDeviceHost device = null;
            DeviceHost_Slim.MyReadLock(list => list.TryGetValue(serial, out device));
            if (device != null)
            {
                ResolveAndRememberLoggerId(client, device);
            }

            // MBA-1129: the live labels exactly as the broadcast picks them (a unit bound by serial: its logger's)
            IReadOnlyDictionary<int, ChannelLabel> liveLabels;
            ChannelLabel fallback;
            if (device != null)
            {
                SelectLabels(client, device, out liveLabels, out fallback);
            }
            else
            {
                liveLabels = client.ChannelLabels;
                fallback = new ChannelLabel(client.AssociatedDeviceId, client.AssociatedLoggerId,
                    client.AssociatedBatchId, client.AssociatedUnits, client.AssociatedResolution);
            }

            var suffix = string.Format(CultureInfo.InvariantCulture, ", Seq:\"{0}\", Session:\"{1}\"", reading.Seq, reading.SessionId);
            if (reading.HeldAt != 0)
            {
                // The same stamp the plain broadcast carried when the scan was held.
                suffix += string.Format(CultureInfo.InvariantCulture, ", Held:\"{0}\"", reading.HeldAt);
            }
            // MBA-1012 5d: a reading replayed from before the subscription carries the sensors of its own time
            // (a sensor moved to another logger or channel since keeps its old readings); a live one, and one the
            // journal has no setup for, is labelled from this connection's associations as before. A channel the
            // setup of that time gave no sensor goes out under the logger itself, never under the sensor this
            // connection associated last, which may be another logger's (review of #123).
            if (reading.Labels != null) fallback = new ChannelLabel(null, reading.MabaId, null, null, null);
            var lines = BuildLoggerDataLines(parts, reading.Labels ?? liveLabels, fallback, defaults,
                FormatLoggerDataTime(reading.Time, DateTime.Now));
            for (int i = 0; i < lines.Count; i++)
            {
                lines[i] += suffix;
            }
            return lines;
        }

        /// <summary>Stands for the subscription while Subscribe is still returning it.</summary>
        private sealed class PendingSubscription : IDisposable
        {
            public IDisposable Inner;
            public void Dispose() => Inner?.Dispose();
        }

        private sealed class ClientFeedSink : Journal.IJournalFeedSink
        {
            private readonly ServerCore _core;
            private readonly WebSocketDeviceHost _client;
            /// <summary>The start time the browser asked for, echoed on its first Subscribed only.</summary>
            private DateTime? _fromTime;

            public ClientFeedSink(ServerCore core, WebSocketDeviceHost client, DateTime? fromTime = null)
            {
                _core = core;
                _client = client;
                _fromTime = fromTime;
            }

            public int PendingSends => (_client.InternalComLayer as WebSocketCom)?.PendingSends ?? 0;

            public void SessionStarted(string sessionId, long afterSeq, bool resumed)
            {
                var message = new JObject
                {
                    ["op"] = "Subscribed",
                    ["journal"] = true,
                    ["session"] = sessionId,
                    ["afterSeq"] = afterSeq,
                    ["resumed"] = resumed,
                };
                // MBA-1012 5d: tells the browser this VCT honoured fromTime (an older one ignores it), and so a
                // CaughtUp follows. Only its presence counts: the envelope arrives parsed, so it is the time as
                // read (station local, to the second), not the text the browser sent.
                if (_fromTime.HasValue) message["fromTime"] = _fromTime.Value.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture);
                _fromTime = null;
                Reply(_client, message);
            }

            public void CaughtUp(string sessionId, long seq)
            {
                Reply(_client, new JObject { ["op"] = "CaughtUp", ["session"] = sessionId, ["seq"] = seq });
            }

            public void BrowserEvent(string sessionId, long seq, JObject line)
            {
                var data = (JObject)line["data"].DeepClone();
                var id = (string)data["eventId"];
                data.Remove("eventId");
                Reply(_client, new JObject
                {
                    ["op"] = "Event",
                    ["session"] = sessionId,
                    ["seq"] = seq,
                    ["id"] = id,
                    ["type"] = line["type"],
                    ["pc"] = line["pc"],
                    ["data"] = data,
                });
            }

            public void Reading(Journal.FeedReading reading)
            {
                var com = _client.InternalComLayer;
                if (com == null || !com.IsConnected) return;
                foreach (var line in _core.BuildFeedLines(_client, reading))
                {
                    com.SendString(line);
                }
            }
        }
    }
}
