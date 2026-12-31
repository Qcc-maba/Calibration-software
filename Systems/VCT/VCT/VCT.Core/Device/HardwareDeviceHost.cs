using Maba.VCT.ComLayer;
using Maba.VCT.Common;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using System;
using System.Diagnostics;
using System.Linq;
using System.Threading.Tasks;

namespace Maba.VCT.Core.Device
{

    /// <summary>
    /// Hosts ONE physical instrument: wraps its <see cref="ComLayer.IComLayer"/>, cuts the incoming
    /// bytes into packets via the protocol parser, derives the serial number from the identification
    /// reply, routes each packet to the waiting <see cref="Sessions.BaseSession"/>, and owns the
    /// device's <see cref="IDeviceBL"/>. Measurements leave through BroadcastAllMeasurements.
    /// </summary>
    public class HardwareDeviceHost : IDeviceHost
    {
        #region Members

        private Events.EventsBus MainEventsBus = null;
        private HydraProtocolParser ProtocolParser = null;

        #endregion

        #region Properties

        public IDeviceBL BL { get; set; }
        public DateTime IdentificationDate { get; set; }

        public DeviceSettings DeviceSettings { get; internal set; }

        public ComLayer.IComLayer InternalComLayer { get; private set; }

        //Identity
        public string SN { get; private set; }

        public bool IsConnected
        {
            get
            {
                var com = InternalComLayer;
                return com != null && com.IsConnected;
            }
        }


        #endregion

        #region Session members

        private Sessions.BaseSession[] Sessions = null;

        private Sessions.GetSetTimeSession _SetGetTimeSession;
        private Sessions.InitSystemSession _InitSystemSession;
        private Sessions.RateSession _RateSession;
        private Sessions.InitChannelsSession _InitChannelsSession;
        private Sessions.LogsSession _LogsSession;

        //private Sessions.FormatSession _FormatSession;
        //private Sessions.ResetSession _ResetSession;


        #endregion

        #region ctor

        public HardwareDeviceHost(Events.EventsBus bus, ComLayer.IComLayer comLayer, DeviceSettings deviceSettings)
        {
            MainEventsBus = bus;
            this.DeviceSettings = deviceSettings;
            ReplaceComLayer(comLayer);

            Libs.Trace.Tracer.Info($"New Connection ({comLayer.Title})");


            ProtocolParser = new Common.HydraProtocolParser()
            {
                OnPacket = handlePacket
            };
        }

        #endregion

        #region Events

        public event Common.PacketDelegate PacketReceived; //PacketEventArgs
        public event Common.PacketDelegate PacketSent;     //PacketEventArgs 

        #endregion

        #region public methods

        internal void InitSessions(HardwareDeviceHost device = null)
        {
            if (Sessions == null)
            {
                Sessions = new Sessions.BaseSession[]
                {
                    _InitSystemSession= new Sessions.InitSystemSession(this),
                    _SetGetTimeSession = new Sessions.GetSetTimeSession(this),
                    _RateSession=new Sessions.RateSession(this),
                    _InitChannelsSession=new Sessions.InitChannelsSession(this),
                    _LogsSession= new Sessions.LogsSession(this),
                };
            }
            else if (device != null)
            {
                // MBA-967: a known device back on a new link starts a new conversation. A request
                // still in flight was sent on the old link and its reply is never coming; left in
                // place it takes the new link's replies instead. On 2026-10-08 the poll's LOG_COUNT?
                // swallowed every reply of the re-init ("HandlePacket error in session 4: Input string
                // was not in a correct format", 19 times). ReinitializeBL clears them the same way.
                for (int i = 0; i < Sessions.Length; i++)
                {
                    Sessions[i].OnDisconnect();
                }
            }
            if (device != null)
            {
                var previous = InternalComLayer;
                ReplaceComLayer(device.InternalComLayer);

                // MBA-967: the old link used to be dropped without being closed, which leaves a
                // serial handle for the finalizer to close at some random later moment. Only a dead
                // one is closed here. A live one is another link to an instrument with the same SN,
                // and closing it would just let the next rediscovery find it and swap back - so it is
                // left open on purpose, and its port stays locked until the service restarts. That is
                // logged, because nothing else would show it: with the AUTO port claimed it should be
                // rare, and the line says whether it is.
                if (previous != null && !ReferenceEquals(previous, InternalComLayer))
                {
                    if (previous.IsConnected)
                    {
                        Libs.Trace.Tracer.Info("[LINK] SN={0}: replaced by a new live link on {1}; the old live link on {2} is left open on purpose, and its port stays locked until the service restarts.",
                            SN, InternalComLayer?.Title, previous.Title);
                        // MBA-1129: most likely a second unit that reports the same SN - two units of one model
                        // with no serial. The web app is told (GetDevices) so it can say so.
                        _otherLiveLink = previous;
                    }
                    else
                    {
                        CloseQuietly(previous);
                    }
                }
            }
            OnConnection();
        }

        private IComLayer _otherLiveLink;

        /// <summary>
        /// MBA-1129: another live link that identified with this SN and that this device took over - two units that
        /// cannot be told apart (no serial). Null when there is none, or it has gone dead since.
        /// </summary>
        public IComLayer OtherLiveLink
        {
            get
            {
                var other = _otherLiveLink;
                return other != null && other.IsConnected && !ReferenceEquals(other, InternalComLayer) ? other : null;
            }
        }

        /// <summary>
        /// MBA-967: closes a link whose connection has died underneath it, and disconnects this
        /// device from it - sessions cleared, the BL told, a disconnect alert raised - exactly as if
        /// the link had reported closing. A dead USB-serial link never reports it: .NET's
        /// <c>SerialPort.IsOpen</c> just turns false, so until this ran the device sat with a dead
        /// link indefinitely.
        /// </summary>
        /// <returns>False when there is nothing to do: no link, or a live one.</returns>
        public bool ReleaseDeadLink()
        {
            var com = InternalComLayer;
            if (com == null || com.IsConnected) return false;

            Libs.Trace.Tracer.Info("[LINK] SN={0}: {1} no longer reports open - closing it so the port can be found again.",
                SN, com.Title);

            CloseQuietly(com);

            // SerialCom.Close raises LayerClosed, which disconnects us (_executer_Destroy). A layer
            // that closes without raising it is detached here instead, with the same outcome.
            if (ReferenceEquals(InternalComLayer, com))
            {
                OnDisconnection();
                _executer_Destroy(com);
            }
            return true;
        }

