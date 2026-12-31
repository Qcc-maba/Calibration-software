using Maba.VCT.ComLayer;
using Maba.VCT.ComLayer.Com_Layer;
using Maba.VCT.Common;
using Maba.VCT.Common.Protocol_Parser;
using Maba.VCT.Common.Protocol_Parser.WebSocketMessage;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Events;
using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Maba.VCT.Core.Device
{
    public class WebSocketDeviceHost : IDeviceHost
    {

        #region Events

        private Events.EventsBus MainEventsBus = null;
        private WebSocketProtocolParaser ProtocolParser = null;

        public event Common.PacketDelegate PacketSent;     //PacketEventArgs

        #endregion

        #region ICom Layer Members
        public IDeviceBL BL { get; set; }

        public DateTime IdentificationDate { get; set; }

        public string SN { get; private set; }

        public bool IsConnected
        {
            get
            {
                var com = InternalComLayer;
                return com != null && com.IsConnected;
            }
            private set { }
        }

        public IComLayer InternalComLayer { get; private set; }

        // Sensors association data received from the WebSocket client
        public string AssociatedDeviceId { get; set; }
        public string AssociatedLoggerId { get; set; }
        public string AssociatedBatchId { get; set; }
        public string AssociatedUnits { get; set; }
        public string AssociatedResolution { get; set; }

        /*  MBA-967: several sensors on one logger. One Confirm sends a SensorsAssociation per sensor,
            each naming only that sensor's channels. The Associated* fields above hold ONE association
            and every LoggerData line was stamped with it, so with sensor A on 1-3 and B on 4-6 every
            reading - A's included - was labelled as B's. Each channel now keeps the association that
            named it; Associated* stays as the last association, for channels no association named.

            Written on the WebSocket receive thread, read on the broadcast path: the map is never
            mutated once published. A writer copies it under _channelLabelsLock and swaps the
            reference, so a reader holds a consistent snapshot without taking any lock.  */
        private readonly object _channelLabelsLock = new object();
        private volatile IReadOnlyDictionary<int, ChannelLabel> _channelLabels = new Dictionary<int, ChannelLabel>();

        /*  MBA-967 (review of #21): the loggers this connection has sent a LoggerConfiguration for.
            "A SensorsAssociation adds its channels" is only right when a full channel list came first -
            the logger dialog's Confirm and the calibration graph's saved-setup re-send both do that. A
            client that sends a SensorsAssociation alone (the graph's fallback when the dialog was never
            confirmed, the /websocket-test page) relied on it REPLACING the list: with only adding, the
            default 1-20 could never be narrowed to 1,3,5, and moving from a device on 1-3 to one on 4-6
            left 1-3 scanned and still labelled with the old device. Per connection, like the labels. */
        private readonly object _configuredLoggersLock = new object();
        private readonly HashSet<string> _configuredLoggers = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// MBA-967: whether this connection has sent a LoggerConfiguration for <paramref name="loggerId"/>,
        /// which decides whether its SensorsAssociations add channels or replace the list.
        /// </summary>
        public bool HasConfiguredLogger(string loggerId)
        {
            var id = (loggerId ?? "").Trim();
            if (id.Length == 0) return false;
            lock (_configuredLoggersLock) { return _configuredLoggers.Contains(id); }
        }

        private void MarkLoggerConfigured(string loggerId)
        {
            var id = (loggerId ?? "").Trim();
            if (id.Length == 0) return;
            lock (_configuredLoggersLock) { _configuredLoggers.Add(id); }
        }

        /// <summary>
        /// MBA-967: the association each channel was named in, by channel number. A snapshot - never
        /// modified after it is returned. Channels absent from it use the Associated* fields.
        /// </summary>
        public IReadOnlyDictionary<int, ChannelLabel> ChannelLabels => _channelLabels;

        /*  MBA-1129: the same labels kept per logger. Two units of one model on one station both scan channels
            1-3, say, and ChannelLabels has one label per channel number: the second logger's associations took
            the first's channels over. A unit bound to its logger by serial is labelled from its own logger's
            map instead. Swapped whole under _channelLabelsLock, like _channelLabels. */
        private volatile IReadOnlyDictionary<string, IReadOnlyDictionary<int, ChannelLabel>> _labelsByLogger =
            new Dictionary<string, IReadOnlyDictionary<int, ChannelLabel>>(StringComparer.OrdinalIgnoreCase);
        private volatile IReadOnlyDictionary<string, ChannelLabel> _lastAssociationByLogger =
            new Dictionary<string, ChannelLabel>(StringComparer.OrdinalIgnoreCase);

        private static readonly IReadOnlyDictionary<int, ChannelLabel> NoLabels = new Dictionary<int, ChannelLabel>();

        /// <summary>MBA-1129: the channel labels of logger <paramref name="loggerId"/> on this connection; empty when it named none.</summary>
        public IReadOnlyDictionary<int, ChannelLabel> ChannelLabelsFor(string loggerId)
        {
            var id = (loggerId ?? "").Trim();
            return id.Length > 0 && _labelsByLogger.TryGetValue(id, out var labels) ? labels : NoLabels;
        }

        /// <summary>
        /// MBA-1129: the label of a channel of logger <paramref name="loggerId"/> that no association named - its last
        /// association on this connection, else the logger's id alone (the rest from the device's defaults).
        /// </summary>
        public ChannelLabel FallbackFor(string loggerId)
        {
            var id = (loggerId ?? "").Trim();
            return id.Length > 0 && _lastAssociationByLogger.TryGetValue(id, out var last)
                ? last
                : new ChannelLabel(null, id.Length > 0 ? id : null, null, null, null);
        }

        /// <summary>
        /// MBA-967: every logger MABA id this connection has named - in a LoggerConfiguration, in a
        /// channel's label, or in the last SensorsAssociation. Lets an alert about a whole logger name
        /// it the way the app knows it (21-337) instead of by its serial. Empty for a client that never
        /// configured anything, which keeps today's serial-number alerts.
        /// </summary>
        public IReadOnlyList<string> KnownLoggerIds
        {
            get
            {
                var ids = new List<string>();
                var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                void Add(string id)
                {
                    var t = (id ?? "").Trim();
                    if (t.Length > 0 && seen.Add(t)) ids.Add(t);
                }

                lock (_configuredLoggersLock)
                {
                    foreach (var id in _configuredLoggers) Add(id);
                }
                foreach (var label in _channelLabels.Values) Add(label?.LoggerId);
                Add(AssociatedLoggerId);
                return ids;
            }
        }

        /*  MBA-967 (review of #30): the ids each channel's ChannelDisconnected went to this client under,
            by device serial and channel, until that channel's DataRestored. The app closes a disconnect
            range only with a restore on the same deviceId:channel, and by the time a channel is back
            its label may be gone - a Confirm that drops the channel clears it, and the restore would go
            out under the last association, another sensor. Per connection, like the labels: a client
            that never got the disconnect has nothing to close.  */
        private readonly System.Collections.Concurrent.ConcurrentDictionary<string, ChannelLabel> _channelsReportedDown =
            new System.Collections.Concurrent.ConcurrentDictionary<string, ChannelLabel>(StringComparer.OrdinalIgnoreCase);

        private static string ReportedDownKey(string deviceSn, string channel)
        {
            return (deviceSn ?? "") + "|" + (channel ?? "").Trim();
        }

        /// <summary>MBA-967: <paramref name="channel"/> of <paramref name="deviceSn"/> was reported down to this client as <paramref name="ids"/>.</summary>
        internal void NoteChannelReportedDown(string deviceSn, string channel, ChannelLabel ids)
        {
            _channelsReportedDown[ReportedDownKey(deviceSn, channel)] = ids;
        }

        /// <summary>
        /// MBA-967: the ids <paramref name="channel"/> of <paramref name="deviceSn"/> was reported down
        /// under, forgotten as they are returned; null when it was not reported down to this client.
        /// </summary>
        internal ChannelLabel TakeChannelReportedDown(string deviceSn, string channel)
        {
            return _channelsReportedDown.TryRemove(ReportedDownKey(deviceSn, channel), out var ids) ? ids : null;
        }

        #endregion

        #region Ctor

        public WebSocketDeviceHost(EventsBus mainEventsBus, IComLayer layer, string sn)
        {
            this.MainEventsBus = mainEventsBus;
            this.SN = sn;
            ReplaceComLayer(layer);
            ProtocolParser = new WebSocketProtocolParaser()
            {
                OnPacket = handlePacket
            };
        }

        #endregion

        private void handlePacket(object o, Common.PacketEventArgs e)
        {
            /*  MBA-1113 (review of CS #150): a configuration message may itself be the one that announces a new
                calibrator (the app puts Email on every CMD). The address is recorded before the configuration is
                applied, so the sign-in reload it starts takes its web-config stamp first and keeps this message's
                setup; recorded after, the reload would overwrite it. ServerCore records it again from the event
                below, which changes nothing for the same address. */
            if (e.P is BaseMessage announced && !string.IsNullOrWhiteSpace(announced.Email)
                && Common.CalibratorSession.SetEmail(announced.Email))
            {
                Libs.Trace.Tracer.Info("[WS] Signed-in calibrator announced by the web app: {0}", Common.CalibratorSession.Email);
            }

            if (e.P is SensorsAssociationMessage association)
            {
                AssociatedDeviceId = association.DeviceId;
                AssociatedLoggerId = association.LoggerId;
                AssociatedBatchId = association.BatchId;
                // Left empty when the app sends no Units: this host serves one WebSocket client and
                // has no hardware device in scope, so it cannot know whether the default should be
                // Celsius or Volt. ServerCore resolves it per broadcasting device instead.
                AssociatedUnits = association.Units;
                AssociatedResolution = !string.IsNullOrEmpty(association.Resolution) ? association.Resolution : "2";
                RememberLastAssociation(new ChannelLabel(AssociatedDeviceId, AssociatedLoggerId, AssociatedBatchId,
                    AssociatedUnits, AssociatedResolution));
                Libs.Trace.Tracer.Info("[WS] SensorsAssociation: DeviceID={0}, LoggerID={1}, BatchID={2}, Units={3}, Resolution={4}",
                    AssociatedDeviceId, AssociatedLoggerId, AssociatedBatchId, AssociatedUnits, AssociatedResolution);

                // MBA-1007: this sensor compensates its channels. Recorded before the channel list is
                // applied, so a re-init that the list triggers already sees it. Replaced or added exactly
                // as the channels and their labels are below.
                var masters = HardwareBL_Settings.Read().SetWebSocketChannelMasters(association.LoggerId, association.LoggerSerial,
                    association.BatchChannels, association.DeviceId,
                    replace: !string.IsNullOrEmpty(association.BatchChannels) && !HasConfiguredLogger(association.LoggerId));
                if (masters != null)
                    Libs.Trace.Tracer.Info("[WS->HW] Compensation from SensorsAssociation: {0}", masters);
                else if (HardwareBL_Settings.IsWebSocketConfigHeld(association.LoggerId))
                    Libs.Trace.Tracer.Info("[WS->HW] Compensation sensor {0} for logger '{1}' held until the logger is identified (MBA-1007).",
                        association.DeviceId, association.LoggerId);

                // MBA-485: the sensor association also carries the channel list — apply it live.
                if (!string.IsNullOrEmpty(association.BatchChannels))
                {
                    var settings = HardwareBL_Settings.Read();
                    string summary;
                    HardwareBL_Settings.WebConfigTarget routed;
                    if (HasConfiguredLogger(association.LoggerId))
                    {
                        // MBA-967: a full channel list came first, so this sensor's channels are added to
                        // it, not replacing it - with one SensorsAssociation per sensor, replacing left
                        // only the last sensor's channels scanned.
                        summary = settings.AddWebSocketSensorChannels(association.LoggerId, association.LoggerSerial,
                            association.BatchChannels, out routed);
                    }
                    else
                    {
                        // No full list on this connection: the association IS the channel list, as before
                        // #21. It replaces the list and the logger's labels, so the scan narrows and a
                        // device no longer calibrated stops being recorded (see _configuredLoggers).
                        ClearChannelLabels(association.LoggerId, association.BatchChannels);
                        summary = settings.ApplyWebSocketConfig(association.LoggerId, association.LoggerSerial, null, null,
                            association.BatchChannels, out routed);
                    }

                    // MBA-967: these channels are this sensor's - label their readings with it.
                    LabelChannels(association.BatchChannels, new ChannelLabel(
                        AssociatedDeviceId, AssociatedLoggerId, AssociatedBatchId, AssociatedUnits, AssociatedResolution));

                    if (summary != null)
                    {
                        Libs.Trace.Tracer.Info("[WS->HW] Applied channels from SensorsAssociation: {0}", summary);
                        // MBA-974: the line above only updated in-memory settings - push it to the
                        // live instrument too, or it keeps scanning whatever it was told at connect.
                        // MBA-1129: only the unit the setup went to, when it went to one unit's own copy.
                        MainEventsBus.Fire_LiveHardwareReconfigured(this,
                            new Events.LiveHardwareReconfiguredEventArgs(routed?.Family,
                                "SensorsAssociation channel change from web app", routed?.UnitSn));
                    }
                }
            }

            // MBA-485: the web app pushes the operator's logger configuration (rate / interval / channels)
            // over WebSocket. Apply it to the in-memory BL settings so the device is driven by what the
            // logged-in user configured — no DB and no restart. Takes effect on the next scan setup.
            if (e.P is LoggerConfigurationMessage loggerConfig && loggerConfig.Loggers != null)
            {
                var settings = HardwareBL_Settings.Read();
                foreach (var cfg in loggerConfig.Loggers)
                {
                    // MBA-967: a Confirm starts fresh. Its LoggerConfiguration arrives before its
                    // SensorsAssociations, so a sensor removed in the dialog must not keep labelling
                    // its old channels.
                    ClearChannelLabels(cfg.LoggerId, cfg.BatchChannels);
                    MarkLoggerConfigured(cfg.LoggerId);

                    // MBA-1007 (review of #41): and the sensor each channel was compensated with, for the
                    // same reason - keeping the last one, which the cleared channels are labelled with.
                    var clearedMasters = settings.ClearWebSocketChannelMasters(cfg.LoggerId, cfg.LoggerSerial);
                    if (clearedMasters != null)
                        Libs.Trace.Tracer.Info("[WS->HW] {0}", clearedMasters);

                    var summary = settings.ApplyWebSocketConfig(cfg.LoggerId, cfg.LoggerSerial, cfg.Rate, cfg.Interval,
                        cfg.BatchChannels, out var routed);
                    if (summary != null)
                    {
                        Libs.Trace.Tracer.Info("[WS->HW] Applied logger configuration from web app: {0}", summary);
                        // MBA-974: same as SensorsAssociation above - push the change to the live instrument.
                        MainEventsBus.Fire_LiveHardwareReconfigured(this,
                            new Events.LiveHardwareReconfiguredEventArgs(routed?.Family,
                                "LoggerConfiguration change from web app", routed?.UnitSn));
                    }
                    else if (HardwareBL_Settings.IsWebSocketConfigHeld(cfg.LoggerId))
                        Libs.Trace.Tracer.Info("[WS->HW] LoggerConfiguration for '{0}': no logger identified yet; held, and applied when it is (MBA-967).", cfg.LoggerId);
                    else
                        Libs.Trace.Tracer.Info("[WS->HW] LoggerConfiguration for '{0}': nothing to apply; kept current settings.", cfg.LoggerId);
                }
            }

            var p = new Events.DeviceEventArgs(this, e.P);
            MainEventsBus.Fire_OnIncomingEvent(this, p);
        }

        /// <summary>MBA-967: labels every channel in <paramref name="batchChannels"/> with <paramref name="label"/>.</summary>
        private void LabelChannels(string batchChannels, ChannelLabel label)
        {
            var channels = HardwareBL_Settings.ParseChannels(batchChannels);
            if (channels.Count == 0) return;

            lock (_channelLabelsLock)
            {
                var next = new Dictionary<int, ChannelLabel>(_channelLabels.Count + channels.Count);
                foreach (var kv in _channelLabels) next[kv.Key] = kv.Value;
                foreach (var ch in channels) next[ch] = label;
                _channelLabels = next;

                var id = (label?.LoggerId ?? "").Trim();
                if (id.Length == 0) return;
                var mine = new Dictionary<int, ChannelLabel>();
                if (_labelsByLogger.TryGetValue(id, out var current))
                    foreach (var kv in current) mine[kv.Key] = kv.Value;
                foreach (var ch in channels) mine[ch] = label;
                var byLogger = _labelsByLogger.ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.OrdinalIgnoreCase);
                byLogger[id] = mine;
                _labelsByLogger = byLogger;
            }
        }

        /// <summary>MBA-1129: the last association naming each logger, for its channels no association named.</summary>
        private void RememberLastAssociation(ChannelLabel label)
        {
            var id = (label?.LoggerId ?? "").Trim();
            if (id.Length == 0) return;
            lock (_channelLabelsLock)
            {
                var next = _lastAssociationByLogger.ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.OrdinalIgnoreCase);
                next[id] = label;
                _lastAssociationByLogger = next;
            }
        }

        /// <summary>
        /// MBA-967: drops the labels of logger <paramref name="loggerId"/> - every channel an
        /// association for that logger named, and every channel the configuration lists.
        /// </summary>
        private void ClearChannelLabels(string loggerId, string batchChannels)
        {
            var id = (loggerId ?? "").Trim();
            var channels = new HashSet<int>(HardwareBL_Settings.ParseChannels(batchChannels));

            lock (_channelLabelsLock)
            {
                var next = new Dictionary<int, ChannelLabel>();
                foreach (var kv in _channelLabels)
                {
                    var sameLogger = id.Length > 0 &&
                        string.Equals((kv.Value.LoggerId ?? "").Trim(), id, StringComparison.OrdinalIgnoreCase);
                    if (!sameLogger && !channels.Contains(kv.Key)) next[kv.Key] = kv.Value;
                }
                if (next.Count != _channelLabels.Count) _channelLabels = next;

                // MBA-1129: the logger's own labels start over too; other loggers keep theirs
                if (id.Length > 0 && _labelsByLogger.ContainsKey(id))
                {
                    var byLogger = _labelsByLogger.ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.OrdinalIgnoreCase);
                    byLogger.Remove(id);
                    _labelsByLogger = byLogger;
                }
            }
        }


        private void OnDisconnection()
        {
            Libs.Trace.Tracer.Info(true, $"#{SN} Disconnected");

            var bl = this.BL;
            if (bl != null)
            {
                bl.OnConnection(false);
            }
        }

        private void OnConnection()
        {
            Libs.Trace.Tracer.Info(true, $"#{SN} Connected");

            var bl = this.BL;
            if (bl != null)
            {
                bl.OnConnection(true);
            }
        }

        public void Disconnect()
        {
            if (!IsConnected)
                return;

            Libs.Trace.Tracer.Info(true, $"#{SN} Self Disconnection");

            var com = this.InternalComLayer;
            com.Close();
            _executer_Destroy();
            MainEventsBus.Fire_DeviceConnection(this, new Events.DeviceConnectionEventArgs(this));

            if (BL != null)
            {
                BL.OnConnection(false);
            }
        }

        public void Dispose()
        {
            Disconnect();
        }

        public void ReplaceComLayer(IComLayer comLayer)
        {
            _executer_Destroy(InternalComLayer);

            //get new (if any. for Pending DeviceHost we kill them by ReplaceComLayer(null))
            if (comLayer != null)
            {
                InternalComLayer = comLayer;
                InternalComLayer.DataReceived += _executer_DataReceived;
                InternalComLayer.LayerClosed += _executer_Destroy;
            }
        }

        private void _executer_Destroy(ComLayer.IComLayer comLayer = null)
        {
            if (comLayer != null)
            {
                comLayer.LayerClosed -= _executer_Destroy;
                comLayer.DataReceived -= _executer_DataReceived;
            }

            if (InternalComLayer != null)
            {
                InternalComLayer.LayerClosed -= _executer_Destroy;
                InternalComLayer.DataReceived -= _executer_DataReceived;
                InternalComLayer = null;
            }
        }

        private void _executer_Destroy(object sender, ComLayer.DestroyedEventArgs e)
        {
            var _com = (ComLayer.IComLayer)sender;
            if (_com != null)
            {
                OnDisconnection();
                _executer_Destroy(_com);
            }
        }

        private void _executer_DataReceived(object sender, ComLayer.DataReceivedEventArgs e)
        {
            if (!string.IsNullOrEmpty(e.DataString))
            {
                if (TryHandleEnvelope(e.DataString)) return;
                ProtocolParser.OnData(e.DataString);
            }
        }

        #region MBA-1012 JSON envelope and journal subscription

        /// <summary>Handles a JSON-envelope message (<c>{"op": ...}</c>) from this client. Set by ServerCore.</summary>
        internal Action<WebSocketDeviceHost, Newtonsoft.Json.Linq.JObject> EnvelopeHandler { get; set; }

        /// <summary>
        /// MBA-1012: when this connection opened (SessionJournal.HoldStamp). From then on it gets the plain
        /// broadcast, held scans included, so the feed does not send it a held scan broadcast after this.
        /// </summary>
        internal long ConnectedAt { get; } = Journal.SessionJournal.HoldStamp();

        private readonly object _subscriptionLock = new object();
        private IDisposable _journalSubscription;
        private string _feedSession;
        private long _feedStartSeq;

        /// <summary>
        /// This client is fed from the session journal (it sent Subscribe and VCT has a journal): its
        /// readings come from there, and the plain broadcast skips readings that are in the journal.
        /// </summary>
        public bool JournalSubscribed
        {
            get { lock (_subscriptionLock) { return _journalSubscription != null; } }
        }

        /// <summary>
        /// Replaces this client's journal subscription (null ends it). <paramref name="session"/> and
        /// <paramref name="startSeq"/> are where its feed starts: it sends everything after that seq.
        /// </summary>
        internal void SetJournalSubscription(IDisposable subscription, string session = null, long startSeq = 0, bool disposePrevious = true)
        {
            IDisposable previous;
            lock (_subscriptionLock)
            {
                previous = _journalSubscription;
                _journalSubscription = subscription;
                _feedSession = session;
                _feedStartSeq = startSeq;
            }
            try
            {
                if (disposePrevious) previous?.Dispose();
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal feed] #{0} ending a subscription: {1}", SN, ex.Message);
            }
        }

        /// <summary>
        /// Whether this client's journal feed sends the reading in <paramref name="packet"/>, so the plain
        /// broadcast must not: it is subscribed, the reading is in the journal (or held for it), and it
        /// comes after the point the feed started from. A reading at or before that point the feed will
        /// never send - it was written before the subscription - so it goes out the old way, once.
        /// </summary>
        internal bool FeedSends(Common.HardwarePacket packet)
        {
            if (packet == null || !packet.InJournal) return false;
            lock (_subscriptionLock)
            {
                if (_journalSubscription == null) return false;
                if (packet.JournalSeq == 0) return true; // held: written later, after any start point
                if (!string.Equals(packet.JournalSession, _feedSession, StringComparison.Ordinal)) return true; // a session the feed restarts at 0
                return packet.JournalSeq > _feedStartSeq;
            }
        }

        /// <summary>
        /// New commands use a JSON envelope: an object with a string <c>op</c> and no <c>CMD</c>. The
        /// web app already sends some CMD messages JSON-shaped (<c>{"CMD":"Status",...}</c>), so a
        /// leading brace alone is not enough - those, and anything that is not JSON, go to the old
        /// parser unchanged. True when the message was an envelope (handled or not).
        /// </summary>
        internal bool TryHandleEnvelope(string text)
        {
            var trimmed = text.TrimStart();
            if (!trimmed.StartsWith("{", StringComparison.Ordinal)) return false;

            Newtonsoft.Json.Linq.JObject message;
            try
            {
                message = Newtonsoft.Json.Linq.JObject.Parse(trimmed);
            }
            catch (Newtonsoft.Json.JsonException)
            {
                return false;
            }
            if (message.Property("CMD", StringComparison.OrdinalIgnoreCase) != null) return false;
            if (message["op"] == null || message["op"].Type != Newtonsoft.Json.Linq.JTokenType.String) return false;

            var handler = EnvelopeHandler;
            if (handler == null)
            {
                Libs.Trace.Tracer.Info("[WS RX] #{0} envelope '{1}' with no handler - ignored", SN, (string)message["op"]);
                return true;
            }
            handler(this, message);
            return true;
        }

        #endregion


        public void SendPacket(Common.IPacket p)
        {
            var _com = InternalComLayer;

            if (IsConnected && _com != null)
            {
                //change TransactionId when it's out original Common.Packet

                Libs.Trace.Tracer.Info("PACKET <TX> " + p.ToString());

                //_com.SendBytes(p.ToBytes());
                _com.SendString(p.ToString());
                if (PacketSent != null)
                {
                    PacketSent(this, new Common.PacketEventArgs(p));
                }

            }
        }

        public void Timer()
        {
            if (BL != null)
            {
                BL.OnTimer();
            }
            // WebSocket RX is driven by WebSocketCom.RunReceiveLoopAsync (ServerCore); do not poll Receive here.
        }
    }

    /// <summary>
    /// MBA-967: what one SensorsAssociation said about its channels - the fields a LoggerData line
    /// carries for them. Immutable, and equal by value, so readings whose labels are equal travel
    /// in one line (<see cref="ServerCore.BuildLoggerDataLines"/>).
    /// </summary>
    public sealed class ChannelLabel : IEquatable<ChannelLabel>
    {
        public ChannelLabel(string deviceId, string loggerId, string batchId, string units, string resolution)
        {
            DeviceId = deviceId;
            LoggerId = loggerId;
            BatchId = batchId;
            Units = units;
            Resolution = resolution;
        }

        public string DeviceId { get; }
        public string LoggerId { get; }
        public string BatchId { get; }
        public string Units { get; }
        public string Resolution { get; }

        public bool Equals(ChannelLabel other)
        {
            return other != null
                && string.Equals(DeviceId, other.DeviceId, StringComparison.Ordinal)
                && string.Equals(LoggerId, other.LoggerId, StringComparison.Ordinal)
                && string.Equals(BatchId, other.BatchId, StringComparison.Ordinal)
                && string.Equals(Units, other.Units, StringComparison.Ordinal)
                && string.Equals(Resolution, other.Resolution, StringComparison.Ordinal);
        }

        public override bool Equals(object obj) => Equals(obj as ChannelLabel);

        public override int GetHashCode()
        {
            unchecked
            {
                var h = 17;
                h = h * 31 + (DeviceId?.GetHashCode() ?? 0);
                h = h * 31 + (LoggerId?.GetHashCode() ?? 0);
                h = h * 31 + (BatchId?.GetHashCode() ?? 0);
                h = h * 31 + (Units?.GetHashCode() ?? 0);
                h = h * 31 + (Resolution?.GetHashCode() ?? 0);
                return h;
            }
        }
    }
}
