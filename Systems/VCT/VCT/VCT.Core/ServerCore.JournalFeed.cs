using System;
using System.Collections.Generic;
using System.Globalization;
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