        private static void CloseQuietly(ComLayer.IComLayer com)
        {
            try
            {
                com.Close();
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[LINK] Closing {0}: {1}", com.Title, ex.Message);
            }
        }
        public void ReplaceComLayer(ComLayer.IComLayer comLayer)
        {
            //destroy old
            _executer_Destroy(InternalComLayer);

            //get new (if any. for Pending DeviceHost we kill them by ReplaceComLayer(null))
            if (comLayer != null)
            {
                InternalComLayer = comLayer;
                InternalComLayer.DataReceived += _executer_DataReceived;
                InternalComLayer.LayerClosed += _executer_Destroy;
            }
        }
        public void SendPacket(Common.IPacket p)
        {
            HardwarePacket pac = (HardwarePacket)p;


            var _com = InternalComLayer;

            if (IsConnected && _com != null)
            {
                //change TransactionId when it's out original Common.Packet

                Libs.Trace.Tracer.Info("PACKET <TX> " + pac.ToString());

                //_com.SendBytes(p.ToBytes());
                _com.SendString(pac.Command);
                if (PacketSent != null)
                {
                    PacketSent(this, new Common.PacketEventArgs(pac));
                }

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
        public void Timer()
        {
            JournalFlushHeld();
            if (Sessions != null)
            {
                for (int i = 0; i < Sessions.Length; i++)
                {
                    Sessions[i].Timer();
                }
            }
            if (BL != null)
            {
                BL.OnTimer();
                //Libs.Trace.Tracer.Info(true, $"Timer: {DateTime.Now}");

            }
        }

        #endregion

        #region API Remote Requests

        #region Init System
        public Task<Common.API.RemoteProtocolService.InitSystemResponse> Reset(Common.API.RemoteProtocolService.InitSystemRequest Request, Action<Common.API.RemoteProtocolService.InitSystemResponse> InitSystemResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.InitSystemResponse>(() =>
            {
                if (InitSystemResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var initSystemResponse = e as Common.API.RemoteProtocolService.InitSystemResponse;
                        InitSystemResponse(initSystemResponse);
                    };
                }
                return _InitSystemSession.HandleRequest(Request);
            });
        }
        public Task<Common.API.RemoteProtocolService.InitSystemResponse> Format(Common.API.RemoteProtocolService.InitSystemRequest Request, Action<Common.API.RemoteProtocolService.InitSystemResponse> InitSystemResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.InitSystemResponse>(() =>
            {
                if (InitSystemResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var initSystemResponse = e as Common.API.RemoteProtocolService.InitSystemResponse;
                        InitSystemResponse(initSystemResponse);
                    };
                }
                return _InitSystemSession.HandleRequest(Request);
            });
        }
        public Task<Common.API.RemoteProtocolService.InitSystemResponse> PrintType(Common.API.RemoteProtocolService.InitSystemRequest Request, Action<Common.API.RemoteProtocolService.InitSystemResponse> InitSystemResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.InitSystemResponse>(() =>
            {
                if (InitSystemResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var initSystemResponse = e as Common.API.RemoteProtocolService.InitSystemResponse;
                        InitSystemResponse(initSystemResponse);
                    };
                }
                return _InitSystemSession.HandleRequest(Request);
            });
        }
        public Task<Common.API.RemoteProtocolService.InitSystemResponse> Print(Common.API.RemoteProtocolService.InitSystemRequest Request, Action<Common.API.RemoteProtocolService.InitSystemResponse> InitSystemResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.InitSystemResponse>(() =>
            {
                if (InitSystemResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var initSystemResponse = e as Common.API.RemoteProtocolService.InitSystemResponse;
                        InitSystemResponse(initSystemResponse);
                    };
                }
                return _InitSystemSession.HandleRequest(Request);
            });
        }
        #endregion

        #region Set Date
        public Task<Common.API.RemoteProtocolService.GetSetDateResponse> SetTime(Common.API.RemoteProtocolService.GetSetDateRequest Request, Action<Common.API.RemoteProtocolService.GetSetDateResponse> SetTimeResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.GetSetDateResponse>(() =>
            {
                if (SetTimeResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var setTimeResponse = e as Common.API.RemoteProtocolService.GetSetDateResponse;
                        SetTimeResponse(setTimeResponse);
                    };
                }

                return _SetGetTimeSession.HandleRequest(Request);
            });
        }
        public Task<Common.API.RemoteProtocolService.GetSetDateResponse> SetDate(Common.API.RemoteProtocolService.GetSetDateRequest Request, Action<Common.API.RemoteProtocolService.GetSetDateResponse> SetDateResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.GetSetDateResponse>(() =>
            {
                if (SetDateResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var setDateResponse = e as Common.API.RemoteProtocolService.GetSetDateResponse;
                        SetDateResponse(setDateResponse);
                    };
                }

                return _SetGetTimeSession.HandleRequest(Request);
            });
        }
        public Task<Common.API.RemoteProtocolService.GetSetDateResponse> GetFullDate(GetSetDateRequest Request, Action<Common.API.RemoteProtocolService.GetSetDateResponse> GetFullDateResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.GetSetDateResponse>(() =>
            {
                if (GetFullDateResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var getFullDateResponse = e as Common.API.RemoteProtocolService.GetSetDateResponse;
                        GetFullDateResponse(getFullDateResponse);
                    };
                }

                return _SetGetTimeSession.HandleRequest(Request);
            });
        }

        #endregion

        #region Rate

        public Task<Common.API.RemoteProtocolService.RateResponse> Rate(Common.API.RemoteProtocolService.RateRequest Request, Action<Common.API.RemoteProtocolService.RateResponse> RateResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.RateResponse>(() =>
            {
                if (RateResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var rateResponse = e as Common.API.RemoteProtocolService.RateResponse;
                        RateResponse(rateResponse);
                    };
                }
                return _RateSession.HandleRequest(Request);
            });
        }
        public Task<Common.API.RemoteProtocolService.RateResponse> SetInterval(Common.API.RemoteProtocolService.RateRequest Request, Action<Common.API.RemoteProtocolService.RateResponse> RateResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.RateResponse>(() =>
            {
                if (RateResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var rateResponse = e as Common.API.RemoteProtocolService.RateResponse;
                        RateResponse(rateResponse);
                    };
                }
                return _RateSession.HandleRequest(Request);
            });
        }

        #endregion

        #region Init Channels

        public Task<Common.API.RemoteProtocolService.InitChannelsResponse> InitChannels(Common.API.RemoteProtocolService.InitChannelsRequest Request, Action<Common.API.RemoteProtocolService.InitChannelsResponse> InitChannelsResponse = null)
        {
            return Task.Factory.StartNew<Common.API.RemoteProtocolService.InitChannelsResponse>(() =>
            {
                if (InitChannelsResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var initChannelsResponse = e as Common.API.RemoteProtocolService.InitChannelsResponse;
                        InitChannelsResponse(initChannelsResponse);
                    };
                }
                return _InitChannelsSession.HandleRequest(Request);
            });
        }

        #endregion

        #region Logs

        public Task<LogsResponse> GetLogs(LogsRequest Request, Action<LogsResponse> LogsResponse = null)
        {
            return Task.Factory.StartNew<LogsResponse>(() =>
            {
                if (LogsResponse != null)
                {
                    Request.CallBackResponse = (o, e) =>
                    {
                        var logsResponse = (LogsResponse)e;
                        LogsResponse(logsResponse);
                    };
                }

                return _LogsSession.HandleRequest(Request);
            });
        }

        #endregion

        #endregion

        #region Fire Events

        /// <summary>UTC of the last measurement this device broadcast; null until scanning produces data.
        /// Drives the ServerCore data-timeout watchdog (MBA-485 AC5/AC6 — comm-loss / DataTimeout / DataRestored).</summary>
        public DateTime? LastMeasurementUtc { get; private set; }

        /// <summary>Edge-detection flag for the data-timeout watchdog so DataTimeout/DataRestored alerts fire once per transition.</summary>
        public bool DataTimedOut { get; set; }

        /// <summary>Guards against a double disconnect alert when both the self-disconnect and comm-loss paths fire (MBA-485 AC5).</summary>
        public bool DisconnectAlerted { get; set; }

        /// <summary>
        /// MBA-967 (review of #30): the logger's MABA id (21-337) as the last client that named it
        /// unambiguously did (<see cref="ServerCore.ResolveAndRememberLoggerId"/>). Alerts to a client
        /// that has named no logger - a browser that just reconnected - use it rather than the serial,
        /// so a drop announced as 21-337 is not followed by a return announced as FLUKE,2625A. Kept on
        /// the host because the host outlives its links: ServerCore reuses it when a known serial is
        /// found again on a new one. Null until some client names it.
        /// </summary>
        public string LastKnownLoggerId
        {
            get { return System.Threading.Volatile.Read(ref _lastKnownLoggerId); }
            internal set
            {
                var previous = System.Threading.Volatile.Read(ref _lastKnownLoggerId);
                System.Threading.Volatile.Write(ref _lastKnownLoggerId, value);
                if (value != previous && !string.IsNullOrEmpty(value))
                {
                    // MBA-1012: the journal learns the logger's MABA id (LoggerBound).
                    JournalLoggerId(value);
                }
            }
        }
        private string _lastKnownLoggerId;

        #region MBA-1012 session journal

        /*  The BL hands the journal what only it knows - the configuration it actually programmed,
            the logger's clock offset, the certificates it loaded, each scan's raw values - and the
            journal writes it to disk BEFORE the scan is broadcast. With no journal on the bus
            (tests, GUIMonitor) every call does nothing. */

        private readonly object _journalLock = new object();
        private int _journalLoggerRef = -1;
        private string _journalSessionId;

        // The family name the BLs write into ScanConfig ("Hydra2", "Daq9600"), not the class name.
        private string JournalFamily => BL?.SettingsFamily;

        /// <summary>
        /// Runs one journal call under the host's journal lock and never lets it throw: these run on
        /// the poll thread, the WebSocket thread and the certificate load, and a journal problem must
        /// not stop a scan from being broadcast or an init from finishing.
        /// </summary>
        private T JournalGuarded<T>(Func<Journal.SessionJournal, T> call, T fallback)
        {
            var journal = MainEventsBus?.Journal;
            if (journal == null) return fallback;
            try
            {
                T result;
                lock (_journalLock)
                {
                    result = call(journal);
                }
                if (_journalSessionReached)
                {
                    _journalSessionReached = false;
                    ApplyJournal(reinitWhenRestored: true);
                }
                return result;
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] #{0} journal call failed: {1}", SN, ex.Message);
                return fallback;
            }
        }

        /*  MBA-1012 PR 5: what the open session holds for this logger is applied as it is identified - by its
            serial, through the session's LoggerBound - rather than once for every logger when VCT starts,
            when none is identified yet: held side by side, several loggers' setups cancelled each other out,
            and a hold expires after five minutes. When no session can be read at identification (the last
            one is locked and being retried), the check waits for the first record that reaches one. */
        private volatile bool _journalCheckPending;
        private volatile bool _journalSessionReached;
        private volatile bool _setupRestored;

        /// <summary>
        /// MBA-1012 PR 5: the logger was identified, or found again on a new link (ServerCore, before its BL
        /// starts or its link is re-initialised). Takes its MABA id from the session, sets it up again with
        /// the session's setup - once per run of VCT, the first time it is identified - and holds it stopped
        /// when it was removed from the session.
        /// </summary>
        public void ApplyJournalOnIdentification()
        {
            ApplyJournal(reinitWhenRestored: false);
        }

        private void ApplyJournal(bool reinitWhenRestored)
        {
            if (MainEventsBus?.Journal == null) return;
            string mabaId = null;
            string family = null;
            Newtonsoft.Json.Linq.JObject setup = null;
            bool removed = false;
            bool bySerial = false;
            int familyLoggers = 0;
            var sessionOpen = JournalGuarded(journal => journal.TryGetLoggerSetup(SN, out mabaId, out setup, out removed, out family,
                                                                                 out bySerial, out familyLoggers), false);
            if (!sessionOpen)
            {
                _journalCheckPending = true;
                return;
            }
            _journalCheckPending = false;
            if (string.IsNullOrEmpty(mabaId)) return;

            // MBA-1129: a binding the session made by serial holds again after a restart - before the browsers
            // send their setup, the unit is that logger's.
            var unitSerial = Maba.VCT.CommServer.BL.HydraDevices.Settings.DeviceUnitSn.SerialOf(SN);
            if (bySerial && unitSerial != null)
                Maba.VCT.CommServer.BL.HydraDevices.Settings.LoggerUnitBindings.Bind(mabaId, unitSerial);

            if (string.IsNullOrEmpty(LastKnownLoggerId))
            {
                // The browsers name it by this id; until one does, alerts and a removal find it by it.
                LastKnownLoggerId = mabaId;
            }

            if (removed)
            {
                if (_scanStopped) return;
                Libs.Trace.Tracer.Info("[Journal] #{0} ({1}) was removed from the session; holding it stopped", SN, mabaId);
                RequestStopScanning("removed from the session");
                return;
            }

            if (setup == null || _setupRestored) return;
            _setupRestored = true;
            try
            {
                // MBA-1129: a session that ran two units of the family restores each into its own copy
                var settingsFamily = family ?? BL?.SettingsFamily;
                var ownCopy = unitSerial != null && (familyLoggers > 1
                    || Maba.VCT.CommServer.BL.HydraDevices.Settings.HardwareBL_Settings.Read().HasUnitConfig(settingsFamily, SN));
                var summary = RestoreSetupToSettings(setup, settingsFamily, ownCopy ? SN : null);
                Libs.Trace.Tracer.Info("[Journal] #{0} ({1}) set up again from the session: channels {2}, {3} sensor(s) - {4}",
                    SN, mabaId, (string)setup["channels"] ?? "-", (setup["sensors"] as Newtonsoft.Json.Linq.JArray)?.Count ?? 0, summary);
                if (reinitWhenRestored) MarkPendingReconfigure("setup restored from the session journal");
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] #{0} ({1}) the session's setup was not applied: {2}", SN, mabaId, ex.Message);
            }
        }

        /// <summary>
        /// One logger's setup from the session into the settings of its own family (the one the session
        /// bound it under), the way a Confirm puts it there: channel list, rate, interval, and each sensor
        /// on its channels in place of the per-channel sensors before. Never routed by MABA id - see
        /// HardwareBL_Settings.RestoreFamilyConfig.
        /// </summary>
        internal static string RestoreSetupToSettings(Newtonsoft.Json.Linq.JObject setup, string family)
        {
            return RestoreSetupToSettings(setup, family, null);
        }

        /// <param name="unitSn">MBA-1129: restore into this unit's own copy of the family's setup; null for the family block.</param>
        internal static string RestoreSetupToSettings(Newtonsoft.Json.Linq.JObject setup, string family, string unitSn)
        {
            var loggerId = ((string)setup["loggerId"]).Trim();
            if (string.IsNullOrWhiteSpace(family))
            {
                return "not applied: the session does not say which family the logger is";
            }
            var sensors = (setup["sensors"] as Newtonsoft.Json.Linq.JArray ?? new Newtonsoft.Json.Linq.JArray())
                .Select(s => new System.Collections.Generic.KeyValuePair<string, string>((string)s["sensorId"], (string)s["channels"]));
            var settings = Maba.VCT.CommServer.BL.HydraDevices.Settings.HardwareBL_Settings.Read();
            var summary = unitSn != null
                ? settings.RestoreUnitConfig(family, unitSn, loggerId, (string)setup["rate"], (string)setup["interval"], (string)setup["channels"], sensors)
                : settings.RestoreFamilyConfig(family, loggerId, (string)setup["rate"], (string)setup["interval"], (string)setup["channels"], sensors);
            return summary ?? "not applied: no settings family '" + family + "'";
        }

        /// <summary>This logger's number in the open session, starting a session when none is open. -1 when there is none. Call under _journalLock.</summary>
        private int JournalLoggerRef(Journal.SessionJournal journal)
        {
            var sessionId = journal.EnsureSession("scan");
            if (sessionId == null)
            {
                return -1;
            }
            if (sessionId != _journalSessionId)
            {
                _journalSessionId = sessionId;
                _journalLoggerRef = -1;
                // MBA-1012 PR 5: a session that could not be read when this logger was identified - checked
                // once this call has let go of the lock (JournalGuarded).
                if (_journalCheckPending) _journalSessionReached = true;
            }
            if (_journalLoggerRef < 0)
            {
                _journalLoggerRef = journal.BindLogger(SN, JournalFamily, LastKnownLoggerId, IsBoundBySerial(LastKnownLoggerId));
            }
            return _journalLoggerRef;
        }

        /*  Records made while no session can be opened - the unfinished session from before a
            restart is locked and being retried (up to ~5 min), or the disk refuses a new one - are
            held here in order and written as soon as a session opens, before the record that opened
            it. Kept in memory only, so a crash inside that window still loses them; capped so a disk
            that never comes back does not grow the service without limit. */
        private sealed class HeldRecord
        {
            public bool IsScan;
            public Func<Journal.SessionJournal, int, bool> Write;
            /// <summary>
            /// A held scan's stamp (SessionJournal.HoldStamp), taken when it is held, under _journalLock, so it
            /// is set before anything can write the record; else 0. The broadcast that follows carries it.
            /// </summary>
            public long HeldAt;
        }

        /// <summary>The scan just held, for the broadcast that follows it to carry its stamp. Under _journalLock.</summary>
        private HeldRecord _lastHeldScan;

        private readonly System.Collections.Generic.LinkedList<HeldRecord> _journalBacklog =
            new System.Collections.Generic.LinkedList<HeldRecord>();
        internal const int JournalBacklogLimit = 5000;
        private int _journalBacklogDropped;

        /// <summary>The last <see cref="JournalRecord"/> held its record (no session yet). Under _journalLock.</summary>
        private bool _lastRecordHeld;

        /// <summary>
        /// MBA-1012 PR 3: the scan just passed to <see cref="JournalScan"/> is in the journal or held
        /// for it - so the next <see cref="BroadcastAllMeasurements"/> marks its packet
        /// <see cref="HardwarePacket.InJournal"/> and the browsers fed from the journal are not sent it
        /// twice. False when the journal is off or the write failed: those browsers then get the plain
        /// broadcast, as every browser did before.
        /// </summary>
        private volatile bool _scanInJournal;
        private long _scanJournalSeq;
        private string _scanJournalSession;

        /// <summary>Number of records waiting for a session. For tests.</summary>
        internal int JournalBacklogCount { get { lock (_journalLock) { return _journalBacklog.Count; } } }

        /// <summary>
        /// Writes one record for this logger, or holds it until a session opens. Call inside
        /// <see cref="JournalGuarded{T}"/>. False when it was held or not written. A null
        /// <paramref name="write"/> only writes what is held, when a session can be opened.
        /// <paramref name="live"/>: a scan about to go out on the plain broadcast, which carries its hold
        /// stamp; false for one read back from the logger's memory, which is never broadcast.
        /// </summary>
        private bool JournalRecord(Journal.SessionJournal journal, Func<Journal.SessionJournal, int, bool> write, bool isScan = false, bool live = true)
        {
            int r = JournalLoggerRef(journal);
            if (r < 0)
            {
                if (write == null) return false;
                if (_journalBacklog.Count >= JournalBacklogLimit)
                {
                    DropOldestHeld();
                }
                var held = new HeldRecord { IsScan = isScan, Write = write, HeldAt = isScan && live ? Journal.SessionJournal.HoldStamp() : 0 };
                _journalBacklog.AddLast(held);
                if (isScan && live) _lastHeldScan = held;
                _lastRecordHeld = true;
                return false;
            }
            _lastRecordHeld = false;

            if (_journalBacklog.Count > 0)
            {
                int held = _journalBacklog.Count;
                while (_journalBacklog.Count > 0)
                {
                    var next = _journalBacklog.First.Value;
                    _journalBacklog.RemoveFirst();
                    try
                    {
                        using (Journal.SessionJournal.BackfillScope(next.HeldAt))
                        {
                            next.Write(journal, r);
                        }
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[Journal] #{0} a held record could not be written: {1}", SN, ex.Message);
                    }
                }
                Libs.Trace.Tracer.Info("[Journal] #{0} session {1} open: wrote {2} record(s) held while there was none ({3} scans dropped)",
                    SN, _journalSessionId, held, _journalBacklogDropped);
                _journalBacklogDropped = 0;
            }
            return write == null || write(journal, r);
        }

        /// <summary>
        /// The backlog is full: the oldest SCAN goes. The configuration, clock and certificate records
        /// stay - they are few, and the scans still held cannot be read or corrected without them.
        /// </summary>
        private void DropOldestHeld()
        {
            var node = _journalBacklog.First;
            while (node != null && !node.Value.IsScan)
            {
                node = node.Next;
            }
            _journalBacklog.Remove(node ?? _journalBacklog.First);
            if (_journalBacklogDropped++ == 0)
            {
                Libs.Trace.Tracer.Info("[Journal] #{0} no session for a while: {1} records held; the oldest scans are being dropped", SN, JournalBacklogLimit);
            }
        }

        /// <summary>
        /// Writes the held records once a session can be opened, without waiting for this logger's
        /// next record - one unplugged or stopped right after the lock cleared sends none. Called from
        /// the device timer; does nothing when nothing is held.
        /// </summary>
        internal void JournalFlushHeld()
        {
            JournalGuarded(journal => _journalBacklog.Count > 0 && JournalRecord(journal, null), false);
        }

        /// <summary>The logger's MABA id became known: LoggerBound, when the logger is already in the session.</summary>
        private void JournalLoggerId(string mabaId)
        {
            JournalGuarded(journal =>
            {
                if (_journalLoggerRef >= 0) journal.BindLogger(SN, JournalFamily, mabaId, IsBoundBySerial(mabaId));
                return true;
            }, false);
        }

        /// <summary>
        /// MBA-1129: journals the logger's binding again, now that it is made by serial - the id may have been named
        /// by a browser before (LoggerBound without "by"). Writes nothing when the journal already says so.
        /// </summary>
        internal void JournalBindingBySerial()
        {
            var id = LastKnownLoggerId;
            if (!string.IsNullOrEmpty(id) && IsBoundBySerial(id)) JournalLoggerId(id);
        }

        /// <summary>MBA-1129: whether <paramref name="mabaId"/> is this unit's logger by serial (LoggerBound <c>"by":"serial"</c>).</summary>
        private bool IsBoundBySerial(string mabaId)
        {
            var bound = Maba.VCT.CommServer.BL.HydraDevices.Settings.LoggerUnitBindings.LoggerIdOfDevice(SN);
            return bound != null && string.Equals(bound, (mabaId ?? "").Trim(), StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>What the BL programmed into the logger: channel order, sensor per channel, interval ...</summary>
        public void JournalScanConfig(Newtonsoft.Json.Linq.JObject config)
        {
            JournalGuarded(journal => JournalRecord(journal, (j, r) =>
            {
                j.RecordScanConfig(r, config);
                return true;
            }), false);
        }

        /// <summary>
        /// PC clock minus logger clock, just measured (null: not measured yet). <paramref name="newEpoch"/>:
        /// the logger's clock is being set, so later scan times are not comparable with earlier ones.
        /// </summary>
        public void JournalClockOffset(double? pcMinusLoggerSeconds, DateTime measuredAtPc, bool newEpoch)
        {
            JournalGuarded(journal => JournalRecord(journal, (j, r) =>
            {
                j.RecordClockOffset(r, pcMinusLoggerSeconds, measuredAtPc, newEpoch);
                return true;
            }), false);
        }

        /// <summary>The correction rows a sensor's readings are corrected with.</summary>
        public void JournalCertificate(string sensor, Newtonsoft.Json.Linq.JToken certificate)
        {
            JournalGuarded(journal => JournalRecord(journal, (j, r) =>
            {
                j.RecordCertificate(sensor, certificate);
                return true;
            }), false);
        }

        /// <summary>
        /// One scan, raw, in the order of the configuration last given to <see cref="JournalScanConfig"/>.
        /// False when it was not written now (no journal, held until a session opens, a duplicate, a
        /// write failure); the broadcast goes
        /// ahead either way - a disk problem must not blank the live graph.
        /// </summary>
        public bool JournalScan(DateTime? loggerTime, DateTime? pcTime, System.Collections.Generic.IList<double?> raw,
            System.Collections.Generic.IDictionary<int, string> flags)
        {
            bool held = false;
            long seq = 0;
            string session = null;
            bool written = JournalGuarded(journal =>
            {
                var ok = JournalRecord(journal, (j, r) => j.RecordScan(r, loggerTime, pcTime, raw, flags, out seq, out session), isScan: true);
                held = _lastRecordHeld;
                return ok;
            }, false);
            System.Threading.Volatile.Write(ref _scanJournalSession, written ? session : null);
            System.Threading.Interlocked.Exchange(ref _scanJournalSeq, written ? seq : 0);
            // Only a written scan: one merely held reaches the browsers on the plain broadcast now (the
            // live graph must not wait for a session to open), and the feed skips it when it is written.
            _scanInJournal = written;
            return written;
        }

        /// <summary>
        /// MBA-1012 PR 4: a scan read back from the logger's memory - recorded while VCT was not
        /// reading it (stopped, restarting, the link down) - in the order of the configuration it was
        /// recorded under. Never broadcast, so it leaves the marks of the next broadcast alone; the feed
        /// sends it to the browsers once written. False when it was not written now (held, a scan the
        /// journal already has, no journal).
        /// </summary>
        public StoredScanResult JournalStoredScan(DateTime loggerTime, System.Collections.Generic.IList<double?> raw,
            System.Collections.Generic.IDictionary<int, string> flags)
        {
            return JournalGuarded(journal =>
            {
                bool alreadyJournaled = false;
                if (JournalRecord(journal, (j, r) =>
                    {
                        alreadyJournaled = j.IsJournaled(r, loggerTime);
                        return !alreadyJournaled && j.RecordScan(r, loggerTime, null, raw, flags);
                    }, isScan: true, live: false))
                {
                    return StoredScanResult.Written;
                }
                if (alreadyJournaled) return StoredScanResult.AlreadyJournaled;
                return _lastRecordHeld ? StoredScanResult.Held : StoredScanResult.NotWritten;
            }, StoredScanResult.NotWritten);
        }

        /// <summary>What became of a scan read back from the logger's memory.</summary>
        public enum StoredScanResult
        {
            /// <summary>Written to the journal now.</summary>
            Written,
            /// <summary>The journal already has it (same clock epoch, logger time not newer).</summary>
            AlreadyJournaled,
            /// <summary>No session can be opened yet; held in memory and written once one opens.</summary>
            Held,
            /// <summary>Not written: no journal, no configuration for the logger, or a write failure.</summary>
            NotWritten,
        }

        /*  MBA-1012 PR 4: reading back a full logger memory takes minutes, and the logger sends nothing
            live meanwhile. The data watchdog would read that as a power cut and re-initialise the
            device every minute, each re-init retiring the read-back in progress. While a read-back
            runs the tick leaves the device's watchdog alone (bounded by the read-back's own timeout),
            and the watchdog's clock restarts when it ends. */
        private long _readBackUntilTicks;

        /// <summary>A read-back of the logger's memory starts; the data watchdog leaves the device alone until <paramref name="untilUtc"/> or <see cref="EndReadBack"/>.</summary>
        public void BeginReadBack(DateTime untilUtc)
        {
            System.Threading.Interlocked.Exchange(ref _readBackUntilTicks, untilUtc.Ticks);
        }

        /// <summary>The read-back ended (or was retired by a re-init): the watchdog judges the device again, counting from now.</summary>
        public void EndReadBack()
        {
            if (System.Threading.Interlocked.Exchange(ref _readBackUntilTicks, 0) != 0)
            {
                RestartWatchdogClockForReconfiguration(DateTime.UtcNow);
            }
        }

        /// <summary>Whether a read-back is running now (ServerCore.CheckDataTimeouts skips the watchdog then).</summary>
        public bool IsReadingBack(DateTime nowUtc)
        {
            var until = System.Threading.Interlocked.Read(ref _readBackUntilTicks);
            return until != 0 && nowUtc.Ticks < until;
        }

        /// <summary>
        /// MBA-1012 PR 4: the channels last programmed into this logger, as the open session recorded
        /// them - after a VCT restart, the order its stored scans were recorded in. Null when no session
        /// is open or the session has no configuration for it. Opens no session.
        /// </summary>
        public System.Collections.Generic.IList<int> JournalProgrammedChannels()
        {
            return JournalGuarded(journal =>
                journal.TryGetLoggerState(SN, out _, out var channels) ? channels : null, null);
        }

        /// <summary>Any other logger event: ScanStarted, ScanStopped ... <c>logger</c> is added to the data.</summary>
        public void JournalEvent(string type, Newtonsoft.Json.Linq.JObject data = null)
        {
            data = data ?? new Newtonsoft.Json.Linq.JObject();
            JournalGuarded(journal => JournalRecord(journal, (j, r) =>
            {
                data["logger"] = r;
                j.AppendEvent(type, data);
                return true;
            }), false);
        }

        #endregion

        /// <summary>
        /// MBA-962: UTC of the last measurement whose values actually <em>differed</em> from the one
        /// before it. Null until the device has produced two distinct readings.
        /// <para>
        /// This exists because of what a station log showed during a communication interruption. The
        /// link never dropped - the serial port stayed open - and the server went on reading the
        /// instrument's log buffer and broadcasting the same entries over and over:
        /// <c>1,20.9917353964817</c> identical to thirteen decimal places, every 34 seconds, for
        /// minutes. To the operator the readings had stopped; to the watchdog, which only asked
        /// whether a broadcast had happened, the device looked perfectly healthy, so DataTimeout
        /// never fired and the recovery that would have fixed it never ran.
        /// </para>
        /// <para>
        /// MBA-967: values alone cannot tell those two apart from a stable bath. A Hydra reads to
        /// 0.1 °C, so a settled bath gives identical scans; on 2026-09-29 this fired three times in
        /// one night while the logger's own scan time moved on by 30 s on every read, and each time
        /// the recovery reset the logger and cost a 48 s gap in the data. Where the instrument
        /// reports when it scanned, that time is part of the comparison: a new scan time is a new
        /// measurement whatever its values, and a re-read log entry carries its old time.
        /// </para>
        /// </summary>
        public DateTime? LastDistinctMeasurementUtc { get; private set; }

        /// <summary>
        /// Whether repeated identical readings should count as a fault on this device. Off by
        /// default and switched on by the BL, because it is only true for an instrument that
        /// measures: a source reports the setpoint it was told to produce, and that value is
        /// supposed to stay exactly the same for as long as the operator leaves it alone.
        /// </summary>
        public bool StaleDataDetectionEnabled { get; set; }

        /// <summary>The values behind the previous broadcast, for comparison. Not a hash: the packet
        /// is short, and a collision here would hide the very fault this is looking for.</summary>
        private string _lastMeasurementSignature;

        /// <summary>
        /// What the watchdog should judge this device by. A device that repeats itself is only a
        /// fault where <see cref="StaleDataDetectionEnabled"/> says so; everywhere else this is the
        /// plain "did anything arrive" timestamp it has always been.
        /// </summary>
        public DateTime? WatchdogMeasurementUtc
        {
            get { return StaleDataDetectionEnabled ? LastDistinctMeasurementUtc : LastMeasurementUtc; }
        }

        /// <summary>MBA-962: UTC of the last power-cycle recovery attempt; null while the device is producing data.</summary>
        public DateTime? LastRecoveryAttemptUtc { get; set; }

        /// <summary>MBA-962: recovery attempts made since this device last produced data, so the retry is bounded.</summary>
        public int RecoveryAttempts { get; set; }

        /// <summary>
        /// MBA-974: set when a live WS config change wants this device's BL re-initialized. Must not
        /// be acted on inline on the WebSocket receive thread - that would race BL.OnTimer on the
        /// device tick thread (OnConnection(true) resets the state machine's step/index while a tick
        /// may be mid-DoWork) and, since OnCreateStates does a blocking SQL read, would also block the
        /// receive loop and stall anything waiting on DeviceHost_Slim's write lock. Mark here; the tick
        /// thread (ServerCore.CheckDataTimeouts) takes and acts on it between ticks instead, the same
        /// way MBA-962's power-cycle recovery already does. Interlocked so a mark from the WS thread
        /// and a take from the tick thread never race, and two marks before the next tick coalesce
        /// into a single re-init instead of one racing the other mid-sequence.
        /// </summary>
        private string _pendingReconfigureReason;

        /// <summary>Records that this device's BL should be re-initialized on the next tick.</summary>
        public void MarkPendingReconfigure(string reason)
        {
            System.Threading.Interlocked.Exchange(ref _pendingReconfigureReason, reason ?? "live reconfiguration from web app");
        }

        /// <summary>Atomically reads and clears the pending reconfigure reason, or null when none is set.</summary>
        public string TakePendingReconfigureReason()
        {
            return System.Threading.Interlocked.Exchange(ref _pendingReconfigureReason, null);
        }

        /*  MBA-967: "stop scan" from the logger window. A stopped logger is silent on purpose, and three
            things would otherwise start it again within about a minute: the data watchdog's power-cycle
            recovery (it reads the silence as a power cut), a live reconfiguration (the calibration graph
            re-sends the saved setup on mount and on every reconnect), and a reconnect of the link. So
            the host remembers the stop until the operator's next Confirm, whose Status:Start resumes it.
            Set on the WebSocket thread; the stop itself runs on the device tick thread
            (ServerCore.CheckDataTimeouts), for the same reason ReinitializeBL does - see
            MarkPendingReconfigure. */
        private volatile bool _scanStopped;
        private string _pendingStopReason;

        /// <summary>MBA-967: the operator stopped this device's scan and has not confirmed a new one since.</summary>
        public bool ScanStopped => _scanStopped;

        /// <summary>
        /// MBA-967: records the operator's stop; the next tick carries it out (<see cref="StopScanning"/>).
        /// From here on the watchdog, a live reconfiguration and a reconnect leave the device alone.
        /// </summary>
        public void RequestStopScanning(string reason)
        {
            // MBA-1129 (review of #184): a Start kept for the first check no longer stands. Under the check's lock, so a
            // Start the check accepts and this Stop are journaled in the order they happened (round 3).
            lock (_journaledStopGate)
            {
                _startBeforeJournalCheck = false;
                _scanStopped = true;
                System.Threading.Interlocked.Exchange(ref _pendingStopReason, reason ?? "stop scan from web app");
                // MBA-1012: an automatic resume after a restart must not restart a logger the operator stopped.
                JournalEvent("ScanStopped", new Newtonsoft.Json.Linq.JObject { ["reason"] = reason ?? "stop scan from web app" });
            }
        }

        /// <summary>
        /// MBA-1012 PR 4: after a VCT restart the logger is set up and started again on its own - unless
        /// the open session says the operator stopped it and never resumed it. Then it is held stopped as
        /// <see cref="RequestStopScanning"/> holds it, without journaling a second ScanStopped, and the
        /// next tick carries the stop out. False, and nothing changed, when the session does not say so
        /// or the device is already held stopped.
        /// </summary>
        public bool ResumeJournaledStop()
        {
            // Asked once per host, at the first init after VCT starts; every later init is the operator's
            // or the watchdog's, and the host knows. With no session open yet (the last one locked and
            // being retried) there is no answer: the logger is set up, and that init records ScanStarted,
            // held until the session reopens (JournalScanStartedIfMarkedStopped), so the reopened session
            // does not stop it later.
            lock (_journaledStopGate)
            {
                if (_journaledStopChecked || _scanStopped) return false;
                _journaledStopChecked = true;
            }
            string mabaId = null;
            var stopped = JournalGuarded(journal =>
            {
                if (journal.SessionId == null)
                {
                    _journaledStopDeferred = true;
                    return false;
                }
                journal.TryGetLoggerSetup(SN, out mabaId, out _, out _);
                return journal.TryGetLoggerState(SN, out var s, out _) && s;
            }, false);

            /*  MBA-1129 (bench, 2026-12-30): the operator confirmed this logger before this check - its Start reached no
                identified device and was noted, or reached this host before it asked the session (review of #184). It
                is newer than the session's stop, so the unit scans; ScanStarted is journaled, so the session no longer
                says it is stopped. A note is taken here whatever the session says, so none is left behind. */
            var startedFor = StartsBeforeIdentification.Take(SN, mabaId, BL?.SettingsFamily, id => ServerCore.CouldBeLoggerOf(id, this));

            /*  Review of #184 (round 2): a Start that reaches this host while the session is being read is still kept
                (NoteStartBeforeJournalCheck records until here), and the decision to hold the unit stopped is taken under
                the same lock - so no Start falls between the check and the stop. */
            lock (_journaledStopGate)
            {
                _journaledStopDecided = true;
                if (_startBeforeJournalCheck && startedFor == null) startedFor = mabaId ?? SN;
                _startBeforeJournalCheck = false;
                // round 3: a Stop that came while the session was read is newer than any Start before it - it already
                // holds the unit and journaled ScanStopped
                if (_scanStopped) return false;
                if (!stopped) return false;
                if (startedFor != null)
                {
                    // under the lock: a Stop right after this is journaled after it, so the session ends stopped
                    JournalEvent("ScanStarted", new Newtonsoft.Json.Linq.JObject { ["reason"] = "confirmed again before the logger was identified" });
                }
                else
                {
                    _scanStopped = true;
                    System.Threading.Interlocked.Exchange(ref _pendingStopReason, "stopped by the operator before VCT restarted");
                }
            }
            if (startedFor != null)
            {
                Libs.Trace.Tracer.Info("[STOP] SN={0}: the open session says its scan was stopped, but logger '{1}' was confirmed again before it was identified; scanning", SN, startedFor);
                return false;
            }

            Libs.Trace.Tracer.Info("[STOP] SN={0}: the open session says its scan was stopped and not resumed; keeping it stopped", SN);
            return true;
        }

        private volatile bool _journaledStopChecked;
        /// <summary>MBA-1129 (review of #184): guards the first check against a Start that reaches this host meanwhile.</summary>
        private readonly object _journaledStopGate = new object();
        /// <summary>A Start for this unit's logger reached it before the first check decided; the check lets it count.</summary>
        private bool _startBeforeJournalCheck;
        /// <summary>The first check has decided whether to hold the unit stopped; a Start after it is an ordinary resume.</summary>
        private bool _journaledStopDecided;

        /// <summary>
        /// MBA-1129 (review of #184): a Start for this unit's logger, while its first init has not asked the open session
        /// yet or is still reading it (the certificates load between the BL's creation and that check). Kept for the
        /// check, which then does not hold the unit stopped. False once the check has decided: the Start is then an
        /// ordinary resume (round 2: not as soon as the check begins).
        /// </summary>
        public bool NoteStartBeforeJournalCheck()
        {
            lock (_journaledStopGate)
            {
                if (_journaledStopDecided) return false;
                _startBeforeJournalCheck = true;
                return true;
            }
        }
        /// <summary>The first init found no session to ask; the logger is being set up regardless.</summary>
        private volatile bool _journaledStopDeferred;

        /// <summary>
        /// MBA-1012 PR 4: an init is about to set this logger up and scan, while the open session still
        /// says it is stopped (the restart's check did not run, or a resume's ScanStarted was not
        /// written). Records ScanStarted, so a later init does not find a stop the operator does not see.
        /// </summary>
        public void JournalScanStartedIfMarkedStopped(string reason)
        {
            if (_scanStopped) return;
            if (_journaledStopDeferred)
            {
                // No session could say at the start; written (or held until one reopens) unconditionally.
                _journaledStopDeferred = false;
                JournalEvent("ScanStarted", new Newtonsoft.Json.Linq.JObject { ["reason"] = reason + " (no session was open when VCT started)" });
                return;
            }
            if (JournalGuarded(journal => journal.TryGetLoggerState(SN, out var s, out _) && s, false))
            {
                JournalEvent("ScanStarted", new Newtonsoft.Json.Linq.JObject { ["reason"] = reason });
            }
        }

        /// <summary>Atomically reads and clears the pending stop, or null when none is set.</summary>
        public string TakePendingStopReason()
        {
            return System.Threading.Interlocked.Exchange(ref _pendingStopReason, null);
        }

        /// <summary>
        /// MBA-967: the operator confirmed a scan again (Status:Start). Clears the stop and asks for a
        /// re-init - needed even when the configuration is unchanged, because an unchanged
        /// LoggerConfiguration triggers none, and the stop reset the logger. A stop not yet carried out
        /// is simply dropped. False, and nothing marked, when the device was not stopped.
        /// </summary>
        public bool RequestResumeScanning(string reason)
        {
            if (!_scanStopped) return false;

            System.Threading.Interlocked.Exchange(ref _pendingStopReason, null);
            _scanStopped = false;
            MarkPendingReconfigure(reason ?? "scan resumed from web app");
            JournalEvent("ScanStarted", new Newtonsoft.Json.Linq.JObject { ["reason"] = reason ?? "scan resumed from web app" });
            return true;
        }

        /// <summary>
        /// MBA-967: carries out a stop. Tick thread only (ServerCore.CheckDataTimeouts). Drops the
        /// requests queued and in flight - a poll's LOG_COUNT? or LOGGED? must not follow the stop - puts
        /// the watchdog back to idle, as for a device that has not been asked to scan, and has the BL
        /// stop and reset the instrument. Readings already broadcast are untouched.
        /// </summary>
        /// <returns>False when the BL has nothing to stop; the device is then not left marked stopped.</returns>
        public bool StopScanning(string reason)
        {
            var bl = this.BL;
            if (bl == null)
            {
                Libs.Trace.Tracer.Info("[STOP] SN={0} has no BL; nothing to stop ({1})", SN, reason);
                _scanStopped = false;
                return false;
            }

            // Asked before anything is cleared (review of #28): a BL that cannot stop keeps its queued
            // requests and its watchdog clock, so "left as it was" is literally true and its watchdog
            // goes on judging it from its last reading.
            if (!bl.CanStopScanning)
            {
                Libs.Trace.Tracer.Info("[STOP] SN={0}: its BL does not scan; left as it was ({1})", SN, reason);
                _scanStopped = false;
                return false;
            }

            Libs.Trace.Tracer.Info("[STOP] SN={0} stopping the scan: {1}", SN, reason);

            if (Sessions != null)
            {
                for (int i = 0; i < Sessions.Length; i++)
                {
                    Sessions[i].OnDisconnect();
                }
            }

            LastMeasurementUtc = null;
            LastDistinctMeasurementUtc = null;
            _lastMeasurementSignature = null;
            DataTimedOut = false;
            LastRecoveryAttemptUtc = null;
            RecoveryAttempts = 0;

            if (!bl.StopScanning(reason))
            {
                // Said it could stop, then did not. The requests and the watchdog are already reset,
                // so the line does not claim the device was left as it was.
                Libs.Trace.Tracer.Info("[STOP] SN={0}: its BL did not stop the scan; requests dropped and watchdog reset, but the device is not held stopped", SN);
                _scanStopped = false;
                return false;
            }
            return true;
        }

        /// <summary>
        /// MBA-967: the operator's reconfiguration restarts the scan, so the watchdog's 60 s start again
        /// from here instead of from the last reading before it. On the bench a Confirm at 14:50:27,
        /// 23 s after a reading, put the first new reading at 14:51:07; the watchdog, still counting from
        /// 14:50:04, fired "No data received for 60 seconds" at 14:51:04, and its power-cycle recovery
        /// reset a healthy logger a second time - 100 s without data instead of about 40.
        /// <para>
        /// Called twice per reconfiguration: by <c>ServerCore.CheckDataTimeouts</c> when it takes the
        /// re-init, and by the Hydra2 BL when its new polling loop starts, after the channel setup. The
        /// setup takes about 2 s per channel and the first reading then waits up to ~28 s more, so with
        /// 16-20 channels it lands 65-75 s after the first restart - past the 60 s on its own.
        /// </para>
        /// <para>
        /// Only for a device that is currently fine. One already declared silent keeps its clock, so a
        /// reconfiguration can neither hide a real fault nor announce a recovery that has not happened
        /// (the watchdog would read a fresh timestamp as "data resumed"). "Never measured" stays null,
        /// which the watchdog reads as idle, not silent. Power-cycle recovery does not come through here -
        /// see <c>RecoveryDoesNotClearTheStallTimestamp</c>.
        /// </para>
        /// </summary>
        /// <returns>True when the clock was restarted.</returns>
        public bool RestartWatchdogClockForReconfiguration(DateTime nowUtc)
        {
            if (DataTimedOut || !LastMeasurementUtc.HasValue) return false;

            LastMeasurementUtc = nowUtc;
            if (LastDistinctMeasurementUtc.HasValue) LastDistinctMeasurementUtc = nowUtc;
            return true;
        }

        /// <summary>
        /// MBA-962: the BL's way to report a fault it alone can see, as a WS alert about this device.
        /// <paramref name="channel"/> is the channel number as text, or "ALL" for a device-wide alert.
        /// </summary>
        public void RaiseAlert(string alertType, string message, string channel)
        {
            Libs.Trace.Tracer.Info("[ALERT] SN={0} Channel={1} {2}: {3}", SN, channel, alertType, message);
            MainEventsBus?.Fire_DeviceAlert(this, new Events.DeviceAlertEventArgs(this, alertType, message, channel));
        }

        /// <summary>
        /// MBA-962 (power-cycle recovery): re-run the BL's init sequence on a device that is still
        /// connected but has stopped producing data.
        ///
        /// A logger that loses power and comes back has forgotten its scan configuration, while the
        /// serial port stayed open the whole time — so nothing looks disconnected, no discovery pass
        /// will find it (the port is held), and the session that was polling for logs waits for a
        /// device that will never answer on its own. Only re-sending the setup sequence starts it
        /// scanning again.
        ///
        /// The sessions are reset first: OnDisconnect clears the in-flight request and drains the
        /// queue, so the restart does not begin behind a pile of requests aimed at the device's
        /// pre-power-cut state.
        /// </summary>
        /// <returns>false when there is no BL to restart, so the caller can log the difference
        /// between "recovery attempted" and "nothing to recover".</returns>
        public bool ReinitializeBL(string reason)
        {
            var bl = this.BL;
            if (bl == null)
            {
                Libs.Trace.Tracer.Info("[RECOVERY] SN={0} has no BL to re-initialize ({1})", SN, reason);
                return false;
            }

            Libs.Trace.Tracer.Info("[RECOVERY] SN={0} re-initializing the device BL: {1}", SN, reason);

            if (Sessions != null)
            {
                for (int i = 0; i < Sessions.Length; i++)
                {
                    Sessions[i].OnDisconnect();
                }
            }

            // OnConnection(true) is the BL's own restart: it rebuilds the state array, resets every
            // state and puts the machine back at the first step (*IDN?/*RST onward).
            bl.OnConnection(true);
            return true;
        }

        public void BroadcastMeasurement(int channel, double value)
        {
            LastMeasurementUtc = DateTime.UtcNow;
            var packet = new HardwarePacket(string.Format(System.Globalization.CultureInfo.InvariantCulture, "E,{0},{1},{2}", SN, channel, value), false);
            IncomingEvents(packet);
        }

        /// <param name="instrumentScanTime">The scan time as the instrument's own clock recorded it,
        /// when it records one. Only compared, never shown: it tells a new scan from a re-read one
        /// (see <see cref="LastDistinctMeasurementUtc"/>).</param>
        /// <param name="measuredAt">When the reading was taken, in the PC's local time, for the
        /// clients. Null sends the time of the broadcast, as before.</param>
        public void BroadcastAllMeasurements(System.Collections.Generic.List<int> channels, System.Collections.Generic.List<double> values,
                                             DateTime? instrumentScanTime = null, DateTime? measuredAt = null)
        {
            LastMeasurementUtc = DateTime.UtcNow;
            // Build multi-channel packet: E,SN,ch1,val1,ch2,val2,...
            var sb = new System.Text.StringBuilder();
            sb.Append("E,");
            sb.Append(SN);
            for (int i = 0; i < channels.Count && i < values.Count; i++)
            {
                sb.AppendFormat(System.Globalization.CultureInfo.InvariantCulture, ",{0},{1}", channels[i], values[i]);
            }
            var rawPacket = sb.ToString();

            // The packet already is the reading, channel by channel, so it is the signature. Compared
            // before the broadcast, and the broadcast still happens either way: a repeated value is a
            // fault to be reported, not a reason to starve the screen of the last thing we know.
            // The scan time joins the signature only when the instrument supplies one, so every other
            // instrument is judged exactly as before.
            var signature = instrumentScanTime.HasValue
                ? rawPacket + "@" + instrumentScanTime.Value.Ticks.ToString(System.Globalization.CultureInfo.InvariantCulture)
                : rawPacket;
            if (!string.Equals(signature, _lastMeasurementSignature, StringComparison.Ordinal))
            {
                _lastMeasurementSignature = signature;
                LastDistinctMeasurementUtc = DateTime.UtcNow;
            }

            Libs.Trace.Tracer.Info("[BroadcastAllMeasurements] SN={0}, {1} channels, raw packet: {2}", SN, channels.Count, rawPacket);
            // MBA-1012: the scan the BL journaled just before this broadcast; consumed, so the next
            // reading of a BL that does not journal is never marked by mistake.
            var inJournal = _scanInJournal;
            _scanInJournal = false;
            // MBA-1012: a held scan goes out on the plain broadcast now, with the stamp it was held under.
            // The feed does not send it again to a connection already open at that stamp, and the line
            // carries it (Held:"...") so a browser can tell the feed's copy from the one it has.
            long heldAt = 0;
            lock (_journalLock)
            {
                if (_lastHeldScan != null) heldAt = _lastHeldScan.HeldAt;
                _lastHeldScan = null;
            }
            var packet = new HardwarePacket(rawPacket, false)
            {
                HeldAt = heldAt,
                MeasuredAt = measuredAt,
                InJournal = inJournal,
                JournalSeq = inJournal ? System.Threading.Interlocked.Read(ref _scanJournalSeq) : 0,
                JournalSession = inJournal ? System.Threading.Volatile.Read(ref _scanJournalSession) : null,
            };
            IncomingEvents(packet);
        }

        internal void IncomingEvents(IPacket p)
        {
            var e = new Events.DeviceEventArgs(this, p);

            if (BL != null)
            {
                BL.OnEvent(e);
            }

            MainEventsBus.Fire_OnIncomingEvent(this, e);
        }

        #endregion

        #region private methods

        private void OnDisconnection()
        {
            Libs.Trace.Tracer.Info(true, $"#{SN} Disconnected");

            if (Sessions != null)
            {
                for (int i = 0; i < Sessions.Length; i++)
                {
                    Sessions[i].OnDisconnect();
                }
            }

            var bl = this.BL;
            if (bl != null)
            {
                bl.OnConnection(false);
            }

            // Comm-loss path: surface the disconnect so ServerCore can notify WS clients (MBA-485 AC5).
            // (The self-disconnect path in Disconnect() already fires this.)
            MainEventsBus?.Fire_DeviceConnection(this, new Events.DeviceConnectionEventArgs(this));
        }

        private void OnConnection()
        {
            Libs.Trace.Tracer.Info(true, $"#{SN} Connected");

            // MBA-485 AC5: arm the disconnect alert again. ServerCore reuses this instance when a
            // known SN reconnects (see AddPendingDevices - it calls InitSessions on the existing
            // host rather than creating one), so without this reset the flag stays true for the
            // life of the process and only the FIRST disconnect of a device is ever reported.
            var dropWasAlerted = DisconnectAlerted;
            DisconnectAlerted = false;

            // MBA-967: the app was told the logger dropped (ChannelDisconnected, Channel ALL), so it
            // has to be told it is back - on the bench the adapter was plugged in again, polling
            // restarted, and the app kept showing the logger as disconnected. DataRestored on ALL is
            // the pair the app closes that range with (deviceId:ALL). Only after a drop alert: the
            // first identification has nothing to restore, and a re-init (ReinitializeBL) never
            // comes through here.
            if (dropWasAlerted)
            {
                RaiseAlert("DataRestored",
                    string.Format("Logger {0} reconnected", Events.DeviceAlertEventArgs.LoggerNameToken),
                    "ALL");
            }

            // A device that reconnects has not produced data yet. Clearing this stops the watchdog
            // from firing DataTimeout off a stale pre-disconnect timestamp the moment it comes back.
            LastMeasurementUtc = null;
            DataTimedOut = false;

            // The same reasoning for the repeated-reading check, plus one of its own: the first
            // reading after a reconnect will often equal the last one before it, and that is a
            // stable temperature, not a stuck buffer.
            LastDistinctMeasurementUtc = null;
            _lastMeasurementSignature = null;

            // MBA-962: a device that has just reconnected gets its full recovery budget back. Without
            // this a device that used up its five attempts before being unplugged would come back
            // with none left, and the next power cycle would go unrecovered.
            LastRecoveryAttemptUtc = null;
            RecoveryAttempts = 0;

            var bl = this.BL;
            if (bl != null)
            {
                // MBA-967: a stopped logger stays stopped when its link comes back; only the next
                // Confirm (Status:Start -> RequestResumeScanning) sets it up and starts it again.
                // Not setting it up is not enough, though (review of #28): a stop carried out while the
                // link was down never reached the logger, and one cut off by the drop may have stopped
                // half way, so the logger can still be scanning into its own memory. The stop sequence
                // goes out again on every reconnect - SCAN 0 / LOG_CLR / *RST are harmless to a logger
                // already stopped. Still no init and no polling loop. This runs on the device tick
                // thread (DeviceTick -> InitSessions), like the stop itself; a Confirm arriving while
                // it runs re-inits, and the re-init's generation bump cuts the rest of it off.
                if (_scanStopped && bl.CanStopScanning)
                {
                    Libs.Trace.Tracer.Info("[STOP] SN={0} reconnected while its scan is stopped; sending the stop again, not setting it up until the next Confirm", SN);
                    try
                    {
                        bl.StopScanning("reconnected while its scan is stopped");
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[STOP] SN={0} sending the stop again after a reconnect threw: {1}", SN, ex.Message);
                    }
                    return;
                }
                bl.OnConnection(true);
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
            if (DeviceSettings.IdentificationType == DeviceSettings.IdentificationTypes.Modbus)
            {
                ProtocolParser.OnData(e.FloatData);

            }
            else
            {
                ProtocolParser.OnData(e.Data, e.Offset, e.Count);
            }
        }

        /// <summary>
        /// True when an identification reply names a Keysight 1000 X-Series scope. The model token is
        /// matched with spaces and hyphens stripped, because the instrument reports "EDU-X 1002A"
        /// while the datasheet, the settings and our own SN use "EDUX1002A".
        /// </summary>
        internal static bool IsKeysight1000XSeries(string identificationReply)
        {
            if (string.IsNullOrEmpty(identificationReply))
                return false;

            var normalized = identificationReply.Replace(" ", "").Replace("-", "").Replace("_", "");
            return normalized.IndexOf("EDUX1002", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        /// <summary>
        /// True when an identification reply names a Fluke 5322A electrical tester calibrator.
        /// <para>
        /// ⚠️ The model this instrument reports is a MENU SETTING, not a fixed fact. With 5320A
        /// emulation off it answers "FLUKE,5322A,&lt;serial&gt;,&lt;firmware&gt;"; with emulation on
        /// the SAME unit answers "FLUKE,5320A,...". Both spellings are matched here and normalised to
        /// one SN, because otherwise an operator flipping that menu on the front panel takes the
        /// instrument out of the server with no error anywhere.
        /// </para>
        /// </summary>
        internal static bool IsFluke5322a(string identificationReply)
        {
            if (string.IsNullOrEmpty(identificationReply))
                return false;

            if (identificationReply.IndexOf("FLUKE", StringComparison.OrdinalIgnoreCase) < 0)
                return false;

            return identificationReply.IndexOf("5322A", StringComparison.OrdinalIgnoreCase) >= 0
                || identificationReply.IndexOf("5320A", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        /// <summary>
        /// MBA-1127: the Agilent/HP 34401A multimeter. Verified reply (21-479, 2026-07-16):
        /// "HEWLETT-PACKARD,34401A,0,10-5-2". The vendor may also read "Agilent" (accepted, never seen on a
        /// unit). Both halves are required: the generic "HEWLETT" branch below gives every other HP
        /// instrument (34970A, 3458A, ...) the SN "HEWLETT-PACKARD", which no BL core claims, so an unknown
        /// HP instrument is no longer driven with multimeter commands. The rule lives in ComLayer, because
        /// port discovery needs it too (MBA-1149).
        /// </summary>
        internal static bool IsHp34401a(string identificationReply)
        {
            return ComLayer.TransportDiscovery.IsHp34401aReply(identificationReply);
        }

        /*  MBA-1149: a 34401A's *IDN? always says serial 0; its unit serial is in the calibration message. After its
            first *IDN? reply the host asks CAL:STR? (twice at most, see below) and takes the SN from that reply ("34401A_MY41052233", or the
            model-only "34401A"). Further *IDN? replies are ignored meanwhile.

            The device tick sends *IDN? to a pending device every ServerTimerInterval (500 ms), and the 34401A answers
            a query about 0.5 s later over RS-232 - a new command before the answer is read cancels it (bench,
            2026-12-31: eight *IDN? in 3 s got one reply, and the next *IDN? cancelled the CAL:STR? answer). So while
            the answer is awaited the tick sends nothing (HoldIdentificationQuery); with no answer within
            Hp34401aCalibrationMessageTimeout the query is sent again, up to Hp34401aCalibrationMessageAttempts in all
            (review of #190: one lost answer must not leave a unit model-only for its whole link, and the same meter
            must not come back under another SN after a replug); only then is it identified by its model only. */
        private readonly object _calibrationMessageLock = new object();
        // review of #190, round 3: the *IDN? reply only marks the query due; the device tick sends it in place of its
        // next *IDN?, so the two never cross (sent from the receive thread, a tick's *IDN? could cancel its answer)
        private bool _calibrationMessageDue;
        private DateTime? _calibrationMessageAskedUtc;
        private int _calibrationMessageAttempts;
        internal static readonly TimeSpan Hp34401aCalibrationMessageTimeout = TimeSpan.FromSeconds(3);
        internal const int Hp34401aCalibrationMessageAttempts = 2;

        /// <summary>Clock for the CAL:STR? timeout; replaceable in tests.</summary>
        internal Func<DateTime> UtcNow = () => DateTime.UtcNow;

        private bool CalibrationMessageAsked
        {
            get { lock (_calibrationMessageLock) { return _calibrationMessageAskedUtc.HasValue; } }
        }

        /// <summary>
        /// MBA-1149: a 34401A *IDN? reply - the first one makes CAL:STR? due; the device tick sends it
        /// (<see cref="HoldIdentificationQuery"/>), and the SN waits for its answer.
        /// </summary>
        private void OnHp34401aIdentification()
        {
            lock (_calibrationMessageLock)
            {
                if (_calibrationMessageAskedUtc.HasValue)
                    return;
                _calibrationMessageDue = true;
            }
        }

        /// <summary>
        /// MBA-1149 (review of #190, round 3): true while a 34401A's CAL:STR? is due or its answer awaited, so the pending
        /// device's silence check does not drop it mid-wait. Read-only.
        /// </summary>
        public bool AwaitingCalibrationMessage
        {
            get { lock (_calibrationMessageLock) { return SN == null && (_calibrationMessageDue || _calibrationMessageAskedUtc.HasValue); } }
        }

        /// <summary>
        /// MBA-1149: called by the device tick before it sends a pending device its identification query; true when it
        /// must not send it. For a 34401A whose CAL:STR? is due, the query is sent here instead of the *IDN?; while its
        /// answer is awaited nothing is sent, since another *IDN? would cancel it. When the answer is overdue the query is
        /// sent again (up to <see cref="Hp34401aCalibrationMessageAttempts"/> in all); after the last one the meter is
        /// identified by model only ("34401A") here, and the next tick promotes it.
        /// </summary>
        public bool HoldIdentificationQuery()
        {
            var ask = false;
            lock (_calibrationMessageLock)
            {
                if (SN != null)
                    return false;
                if (_calibrationMessageDue && !_calibrationMessageAskedUtc.HasValue)
                {
                    _calibrationMessageDue = false;
                    _calibrationMessageAttempts = 1;
                    _calibrationMessageAskedUtc = UtcNow();
                    ask = true;
                }
                else if (!_calibrationMessageAskedUtc.HasValue)
                    return false;
                else if (UtcNow() - _calibrationMessageAskedUtc.Value < Hp34401aCalibrationMessageTimeout)
                    return true;
                else if (_calibrationMessageAttempts < Hp34401aCalibrationMessageAttempts)
                {
                    _calibrationMessageAttempts++;
                    _calibrationMessageAskedUtc = UtcNow();
                    ask = true;
                    Libs.Trace.Tracer.Info("[34401A] No reply to {0} yet - asking again.",
                        ComLayer.TransportDiscovery.Hp34401aCalibrationMessageQuery);
                }
                else
                {
                    SN = DeviceUnitSn.Hp34401aModel;
                    IdentificationDate = DateTime.Now;
                }
            }
            if (ask)
            {
                // bench, round 3: two *IDN? 30 ms apart (the Start's pass and the tick) leave a stray character in the
                // meter's input, so the next command is dropped as -101 "Invalid character" - that was the first CAL:STR?.
                // *CLS takes that hit instead (and clears the error queue; the BL's init sends it anyway).
                SendPacket(Common.HydraProtocolHelper.buildClearBuffer());
                SendPacket(Common.HydraProtocolHelper.Build_Hp34401a_CalibrationMessageQuery());
                return true;
            }
            Libs.Trace.Tracer.Info("[34401A] No reply to {0} - identified by model only.",
                ComLayer.TransportDiscovery.Hp34401aCalibrationMessageQuery);
            return true;
        }

        /// <summary>
        /// True when an identification reply names a Meatest M-142 calibrator, whose <c>*IDN?</c>
        /// answers "MEATEST,M-142,&lt;serial&gt;,&lt;firmware&gt;".
        /// <para>
        /// Both halves are required. The model number alone is matched with spaces and hyphens
        /// stripped (the instrument writes "M-142", the settings and our SN use the same spelling but
        /// a reply could reasonably print "M 142"), and the vendor name keeps that loose model match
        /// from claiming an unrelated instrument whose reply happens to contain those digits.
        /// </para>
        /// </summary>
        internal static bool IsMeatestM142(string identificationReply)
        {
            if (string.IsNullOrEmpty(identificationReply))
                return false;

            if (identificationReply.IndexOf("MEATEST", StringComparison.OrdinalIgnoreCase) < 0)
                return false;

            var normalized = identificationReply.Replace(" ", "").Replace("-", "").Replace("_", "");
            return normalized.IndexOf("M142", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        /// <summary>
        /// True when an identification reply names a GW Instek DAQ-9600 (MBA-1058). Verified live 2026-11-26:
        /// <c>*IDN?</c> answers "GWInstek,DAQ-9600,GEY150853,M1.07_S1.02".
        /// <para>
        /// Vendor and model are both required, matched case-insensitively with spaces, hyphens and underscores
        /// removed, so "GW-INSTEK" or "DAQ 9600" also match. With SCPI ID set to "User" in the instrument's
        /// Interface menu it answers a user-defined name instead and is not recognised - set it back to Normal.
        /// </para>
        /// </summary>
        internal static bool IsGwInstekDaq9600(string identificationReply)
        {
            if (string.IsNullOrEmpty(identificationReply))
                return false;

            var normalized = identificationReply.Replace(" ", "").Replace("-", "").Replace("_", "");
            return normalized.IndexOf("INSTEK", StringComparison.OrdinalIgnoreCase) >= 0
                && normalized.IndexOf("DAQ9600", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        /// <summary>
        /// The SN of a DAQ-9600: "DAQ-9600_" + the serial from its <c>*IDN?</c> reply ("DAQ-9600_GEY150853"), or plain
        /// "DAQ-9600" when the reply carries none. BaseBLCore keeps one BL per SN, and the lab has several units
        /// (31-80, 31-81, 31-83): with one SN for all, two on a station would share one BL - one scan, one polling
        /// loop that each unit's init would stop (PR #76 review). The token "DAQ-9600" is still what the BL core and
        /// HardwareBL_Settings.ResolveFamilyBySN match on. Only letters and digits of the serial are kept, so the SN
        /// cannot carry a comma into the E,SN,... packet or the WebSocket line.
        /// </summary>
        internal static string Daq9600Sn(string identificationReply)
        {
            var parts = (identificationReply ?? "").Split(',');
            var serial = parts.Length > 2
                ? new string(System.Linq.Enumerable.ToArray(System.Linq.Enumerable.Where(parts[2], char.IsLetterOrDigit)))
                : "";
            return serial.Length > 0 ? "DAQ-9600_" + serial : "DAQ-9600";
        }

        private void handlePacket(object o, Common.PacketEventArgs e)
        {

            Libs.Trace.Tracer.Info("PACKET <RX> " + e.P.ToString());
            var res = e.P.ToString();

            if (SN == null)
            {
                if (DeviceSettings.IdentificationType == DeviceSettings.IdentificationTypes.Modbus)
                {
                    SN = "Optidew";
                }
                else if (AwaitingCalibrationMessage)
                {
                    /*  MBA-1149: a known 34401A - only its CAL:STR? answer names it, and no other branch may set its SN.
                        Ahead of the model branches, so a serial that happens to hold a model token is not read as one.
                        The answer is a quoted string, which no *IDN? reply is; it is taken from the first quote anywhere on
                        the line (review of #190, round 4): the parser splits on CRLF only, so the part of an *IDN? reply
                        cut off when *CLS arrived is glued in front of it ("HEWLETT-PACKARD,34401A,0,1\"MY41052233\"").
                        Any other line - a late or cut *IDN? reply - is ignored.
                        Review of #190, round 5: the LAST complete quoted string is the answer. A first answer that came
                        late and was cut by the second ask's *CLS sits in front of it ("\"MY4\"MY41052233\""); from the
                        first quote that whole line read as no serial, and the good answer was lost. A line with a single
                        quote (a cut answer alone) is ignored too: the retry or the timeout decides. */
                    var end = res.LastIndexOf('"');
                    var start = end > 0 ? res.LastIndexOf('"', end - 1) : -1;
                    if (CalibrationMessageAsked && start >= 0)
                    {
                        var answer = res.Substring(start, end - start + 1);
                        lock (_calibrationMessageLock)
                        {
                            if (SN == null) SN = DeviceUnitSn.Hp34401aSn(answer); // unless the timeout took it model-only
                        }
                        Libs.Trace.Tracer.Info("[34401A] Calibration message {0} - SN {1}.", answer.Trim(), SN);
                    }
                }
                else if (res.IndexOf("5522A", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    // Fluke 5522A calibrator. Verified live 2026-09-03: *IDN? answers
                    // "FLUKE,5522A,1972905,1.1+1.3+1.8".
                    // Placed before the vendor-level "FLUKE" branch below, which takes the first 11
                    // characters - that rule exists for the Hydra loggers ("FLUKE,2625A") and giving
                    // the calibrator its own model SN keeps the two families cleanly apart.
                    SN = "5522A";
                }
                else if (IsFluke5322a(res))
                {
                    // Fluke 5322A electrical tester calibrator. NOT yet verified live; per the
                    // Operators Manual *IDN? answers "FLUKE,5322A,<serial>,<firmware>", or
                    // "FLUKE,5320A,..." when 5320A emulation is switched on - both are normalised to
                    // this one SN so a front-panel menu cannot silently unclaim the instrument.
                    // Placed before the vendor-level "FLUKE" branch below for the same reason the
                    // 5522A branch is: that branch takes the first 11 characters, a rule that exists
                    // for the Hydra loggers ("FLUKE,2625A").
                    SN = "5322A";
                }
                else if (res.Contains("FLUKE"))
                {
                    // MBA-1129: model + unit serial ("FLUKE,2625A_0021337"), so two Hydras of one model are two
                    // devices; a unit that reports serial 0 keeps the model-only SN it always had ("FLUKE,2625A").
                    var fluke = res.Substring(res.IndexOf("FLUKE", StringComparison.Ordinal));
                    SN = DeviceUnitSn.FlukeSn(fluke)
                         ?? (fluke.Length >= 11 ? fluke.Substring(0, 11) : fluke.Trim());
                }
                else if (res.IndexOf("53181A", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    // HP 53181A counter. Verified live 2026-09-02: *IDN? answers
                    // "HEWLETT-PACKARD,53181A,0,3703".
                    // ⚠️ This branch MUST come before the "HEWLETT" one below: that branch takes the
                    // first 15 characters, which is "HEWLETT-PACKARD" for every HP instrument.
                    // Sharing an SN would collide in BaseBLCore's per-SN dictionary.
                    SN = "53181A";
                }
                else if (IsHp34401a(res))
                {
                    // MBA-1127: the multimeter is claimed by its model (Agilent34401aBLCore token "34401A"),
                    // so any other HP instrument falls to the branch below and is claimed by nothing.
                    // Must stay above "HEWLETT". MBA-1149: the SN waits for its CAL:STR? answer (the unit serial).
                    OnHp34401aIdentification();
                }
                else if (res.Contains("HEWLETT"))
                {
                    SN = res.Substring(0, 15);
                }
                else if (res.Contains("TAU"))
                {
                    SN = res.Substring(0, 32);
                }
                else if (res.Contains("TTI"))
                {
                    SN = res.Substring(0, 6);
                }
                else if (IsGwInstekDaq9600(res))
                {
                    // GW Instek DAQ-9600 (MBA-1058), verified live 2026-11-26. MUST come before the vendor-wide
                    // "Instek" branch below: that one hands the instrument to InstekBLCore, a BL that was never
                    // finished and whose READ? never returns. The serial is part of the SN (Daq9600Sn).
                    SN = Daq9600Sn(res);
                }
                else if (res.Contains("Instek"))
                {
                    SN = "Instek";
                }
                else if (IsMeatestM142(res))
                {
                    // Meatest M-142 multifunction calibrator. NOT yet verified live; per the manual
                    // *IDN? answers "MEATEST,M-142,412341,4.6". Matched on vendor + model so a
                    // Meatest M-140 or M-143 on the same bus is not claimed by this BL.
                    SN = "M-142";
                }
                else if (res.IndexOf("PRODIGIT_3111", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    // PRODIGIT 3111 DC electronic load over RS-232. Verified live 2026-09-02: *IDN?
                    // answers the bare model token "PRODIGIT_3111" - no vendor, serial or firmware
                    // fields, unlike every other instrument here.
                    SN = "PRODIGIT_3111";
                }
                else if (res.IndexOf("CNT-90", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    // Pendulum CNT-90 counter. Verified live 2026-09-01: *IDN? answers
                    // "PENDULUM, CNT-90, 938636, V1.14 28 Jun 2006". Matched on the model, since the
                    // same vendor also ships the CNT-91 with a different BL.
                    SN = "CNT-90";
                }
                else if (res.IndexOf("SDG6052X", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    // Siglent SDG6052X generator. Verified live 2026-09-01: *IDN? answers
                    // "Siglent Technologies,SDG6052X,SDG6XEBD4R0879,6.01.01.35R5B1".
                    SN = "SDG6052X";
                }
                else if (IsKeysight1000XSeries(res))
                {
                    // Keysight InfiniiVision EDUX1002A oscilloscope. Verified live 2026-09-01: *IDN?
                    // answers "KEYSIGHT TECHNOLOGIES,EDU-X 1002A,CN59280205,01.10.2018012838" - the
                    // model is spelled "EDU-X 1002A", with a hyphen and a space, NOT "EDUX1002A" as the
                    // datasheet's model number suggests. Matched on the model rather than the vendor,
                    // which is shared with every other Keysight instrument, and normalised so both
                    // spellings identify the device. SN is the canonical form the BLCore matches.
                    SN = "EDUX1002A";
                }
                else if (res.IndexOf("DATRON", StringComparison.OrdinalIgnoreCase) >= 0
                      || res.IndexOf("WAVETEK", StringComparison.OrdinalIgnoreCase) >= 0
                      || res.Contains("9100"))
                {
                    // Datron/Wavetek 9100 calibrator (GPIB). Exact *IDN? text to be confirmed
                    // against the programming manual; matched on the model/vendor token for now.
                    SN = "Datron9100";
                }
                IdentificationDate = DateTime.Now;
            }

            // NOTE: Raw E, scan packets are NOT broadcast here to avoid duplicates.
            // The BL layer (Hydra2DeviceBL.HandleLogData) reads log entries and
            // calls BroadcastAllMeasurements() which is the single broadcast path.

            if (PacketReceived != null)
            {
                PacketReceived(this, e);
            }

            #region Sessions
            if (Sessions != null)
            {
                for (int i = 0; i < Sessions.Length; i++)
                {
                    try
                    {
                        Sessions[i].HandlePacket(e.P as HardwarePacket);
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[Session] HandlePacket error in session {0}: {1}", i, ex.Message);
                    }
                }
            }
            #endregion
        }

        public void Dispose()
        {
            Disconnect();
        }

        #endregion
    }
}
