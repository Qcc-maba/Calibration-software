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
                if (string.Equals(op, "GetSetup", StringComparison.OrdinalIgnoreCase))
                {
                    SendSetup(client);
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

            Libs.Trace.Tracer.Info("[Journal feed] #{0} subscribes: session {1}, after seq {2} (open: {3})",
                client.SN, session ?? "none", fromSeq, feed.SessionId ?? "none");
            client.SetJournalSubscription(null);
            var pending = new PendingSubscription();
            string startSession = null;
            long startSeq = 0;
            var subscription = feed.Subscribe(session, fromSeq, new ClientFeedSink(this, client), (s, seq) =>
            {
                // Inside the feed's lock: from here on the plain broadcast skips what the feed sends.
                startSession = s;
                startSeq = seq;
                client.SetJournalSubscription(pending, s, seq);
            }, client.ConnectedAt);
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

            var result = journal.RecordBrowserEvent(id, type, data, out var seq, out var sessionId);
            switch (result)
            {
                case Journal.SessionJournal.BrowserEventResult.Saved:
                case Journal.SessionJournal.BrowserEventResult.AlreadySaved:
                    Libs.Trace.Tracer.Info("[Journal] #{0} browser event {1} '{2}' {3} at seq {4}", client.SN, type, id,
                        result == Journal.SessionJournal.BrowserEventResult.Saved ? "saved" : "already saved", seq);
                    Reply(client, new JObject { ["op"] = "EventSaved", ["id"] = id, ["seq"] = seq, ["session"] = sessionId });
                    if (result == Journal.SessionJournal.BrowserEventResult.Saved) ActOnBrowserEvent(type, data);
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
        }

        /// <summary>The fields VCT itself relies on, for the event types it reads; any other type is kept as sent.</summary>
        internal static string ValidateKnownBrowserEvent(string type, JObject data)
        {
            switch (type)
            {
                case "LoggerSetup":
                    if (data["loggerId"]?.Type != JTokenType.String || string.IsNullOrWhiteSpace((string)data["loggerId"])) return "LoggerSetup needs loggerId";
                    if (data["sensors"] != null && !(data["sensors"] is JArray)) return "LoggerSetup sensors must be a list";
                    if (data["sensors"] is JArray sensors && sensors.Any(s => !(s is JObject) || s["sensorId"]?.Type != JTokenType.String))
                        return "every LoggerSetup sensor needs sensorId";
                    return null;
                case "LoggerRemoved":
                    return data["loggerId"]?.Type == JTokenType.String && !string.IsNullOrWhiteSpace((string)data["loggerId"]) ? null : "LoggerRemoved needs loggerId";
                case "SensorRemoved":
                    return data["sensorId"]?.Type == JTokenType.String && !string.IsNullOrWhiteSpace((string)data["sensorId"]) ? null : "SensorRemoved needs sensorId";
                default:
                    return null;
            }
        }

        /// <summary>
        /// MBA-1012 PR 5 (Jira 38697): a logger removed from the session that is still connected is read
        /// back - what it holds up to now is kept - and stopped, so nothing is recorded after the removal.
        /// </summary>
        private void ActOnBrowserEvent(string type, JObject data)
        {
            if (!string.Equals(type, "LoggerRemoved", StringComparison.Ordinal)) return;
            var loggerId = ((string)data["loggerId"]).Trim();
            var devices = new List<Device.HardwareDeviceHost>();
            DeviceHost_Slim.MyReadLock(list =>
            {
                devices.AddRange(list.Values.Where(d => d != null
                    && string.Equals(d.LastKnownLoggerId, loggerId, StringComparison.OrdinalIgnoreCase)));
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
        /// <c>{"op":"Setup","journal":true,"session","loggers":[...]}</c>; the page sends a reconnect's
        /// setup from this, never from a copy in its own memory, so a removed logger cannot come back.
        /// </summary>
        private void SendSetup(WebSocketDeviceHost client)
        {
            var journal = MainEventsBus?.Journal;
            if (journal == null)
            {
                Reply(client, new JObject { ["op"] = "Setup", ["journal"] = false });
                return;
            }
            var loggers = journal.GetSetup(out var sessionId);
            Reply(client, new JObject
            {
                ["op"] = "Setup",
                ["journal"] = true,
                ["session"] = sessionId,
                ["loggers"] = new JArray(loggers),
            });
        }

        /// <summary>
        /// MBA-1012 PR 5: after a restart, the open session's logger setup goes back into the BL settings,
        /// as the operator's Confirm put it there - so the loggers are set up and scan the operator's
        /// channels and sensors again on their own (PR 4), not the settings file's, before any browser
        /// connects. At startup no logger is identified yet, so this is held and applied when each one is,
        /// as an early Confirm is (MBA-967). A browser's next Confirm replaces it, as always.
        /// </summary>
        internal void RestoreSetupFromJournal(Journal.SessionJournal journal)
        {
            var loggers = journal.GetSetup(out var sessionId);
            if (loggers.Count == 0) return;
            var settings = HardwareBL_Settings.Read();
            foreach (var setup in loggers)
            {
                try
                {
                    var loggerId = ((string)setup["loggerId"]).Trim();
                    var applied = settings.ApplyWebSocketConfig(loggerId, (string)setup["rate"], (string)setup["interval"], (string)setup["channels"]);
                    var sensors = setup["sensors"] as JArray ?? new JArray();
                    foreach (var sensor in sensors)
                    {
                        settings.SetWebSocketChannelMasters(loggerId, (string)sensor["channels"], (string)sensor["sensorId"], replace: false);
                    }
                    Libs.Trace.Tracer.Info("[STARTUP] Session {0}: logger {1} set up again from the journal - channels {2}, {3} sensor(s){4}",
                        sessionId, loggerId, (string)setup["channels"] ?? "-", sensors.Count, applied != null ? " (" + applied + ")" : " (held until it is identified)");
                }
                catch (Exception ex)
                {
                    Libs.Trace.Tracer.Info("[STARTUP] Session {0}: a logger setup from the journal was not applied: {1}", sessionId, ex.Message);
                }
            }
        }

        private static void Reply(WebSocketDeviceHost client, JObject message)
        {
            var com = client.InternalComLayer;
            if (com == null || !com.IsConnected) return;
            com.SendString(message.ToString(Newtonsoft.Json.Formatting.None));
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
            var fallback = new ChannelLabel(client.AssociatedDeviceId, client.AssociatedLoggerId,
                client.AssociatedBatchId, client.AssociatedUnits, client.AssociatedResolution);

            Device.HardwareDeviceHost device = null;
            DeviceHost_Slim.MyReadLock(list => list.TryGetValue(serial, out device));
            if (device != null)
            {
                ResolveAndRememberLoggerId(client, device);
            }

            var suffix = string.Format(CultureInfo.InvariantCulture, ", Seq:\"{0}\", Session:\"{1}\"", reading.Seq, reading.SessionId);
            if (reading.HeldAt != 0)
            {
                // The same stamp the plain broadcast carried when the scan was held.
                suffix += string.Format(CultureInfo.InvariantCulture, ", Held:\"{0}\"", reading.HeldAt);
            }
            var lines = BuildLoggerDataLines(parts, client.ChannelLabels, fallback, defaults,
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

            public ClientFeedSink(ServerCore core, WebSocketDeviceHost client)
            {
                _core = core;
                _client = client;
            }

            public int PendingSends => (_client.InternalComLayer as WebSocketCom)?.PendingSends ?? 0;

            public void SessionStarted(string sessionId, long afterSeq, bool resumed)
            {
                Reply(_client, new JObject
                {
                    ["op"] = "Subscribed",
                    ["journal"] = true,
                    ["session"] = sessionId,
                    ["afterSeq"] = afterSeq,
                    ["resumed"] = resumed,
                });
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
