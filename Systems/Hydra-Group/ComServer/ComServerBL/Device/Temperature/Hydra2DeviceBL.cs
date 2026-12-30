using Maba.VCT.Common;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.CommServer.BL.HydraDevices.Device.Calculations;
using Maba.VCT.CommServer.BL.HydraDevices.BLCore;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Events;
using System;
using System.Collections.Generic;
using System.Linq;

namespace Maba.VCT.CommServer.BL.HydraDevices.Device
{
    class Hydra2DeviceBL : CommonBL.BaseBLDevice
    {
        #region CONSTANTS

        /// <summary>MBA-1012 PR 4: reads back the scans stored in the logger before the init resets it.</summary>
        public const int STATE_MACHINE__ReadBack = 0;
        public const int STATE_MACHINE__InitSystem = 1;
        public const int STATE_MACHINE__Date_Sync = 2;
        public const int STATE_MACHINE__Rate = 3;
        public const int STATE_MACHINE__InitChannels = 4;
        public const int STATE_MACHINE__Logs = 5;
        public const int STATE_MACHINE__Stop = 6;

        /// <summary>
        /// What the Hydra reports for an open input: 9.00E+9. It is the instrument's way of saying
        /// "no sensor on this channel", not a temperature, and it arrives looking like any other
        /// reading — which is why a lost thermocouple used to cost points off a calibration in
        /// complete silence (MBA-962, disconnect type 3).
        /// </summary>
        public const double DISCONNECTED_CHANNEL_READING = 9000000000;

        /// <summary>This BL's key in <see cref="HardwareBL_Settings"/> - it must match the name used by
        /// that class's family list, since that is how the operator's configuration is routed here.</summary>
        public const string SETTINGS_FAMILY = "Hydra2";

        public override string SettingsFamily => SETTINGS_FAMILY;



        public CommonBL.SingleState StateMachine_ReadBack { get; private set; }
        public CommonBL.SingleState StateMachine_InitSystem { get; private set; }
        public CommonBL.SingleState StateMachine_DateSync { get; private set; }
        public CommonBL.SingleState StateMachine_Rate { get; private set; }
        public CommonBL.SingleState StateMachine_InitChannles { get; private set; }
        public CommonBL.SingleState StateMachine_Logs { get; private set; }
        public CommonBL.SingleState StateMachine_Stop { get; private set; }
        //public CommonBL.SingleState StateMachine_Format { get; private set; }

        #endregion

        #region properties

        //public DeviceMetadata Metadata { get; private set; }
        private List<LogsResponse> responses = new List<LogsResponse>();
        HydraCalculations HC;
        private HardwareBL_Settings settings;
        private int _initChannelsPending = 0;
        private int _pendingLogEntries = 0;
        private readonly object _logLock = new object();

        /// <summary>The log entries of the batch being read, broadcast together once the last arrives.</summary>
        private readonly List<LogsResponse> _pendingEntries = new List<LogsResponse>();

        /// <summary>
        /// MBA-967: which polling loop is the live one. Every init starts a new loop
        /// (LOG_CLR -> SCAN -> LOG_COUNT? ...), and a re-init drops only the request in flight - a
        /// loop that is sleeping through its 28 s wait wakes up afterwards and carries on beside the
        /// new one. Nofar's logs show the LOG_COUNT? rate climbing from 2 to 7 per 30 s scan as
        /// app-driven re-inits piled up, and at three or more loops one loop's LOG_CLR landed between
        /// another's LOG_COUNT? and LOGGED?: the logger answered "!>" and the scan was gone - 1,291
        /// scans across 14-30 Sep, cured only by restarting the software. Each loop now carries the
        /// generation it was started with, and stops at its next step once a newer one exists.
        /// </summary>
        private int _pollGeneration;

        /// <summary>
        /// MBA-967: the logger scan time of the newest entry sent, so a scan read a second time is not
        /// sent again. Every entry of a batch is broadcast, and the batch is cleared from the logger
        /// only afterwards; when that LOG_CLR fails the entries stay in the buffer, and the next poll
        /// reads them all again together with the new one. Without this, each failed clear re-sent a
        /// growing run of old points, with times running backwards in the app.
        /// <para>
        /// Reset by every init: <c>TIME</c> sets the logger's clock back to the start of the minute, so
        /// the first scans after a re-init can carry earlier times than the last one sent before it.
        /// </para>
        /// </summary>
        private DateTime? _lastBroadcastScanTime;

        /// <summary>
        /// MBA-967: how far the logger's clock is behind the PC's (PC minus logger). Null until it has
        /// been read, and then readings go out with the send time, as they always did.
        /// <para>
        /// It is never zero, because the logger cannot be set to the second: <c>TIME</c> takes hours
        /// and minutes only and sets the seconds to 00 (2620A/2625A manual, Table 4-8). So every
        /// init leaves the logger behind by however far into the minute it ran - 58 s after the
        /// 19:42:57 re-init on 2026-09-29. <c>TIME_DATE?</c> does return seconds, so the difference
        /// is measured instead of set.
        /// </para>
        /// </summary>
        private TimeSpan? _loggerClockOffset;

        /// <summary>When the logger's clock was last read (UTC), successfully or not.</summary>
        private DateTime? _loggerClockReadUtc;

        /// <summary>
        /// MBA-967: whether that last read gave a usable clock. A failed one is retried at the next poll
        /// rather than in <see cref="LoggerClockRefreshInterval"/>: until it succeeds every reading goes
        /// out with the send time, up to half a minute late. On the bench on 2026-10-06 one garbled reply
        /// left a run on the send time for ten minutes.
        /// </summary>
        private bool _loggerClockReadSucceeded;

        /// <summary>How often the offset is re-read during a run, so a drifting logger clock cannot accumulate.</summary>
        internal static readonly TimeSpan LoggerClockRefreshInterval = TimeSpan.FromMinutes(10);

        /// <summary>
        /// A re-read offset replaces the current one only when it differs by more than this. The logger
        /// reports whole seconds, so two readings of the same clock differ by up to a second on their
        /// own; adopting each one would shift every later reading by a second and put back the very
        /// 29/31 s unevenness the offset exists to remove. Real drift passes this within a refresh or two.
        /// </summary>
        internal static readonly TimeSpan LoggerClockDriftTolerance = TimeSpan.FromSeconds(1.5);

        /// <summary>
        /// Channels currently reporting an open input, so the alert fires on the transition rather
        /// than on every scan. A logger scanning at the usual rate would otherwise emit an alert per
        /// channel every couple of seconds for as long as the sensor stays out, and the operator
        /// would learn to ignore the whole alert area.
        /// <para>
        /// MBA-967 (review of #30): it is what the app has been told is down, so it outlives a re-init
        /// (every Confirm, every USB reconnect, every power-cycle recovery) - see
        /// <see cref="ForgetChannelsNoLongerScanned"/>. It also outlives the link: the BL is kept per
        /// serial (<c>BaseBLCore._blBySN</c>) and ServerCore reuses the host when a known serial is found
        /// again, so a reconnect reaches this same object. Locked: the tick thread re-inits while a
        /// log reply may be broadcasting a scan.
        /// </para>
        /// </summary>
        private readonly HashSet<int> _disconnectedChannels = new HashSet<int>();

        /*  MBA-1007: loading the certificate of a sensor the app associates mid-run, without a re-init.
            Every init loads them all before the first scan; these cover what happens between inits.

            - A missing certificate is loaded in the background, never on the poll thread (review of #41):
              a load is two queries of up to 30 s each, and a poll stalled that long lets the 60 s data
              watchdog reset a working logger. Until it arrives, that sensor's channels are not sent.
            - "No certificate on file" is an answer (CalibrationRepository.IsKnownToHaveNoCorrections) and is
              not asked again until the next init. A failed read is not an answer: it is retried, at most
              every CertificateRetryInterval. Before, a single timeout during Confirm dropped that sensor's
              channels for the whole run.
            - Loads are serialised (_certificateLoadLock), so an init and a background load never fetch the
              same certificate at once.
            - Each sensor's channels held back are logged once per init, not per channel per scan - three
              channels at a 2 s rate were about 130,000 identical lines a day.
            - MBA-1008: the operator is told too, with a CorrectionUnavailable alert per held-back channel,
              only once the reason is settled (the database answered "none", or a read failed); a load still
              running is not alerted, it usually succeeds. Once per sensor and reason (review of #42): a failed
              read that turns into "none on file" is alerted again, since it asks the operator for something
              else. Kept across re-inits - recovery and reconnects re-init without the operator, and each
              used to repeat the toasts - and cleared by an association, which the app sends on every
              Confirm and whenever its graph loads, so a reloaded page is told again. Also cleared when the
              sensor's certificate loads (background load or init): its readings flow again, so holding them
              back later is news.

            Guarded by _certificateLock; nothing marks a sensor before its load has been attempted, so a scan
            racing a re-init cannot find a sensor "looked up" that was never loaded.  */
        private readonly object _certificateLock = new object();
        private readonly object _certificateLoadLock = new object();
        private readonly HashSet<string> _certificatesLoading = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, DateTime> _certificateRetryUtc = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> _certificatesReported = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        /// <summary>Per sensor, the reason last alerted: true for "none on file", false for a failed read.</summary>
        private readonly Dictionary<string, bool> _certificatesAlerted = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

        /// <summary>How soon a certificate whose load failed is tried again.</summary>
        internal static readonly TimeSpan CertificateRetryInterval = TimeSpan.FromSeconds(30);
        #endregion

        #region ctor

        public Hydra2DeviceBL(Hydra2BLCore parent) : base(parent)
        {
            HC = new HydraCalculations(new ComServerBL.Hydra2.DAL.Calibration.CalibrationRepository());
            settings = parent.DeviceSettings;
            // MBA-1129: listens to its unit's setup - the family block until the unit gets its own copy
            settings.UnitConfigCreated += OnUnitConfigCreated;
            FollowChannelMasters();
        }

        /// <summary>
        /// MBA-1129: the setup this unit runs - its own copy once a second unit of the model was configured on this
        /// station, else the family block (HardwareBL_Settings.ConfigFor). Read once per method or scan.
        /// </summary>
        private HardwareBL_DeviceType Cfg => settings.ConfigFor(SETTINGS_FAMILY, UnitSn);

        private readonly object _mastersSourceLock = new object();
        private HardwareBL_DeviceType _mastersSource;

        /// <summary>MBA-1129: moves the ChannelMastersChanged subscription to the setup the unit runs now.</summary>
        private void FollowChannelMasters()
        {
            var target = Cfg;
            if (target == null) return;
            lock (_mastersSourceLock)
            {
                if (ReferenceEquals(_mastersSource, target)) return;
                if (_mastersSource != null) _mastersSource.ChannelMastersChanged -= OnChannelMastersChanged;
                target.ChannelMastersChanged += OnChannelMastersChanged;
                _mastersSource = target;
            }
        }

        private void OnUnitConfigCreated(string family, string deviceSn, HardwareBL_DeviceType copy)
        {
            if (string.Equals(family, SETTINGS_FAMILY, StringComparison.OrdinalIgnoreCase)
                && string.Equals(deviceSn, UnitSn, StringComparison.OrdinalIgnoreCase))
                FollowChannelMasters();
        }

        #endregion

        #region overridden from CommonBL.BaseBLDevice

        /// <summary>
        /// A communication interruption leaves the same log entry being read again: on a station,
        /// <c>1,20.9917353964817</c> was re-broadcast unchanged every 34 seconds while the watchdog
        /// counted it as a healthy device.
        /// <para>
        /// This used to say that a Hydra never returns the same number twice, so an identical reading
        /// had to be a re-read. That is false (MBA-967): the logger reports to 0.1 °C, and a settled
        /// bath gives identical scans for minutes. Judged on values alone, a stable overnight run was
        /// declared stalled three times and reset each time. Every reading therefore carries the
        /// logger's own scan time into the comparison - see <see cref="BroadcastEntry"/>. A re-read
        /// entry is not sent again at all now (its scan time is not newer than the last one sent), so
        /// a logger stuck on one entry goes silent and the data watchdog, not this check, reports it.
        /// </para>
        /// </summary>
        protected override bool DetectsStaleData { get { return true; } }

        protected override CommonBL.SingleState[] OnCreateStates()
        {
            // Also the re-init entry point (HardwareDeviceHost.ReinitializeBL after a power cycle, a
            // Confirm, a reconnect). The disconnected channels are deliberately NOT forgotten here
            // (MBA-967, review of #30): they are what the app was told is down, and it keeps each one
            // shaded until a DataRestored on that channel. Clearing them on every re-init meant a
            // sensor plugged back in meanwhile never announced its return - its first good scan found
            // nothing to restore - and one still out was announced down again after every reconnect.
            // Kept, the first scan after the init decides, channel by channel, as it does after a
            // power cycle: still open, nothing is sent; reading again, one DataRestored. Only a channel
            // the new configuration no longer scans is settled here, after the held configuration is
            // applied below, since it will never be read again.

            // The init sets the logger's clock again, so the old offset no longer describes it, and a
            // batch interrupted by the reset is never going to finish.
            _loggerClockOffset = null;
            _loggerClockReadUtc = null;
            _loggerClockReadSucceeded = false;
            _lastBroadcastScanTime = null;
            lock (_logLock)
            {
                _pendingLogEntries = 0;
                _pendingEntries.Clear();
            }
            System.Threading.Interlocked.Increment(ref _pollGeneration);

            // Says "a Hydra 2625A is the thing being driven here", so the operator's channel list can
            // be routed to this family even when the logger's MABA id is not in the settings file's
            // Masters list - which is the normal case on any station but the one the file was
            // written for. See HardwareBL_Settings.ApplyWebSocketConfig.
            // MBA-1129: and which unit, so two units of the model can each keep their own setup.
            HardwareBL_Settings.RegisterActiveUnit(SETTINGS_FAMILY, UnitSn);

            // MBA-967: on the operator's first Confirm the channel list arrives before this BL exists,
            // and is held. Applying it here, before the InitChannels state reads settings, is what makes
            // the first init scan the operator's channels instead of the settings file's.
            var held = settings.ApplyPendingWebSocketConfig(SETTINGS_FAMILY, UnitSn, DateTime.UtcNow, out var ambiguous);
            FollowChannelMasters();
            if (held != null)
            {
                Libs.Trace.Tracer.Info("[WS->HW] Applied the configuration received before the logger was identified: {0}", held);
            }
            else if (ambiguous != null)
            {
                // Identification gives the serial number, not the MABA id, so there is no telling which
                // of these is this logger's. The next Confirm reaches it through the live path.
                Libs.Trace.Tracer.Info("[WS->HW] Configurations for loggers {0} were held before any logger was identified; " +
                                       "cannot tell which is this one, so none was applied and all were dropped. " +
                                       "Using the current settings until the next Confirm.", ambiguous);
            }

            ForgetChannelsNoLongerScanned();

            // MBA-1007: the operator's sensors as well as the file's master - the readings are
            // compensated with the sensor associated with each channel.
            var cfg = Cfg;
            var certificates = (cfg.Masters ?? new List<string>())
                .Concat((cfg.ChannelMasters ?? ChannelMasterMap.Empty).AllMasters())
                .Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            lock (_certificateLock)
            {
                _certificateRetryUtc.Clear();
                _certificatesReported.Clear();
                // _certificatesAlerted is kept: a re-init alone does not change what the operator was told
            }
            lock (_certificateLoadLock)
            {
                HC.Init(certificates).GetAwaiter().GetResult();
            }
            lock (_certificateLock)
            {
                // ...but a certificate that loaded did: its channels flow again, and holding them back later is news
                foreach (var sensor in certificates.Where(HC.HasCorrectionValues))
                {
                    _certificatesAlerted.Remove(sensor);
                }
            }

            // MBA-1012: the new clock epoch and configuration are journaled just before *RST
            // (StartJournalEpoch), not here: the scans still stored in the logger are read back first
            // (StateWork__ReadBack), and they belong to the configuration and clock they were recorded
            // under. When VCT starts, HW_Device is also still null here, so nothing was journaled then.
            _initCertificates = certificates;
            // A read-back of the init this one replaces is retired with it; the watchdog judges again.
            HW_Device?.EndReadBack();

            if (this.StateMachine_ReadBack == null)
            {
                this.StateMachine_ReadBack = new CommonBL.SingleState(STATE_MACHINE__ReadBack, "Read back")
                {
                    Action_DoWork = StateWork__ReadBack,
                    DefaultTimeOut = ReadBackTimeout
                };
            }

            if (this.StateMachine_InitSystem == null)
            {
                this.StateMachine_InitSystem = new CommonBL.SingleState(STATE_MACHINE__InitSystem, "Init System")
                {
                    Action_DoWork = StateWork__InitSystem
                };
            }

            if (this.StateMachine_DateSync == null)
            {
                this.StateMachine_DateSync = new CommonBL.SingleState(STATE_MACHINE__Date_Sync, "Date Sync")
                {
                    Action_DoWork = StateWork__Date_Sync
                };
            }

            if (this.StateMachine_Rate == null)
            {
                this.StateMachine_Rate = new CommonBL.SingleState(STATE_MACHINE__Rate, "Rate")
                {
                    Action_DoWork = StateWork__Rate
                };
            }

            if (this.StateMachine_InitChannles == null)
            {
                this.StateMachine_InitChannles = new CommonBL.SingleState(STATE_MACHINE__InitChannels, "InitChannels")
                {
                    Action_DoWork = StateWork__Init_Channels,
                    DefaultTimeOut = TimeSpan.FromSeconds(60)
                };
            }

            if (this.StateMachine_Logs == null)
            {
                this.StateMachine_Logs = new CommonBL.SingleState(STATE_MACHINE__Logs, "Logs")
                {
                    Action_DoWork = StateWork__Logs
                };
            }


            this.StateMachine_ReadBack.IsActive = true;
            this.StateMachine_InitSystem.IsActive = true;
            this.StateMachine_DateSync.IsActive = true;
            this.StateMachine_Rate.IsActive = true;
            this.StateMachine_InitChannles.IsActive = true;
            this.StateMachine_Logs.IsActive = true;
            //this.StateMachine_Stop.IsActive = false;

            var states = new CommonBL.SingleState[]
            {
                this.StateMachine_ReadBack,
                this.StateMachine_InitSystem,
                this.StateMachine_DateSync,
                this.StateMachine_Rate,
                this.StateMachine_InitChannles,
                this.StateMachine_Logs,
                //this.StateMachine_Stop,
            };

            return states.OrderBy(s => s.State).ToArray();
        }

        protected override bool OnStepStart(DeviceSteps step)
        {
            switch (step)
            {
                case DeviceSteps.Start:
                    return true;
                case DeviceSteps.Routine:
                    #region Start Step
                    //moving on from Start step is OK for online device only.
                    //if (this.Metadata != null && this.Metadata.DeviceType != null && this.Metadata.DeviceType.OnlineDevice)
                    //{
                    //    //prepare to routine
                    //    this.StateMachine_IrrigatingValves.IsActive = false;
                    //    this.StateMachine_ReadIO.IsActive = true;

                    //    this.StateMachine_Read_Memory.IsActive = false;
                    //    this.StateMachine_WriteMemory.IsActive = false;
                    return false;
                //}
                #endregion
                //break;
                case DeviceSteps.Close:
                    return true;
            }

            return false;
        }

        public override void OnEvent(DeviceEventArgs e)
        {
            // Receving Web Socket data
            base.OnEvent(e);

        }
        #endregion

        #region private methods :: StateMachines

        #region Init system

        // MBA-967: every setup step waits for the logger's reply before the next command goes out
        // (Wait4Work, moved on by AdvanceWhenAnswered). Each step used to return Skip2NextStep straight
        // after queuing its command, so the 500 ms device timer was all that kept two commands apart.
        // A request is queued on a pool thread, so when the pool is busy - the 30 s instrument rediscovery
        // on 2026-10-06 - a command is queued late and goes out in the same tick as the next one:
        // PRINT_TYPE + DATE, PRINT + TIME and TIME_DATE? + RATE 0 went out 1-2 ms apart. RATE 0 landed
        // while the logger was still answering TIME_DATE?, the reply came back as '11,5,0,10,6,26?>',
        // and the run fell back to send-time stamps.
        private CommonBL.SingleState.StepWorkResponses StateWork__InitSystem(CommonBL.SingleState singleState)
        {
            var req = new InitSystemRequest();

            switch (singleState.CurrentStep)
            {
                case 0:
                    StartJournalEpoch();
                    req.Packet = Common.HydraProtocolHelper.Build_ResetPacket(true);
                    HW_Device.Reset(req, AdvanceWhenAnswered(singleState, "*RST"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                case 1:
                    req.Packet = Common.HydraProtocolHelper.Build_SetFormatPacket();
                    HW_Device.Format(req, AdvanceWhenAnswered(singleState, "FORMAT"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                case 2:
                    req.Packet = Common.HydraProtocolHelper.Build_PrintTypePacket();
                    HW_Device.PrintType(req, AdvanceWhenAnswered(singleState, "PRINT_TYPE"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                case 3:
                    req.Packet = Common.HydraProtocolHelper.Build_PrintPacket();
                    HW_Device.Print(req, AdvanceWhenAnswered(singleState, "PRINT"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
            }
            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        /// <summary>
        /// MBA-967: the reply callback for one setup command. It moves the state on from the step that
        /// sent the command, once, when the logger answers.
        /// <para>
        /// A failed or expired reply moves it on too, and is logged: the init never stopped on one before
        /// (each step moved on without looking at the reply, and the callbacks' throws stopped nothing),
        /// and a step that gets no reply at all still moves on at the state's timeout. A reply from before
        /// a re-init, or one that arrives after its step timed out, moves nothing.
        /// </para>
        /// </summary>
        internal Action<Common.API.BaseResponse> AdvanceWhenAnswered(CommonBL.SingleState state, string command)
        {
            var step = state.CurrentStep;
            var generation = System.Threading.Volatile.Read(ref _pollGeneration);
            return res =>
            {
                if (res == null || !res.Result)
                {
                    Libs.Trace.Tracer.Info("[HYDRA Init] {0} was not acknowledged{1}; carrying on with the setup",
                        command, res != null && res.Expired ? " (no reply in time)" : "");
                }
                if (System.Threading.Volatile.Read(ref _pollGeneration) != generation) return;
                state.NextStepFrom(step);
            };
        }

        #endregion

        #region Date & Time Sync

        // Each step waits for its reply (see StateWork__InitSystem), and the reply is the only thing that
        // moves the state on. The callbacks used to call NextStep() while the step also returned
        // Skip2NextStep, so the DATE reply moved the state on a second time and step 2 - the TIME_DATE?
        // read - was skipped on every init (MBA-967).
        private CommonBL.SingleState.StepWorkResponses StateWork__Date_Sync(CommonBL.SingleState singleState)
        {
            var request = new GetSetDateRequest();
            switch (singleState.CurrentStep)
            {
                case 0:
                    request.Packet = HydraProtocolHelper.Build_SetDatePacket();
                    this.HW_Device.SetDate(request, AdvanceWhenAnswered(singleState, "DATE"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                case 1:
                    request.Packet = HydraProtocolHelper.Build_SetTimePacket();
                    this.HW_Device.SetTime(request, AdvanceWhenAnswered(singleState, "TIME"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                case 2:
                    var advance = AdvanceWhenAnswered(singleState, "TIME_DATE?");
                    ReadLoggerClock(res => advance(res));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
            }
            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        /// <summary>
        /// MBA-967: asks the logger for its clock (<c>TIME_DATE?</c>) to measure how far it is from the
        /// PC's. A failed read only costs accuracy - readings go out with the send time, as before - so
        /// it never stops the init, unlike the old check here, which threw.
        /// </summary>
        private void ReadLoggerClock(Action<GetSetDateResponse> then = null)
        {
            _loggerClockReadUtc = DateTime.UtcNow;
            var request = new GetSetDateRequest();
            request.Packet = HydraProtocolHelper.Build_GetFullDate();
            this.HW_Device.GetFullDate(request, res =>
            {
                OnLoggerClockRead(res);
                then?.Invoke(res);
            });
        }

        private void OnLoggerClockRead(GetSetDateResponse res)
        {
            var pcNow = DateTime.Now;
            var reply = res != null && res.Result && res.ResponsePacket != null ? res.ResponsePacket.ToString() : null;

            if (!HydraProtocolHelper.TryBuildDateFromData(reply, out var loggerClock))
            {
                _loggerClockReadSucceeded = false;
                Libs.Trace.Tracer.Info("[HYDRA Clock] Could not read the logger clock (reply '{0}'); keeping offset {1}; reading it again at the next poll",
                    reply, _loggerClockOffset.HasValue ? _loggerClockOffset.Value.TotalSeconds.ToString("F1", System.Globalization.CultureInfo.InvariantCulture) + "s" : "none - readings use the send time");
                return;
            }

            _loggerClockReadSucceeded = true;
            var measured = MeasureLoggerClockOffset(pcNow, loggerClock);
            var previous = _loggerClockOffset;
            var adopted = ChooseLoggerClockOffset(_loggerClockOffset, measured);
            _loggerClockOffset = adopted;

            // MBA-1012: the journal keeps logger times as read and the offset beside them.
            // The epoch was started by the init (OnCreateStates); a first or changed offset joins it.
            if (previous != adopted)
            {
                HW_Device?.JournalClockOffset(adopted.TotalSeconds, pcNow, false);
            }

            Libs.Trace.Tracer.Info("[HYDRA Clock] Logger {0:HH:mm:ss}, PC {1:HH:mm:ss.fff}: measured offset {2:F1}s, using {3:F1}s",
                loggerClock, pcNow, measured.TotalSeconds, adopted.TotalSeconds);
        }

        /// <summary>
        /// PC time minus logger time. The logger reports whole seconds and drops the fraction, so its
        /// true time is on average half a second past what it says; the half second is added back so
        /// the offset is centred rather than biased late.
        /// </summary>
        internal static TimeSpan MeasureLoggerClockOffset(DateTime pcNow, DateTime loggerClock)
        {
            return pcNow - loggerClock.AddMilliseconds(500);
        }

        /// <summary>
        /// Keeps the current offset unless the new measurement has moved past
        /// <see cref="LoggerClockDriftTolerance"/>: whole-second readings disagree by up to a second
        /// on their own, and following them would shift every later reading by that second.
        /// </summary>
        internal static TimeSpan ChooseLoggerClockOffset(TimeSpan? current, TimeSpan measured)
        {
            if (!current.HasValue) return measured;
            return (measured - current.Value).Duration() > LoggerClockDriftTolerance ? measured : current.Value;
        }

        /// <summary>
        /// The logger's scan time moved onto the PC's clock, for the reading's <c>Time</c>. Null - send
        /// time - when the entry carried no scan time or the logger's clock has not been read.
        /// <para>
        /// The half second goes back in here too. The offset is measured against the logger's true
        /// time (reported second + 0.5), so the scan time has to be put on the same footing; without it
        /// every reading came out half a second early - on the bench the first scan, taken at
        /// 13:45:18.2 when SCAN was sent, was stamped 13:45:17.
        /// </para>
        /// </summary>
        internal static DateTime? ScanTimeOnPcClock(DateTime loggerScanTime, TimeSpan? loggerClockOffset)
        {
            if (loggerScanTime == default(DateTime) || !loggerClockOffset.HasValue) return null;
            return loggerScanTime.AddMilliseconds(500) + loggerClockOffset.Value;
        }

        /// <summary>
        /// Whether to read the logger's clock at this poll: it was never read, the last read failed, or
        /// <see cref="LoggerClockRefreshInterval"/> has passed since then.
        /// </summary>
        internal static bool LoggerClockDue(DateTime? lastReadUtc, bool lastReadSucceeded, DateTime nowUtc)
        {
            return !lastReadUtc.HasValue || !lastReadSucceeded || nowUtc - lastReadUtc.Value >= LoggerClockRefreshInterval;
        }

        #endregion

        #region Rate

        private CommonBL.SingleState.StepWorkResponses StateWork__Rate(CommonBL.SingleState singleState)
        {
            switch (singleState.CurrentStep)
            {
                case 0:
                    var req = new RateRequest();
                    req.Packet = HydraProtocolHelper.Build_SetRatePacket(Cfg.MeasurementRate);
                    HW_Device.Rate(req, AdvanceWhenAnswered(singleState, "RATE"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                case 1:
                    var req1 = new RateRequest(Cfg.Interval);
                    req1.Packet = HydraProtocolHelper.Build_SetIntervalPacket(req1);
                    HW_Device.SetInterval(req1, AdvanceWhenAnswered(singleState, "INTVL"));
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
            }

            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        #endregion

        #region Init Channels 

        private CommonBL.SingleState.StepWorkResponses StateWork__Init_Channels(CommonBL.SingleState singleState)
        {
            switch (singleState.CurrentStep)
            {
                case 0:
                    // MBA-1012: the list programmed now is what the logger scans until the next init,
                    // whatever reaches the settings meanwhile; the journal maps each scan with it.
                    var cfg = Cfg;
                    var programmed = cfg.Channels.ToList();
                    _journalChannels = programmed.ToList();
                    JournalScanConfigNow();
                    _initChannelsPending = programmed.Count;
                    Libs.Trace.Tracer.Info("[HYDRA InitChannels] Queuing FUNC for {0} channels, waiting for all callbacks...", _initChannelsPending);
                    for (var i = 0; i < programmed.Count; i++)
                    {
                        var channelNum = programmed[i];
                        var req = new InitChannelsRequest(i + 1);
                        req.Packet = HydraProtocolHelper.Build_InitialChannelsPacket(channelNum, cfg);
                        HW_Device.InitChannels(req,
                             res =>
                             {
                                 var remaining = System.Threading.Interlocked.Decrement(ref _initChannelsPending);
                                 Libs.Trace.Tracer.Info("[HYDRA InitChannels] FUNC callback: Result={0}, remaining={1}", res.Result, remaining);
                                 if (remaining <= 0)
                                 {
                                     Libs.Trace.Tracer.Info("[HYDRA InitChannels] All {0} channels configured, advancing state", programmed.Count);
                                     StateMachine_InitChannles.NextStep();
                                 }
                             });
                    }
                    // Wait4Work: state stays in Wait mode until all callbacks fire and the last one calls NextStep()
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
            }

            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        #endregion

        #region Logs 

        private CommonBL.SingleState.StepWorkResponses StateWork__Logs(CommonBL.SingleState singleState)
        {
            switch (singleState.CurrentStep)
            {
                case 0:
                    var req = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.ClearLogs);
                    req.Packet = Common.HydraProtocolHelper.Build_ClearLogsPacket();
                    var generation = System.Threading.Volatile.Read(ref _pollGeneration);
                    Libs.Trace.Tracer.Info("[HYDRA Poll] Starting polling loop #{0}", generation);

                    // MBA-967: the channel setup that just finished took ~2 s per channel, and the first
                    // reading is up to ~28 s away yet. Restarting the watchdog only when the re-init was
                    // queued left 16-20 channels past the 60 s. Guarded in the host: a device already
                    // declared silent (power-cycle recovery) or never measured keeps its clock.
                    if (HW_Device.RestartWatchdogClockForReconfiguration(DateTime.UtcNow))
                    {
                        Libs.Trace.Tracer.Info("[HYDRA Poll] Channel setup finished; the data watchdog counts from here");
                    }

                    HW_Device.GetLogs(req, r => LogResponseCallBack(r, generation));

                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
            }
            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        #region Stop scan (MBA-967)

        /// <summary>
        /// What "stop scan" sends, in order: <c>SCAN 0</c> stops the scan timer, <c>LOG_CLR</c> drops
        /// the scans still stored, <c>*RST</c> resets the logger. The sequence that stopped the logger
        /// cleanly on the bench. Each waits for the previous reply, so they never overlap on the line.
        /// MBA-1012 PR 4: between <c>SCAN 0</c> and <c>LOG_CLR</c> the scans still stored are read
        /// back into the journal (<see cref="ReadBackStoredScans"/>), so a stop loses none of them.
        /// </summary>
        internal static readonly string[] StopCommands = { "SCAN 0", "LOG_CLR", "*RST" };

        /// <summary>MBA-967: the 2625A scans, and <see cref="StopScanning"/> stops it.</summary>
        public override bool CanStopScanning => true;

        /// <summary>
        /// MBA-967: the operator's "stop scan" from the logger window. Parks the state machine (an init
        /// half way through must not go on to start a loop), retires every polling loop by moving the
        /// generation on - the one polling now and one asleep in its 28 s wait both stop at their next
        /// step (<see cref="IsStalePoll"/>) - and sends <see cref="StopCommands"/>. Only a re-init
        /// (<c>OnConnection(true)</c>, which the next Confirm's Status:Start asks for) starts it again.
        /// Also called by the host when the link of a stopped logger comes back, to send the commands
        /// again (<c>HardwareDeviceHost.OnConnection</c>).
        /// </summary>
        public override bool StopScanning(string reason)
        {
            HaltStateMachine();
            var generation = System.Threading.Interlocked.Increment(ref _pollGeneration);
            lock (_logLock)
            {
                // A batch being read belongs to the loop just retired; its entries are dropped unsent.
                _pendingLogEntries = 0;
                _pendingEntries.Clear();
            }

            // With the link down every command would be dropped unsent and time out one by one, and
            // the log would still end "the logger is stopped" (review of #28). The stop holds anyway -
            // the host keeps the device stopped - and the commands go out when the link comes back.
            if (HW_Device == null || !HW_Device.IsConnected)
            {
                Libs.Trace.Tracer.Info("[HYDRA Stop] Stop recorded ({0}); the logger is not reachable, so nothing is sent now - {1} go out when its link reconnects",
                    reason, string.Join(", ", StopCommands));
                return true;
            }

            Libs.Trace.Tracer.Info("[HYDRA Stop] Stopping the scan ({0}): every polling loop before #{1} stops; sending {2}",
                reason, generation, string.Join(", ", StopCommands));
            SendStopCommand(0, generation, new List<string>());
            return true;
        }

        /// <summary>
        /// Sends <see cref="StopCommands"/>[<paramref name="index"/>]; its reply sends the next. A
        /// re-init in between (the next Confirm) moves the generation on and the rest is not sent:
        /// the init's own <c>*RST</c> follows. <paramref name="unacknowledged"/> collects the commands
        /// that got no good reply, so the last line says whether the logger is known to be stopped.
        /// </summary>
        private void SendStopCommand(int index, int generation, List<string> unacknowledged)
        {
            if (System.Threading.Volatile.Read(ref _pollGeneration) != generation)
            {
                Libs.Trace.Tracer.Info(index < StopCommands.Length
                    ? "[HYDRA Stop] Not sending " + StopCommands[index] + ": the logger was re-initialised meanwhile"
                    : "[HYDRA Stop] The stop sequence was overtaken by a re-init");
                return;
            }
            // A drop part way through: the session queue was emptied with the link, so nothing more
            // would reach the logger, and the reconnect sends the whole sequence again.
            if (HW_Device == null || !HW_Device.IsConnected)
            {
                Libs.Trace.Tracer.Info("[HYDRA Stop] The link dropped during the stop sequence{0}; the logger may still be scanning - the stop is sent again when its link reconnects",
                    index < StopCommands.Length ? " (before " + StopCommands[index] + ")" : "");
                return;
            }
            if (index >= StopCommands.Length)
            {
                if (unacknowledged.Count == 0)
                {
                    Libs.Trace.Tracer.Info("[HYDRA Stop] The logger is stopped; it scans again after the next Confirm");
                }
                else
                {
                    Libs.Trace.Tracer.Info("[HYDRA Stop] The stop sequence went out, but {0} got no acknowledgement; the logger is not confirmed stopped. It is sent again if its link reconnects, and the next Confirm re-inits it",
                        string.Join(", ", unacknowledged));
                }
                return;
            }

            Action<Common.API.BaseResponse> next = res =>
            {
                if (res == null || !res.Result)
                {
                    // Carry on: the *RST at the end stops the scan even if SCAN 0 or LOG_CLR was refused.
                    Libs.Trace.Tracer.Info("[HYDRA Stop] {0} was not acknowledged{1}; carrying on",
                        StopCommands[index], res != null && res.Expired ? " (no reply in time)" : "");
                    unacknowledged.Add(StopCommands[index]);
                }
                if (index == 0)
                {
                    // The scan timer is stopped: what the logger holds now is all it will hold. Once the
                    // read-back has settled the memory - cleared it, or left in it on purpose what it could
                    // not read - the stop's own LOG_CLR is not sent; it goes out only when no read-back ran.
                    ReadBackStoredScans("stop", generation, false, settled => SendStopCommand(settled ? 2 : 1, generation, unacknowledged));
                    return;
                }
                SendStopCommand(index + 1, generation, unacknowledged);
            };

            switch (index)
            {
                case 0:
                    var stop = new LogsRequest(LogsRequest.LogCommands.StopScan);
                    stop.Packet = HydraProtocolHelper.Build_ScanLogsPacket(stop);
                    HW_Device.GetLogs(stop, r => next(r));
                    break;
                case 1:
                    var clear = new LogsRequest(LogsRequest.LogCommands.ClearLogs);
                    clear.Packet = HydraProtocolHelper.Build_ClearLogsPacket();
                    HW_Device.GetLogs(clear, r => next(r));
                    break;
                default:
                    var reset = new InitSystemRequest();
                    reset.Packet = HydraProtocolHelper.Build_ResetPacket(true);
                    HW_Device.Reset(reset, r => next(r));
                    break;
            }
        }

        #endregion

        /// <summary>True, and logged, when <paramref name="generation"/> is an outdated polling loop.</summary>
        private bool IsStalePoll(int generation, string step)
        {
            var current = System.Threading.Volatile.Read(ref _pollGeneration);
            if (generation == current) return false;
            Libs.Trace.Tracer.Info("[HYDRA Poll] Stopping polling loop #{0} at {1}; loop #{2} is the live one", generation, step, current);
            return true;
        }

        private void LogResponseCallBack(LogsResponse response)
        {
            LogResponseCallBack(response, System.Threading.Volatile.Read(ref _pollGeneration));
        }

        private void LogResponseCallBack(LogsResponse response, int generation)
        {
            Libs.Trace.Tracer.Info("[HYDRA LogResponseCallBack] Result={0}, LogCommand={1}, LogCount={2}",
                response.Result, response.LogCommand, response.LogCount);

            if (IsStalePoll(generation, response.LogCommand.ToString())) return;

            if (response.Result)
            {
                LogsRequest req;
                switch (response.LogCommand)
                {
                    case LogsRequest.LogCommands.ClearLogs:
                        req = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.StartScan);
                        req.Packet = Common.HydraProtocolHelper.Build_ScanLogsPacket(req);
                        HW_Device.GetLogs(req, r => LogResponseCallBack(r, generation));
                        break;
                    case LogsRequest.LogCommands.StartScan:
                        req = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.LogCount);
                        req.Packet = Common.HydraProtocolHelper.Build_LogCountPacket();
                        HW_Device.GetLogs(req, r => LogResponseCallBack(r, generation));
                        break;
                    case LogsRequest.LogCommands.LogCount:
                        if (response.LogCount == 0)
                        {
                            // The line is quiet now until the next poll, so this is where the logger's
                            // clock is re-read; its reply is back long before the poll goes out.
                            if (LoggerClockDue(_loggerClockReadUtc, _loggerClockReadSucceeded, DateTime.UtcNow))
                            {
                                ReadLoggerClock();
                            }

                            // Delay polling to ~30 seconds to match device scan interval (INTVL 0,0,30)
                            System.Threading.Tasks.Task.Delay(28000).ContinueWith(_ =>
                            {
                                // The wait is where an old loop outlives a re-init - check before it polls.
                                if (IsStalePoll(generation, "the 28 s wait")) return;
                                var pollReq = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.LogCount);
                                pollReq.Packet = Common.HydraProtocolHelper.Build_LogCountPacket();
                                HW_Device.GetLogs(pollReq, r => LogResponseCallBack(r, generation));
                            });
                        }
                        else
                        {
                            // Track how many log entries we're fetching, so the batch is broadcast once the last one is in
                            lock (_logLock)
                            {
                                _pendingLogEntries = response.LogCount;
                                _pendingEntries.Clear();
                            }
                            for (var i = 0; i < response.LogCount; i++)
                            {
                                req = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.GetLogs);
                                req.Packet = Common.HydraProtocolHelper.Build_GetChannelLogPacket(i + 1);
                                HW_Device.GetLogs(req, r => HandleLogData(r, generation));
                            }
                            // LOG_CLR is now sent from HandleLogData after the last entry is processed
                        }
                        break;
                    case LogsRequest.LogCommands.GetLogs:
                        responses.Add(response);
                        break;
                    default:
                        break;
                }
            }
            else
            {
                Libs.Trace.Tracer.Info("[HYDRA LogResponseCallBack] Result=False for LogCommand={0}, retrying LOG_COUNT...", response.LogCommand);
                // Instead of crashing, retry LOG_COUNT? polling
                var retryReq = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.LogCount);
                retryReq.Packet = Common.HydraProtocolHelper.Build_LogCountPacket();
                HW_Device.GetLogs(retryReq, r => LogResponseCallBack(r, generation));
            }
        }

        private void LogClearAfterReadCallback(LogsResponse response, int generation)
        {
            Libs.Trace.Tracer.Info("[HYDRA LogClearAfterRead] Result={0}, resuming LOG_COUNT polling", response.Result);
            if (IsStalePoll(generation, "LOG_CLR")) return;
            if (!response.Result)
            {
                // Polling carries on regardless: the entries stay in the logger and are read again with
                // the next scan, and BroadcastEntry drops the ones already sent by their scan time.
                Libs.Trace.Tracer.Info("[HYDRA LogClearAfterRead] LOG_CLR FAILED - the scans just sent are still in the logger; " +
                                       "the next read skips them (last sent scan {0:HH:mm:ss})", _lastBroadcastScanTime);
            }
            // After clearing, resume LOG_COUNT? polling for new scan data
            var req = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.LogCount);
            req.Packet = Common.HydraProtocolHelper.Build_LogCountPacket();
            HW_Device.GetLogs(req, r => LogResponseCallBack(r, generation));
        }

        /// <summary>
        /// MBA-962 (disconnect type 3 — channels): a configured channel is reading its open-input
        /// sentinel. Alerts once, on the way in, naming the channel.
        /// </summary>
        private void NoteChannelDisconnected(int channel)
        {
            lock (_disconnectedChannels)
            {
                if (!_disconnectedChannels.Add(channel)) return;
            }

            Libs.Trace.Tracer.Info("[HYDRA] CH{0} is reading the open-input value - no sensor connected. " +
                                   "It is excluded from the broadcast and from the calibration.", channel);

            HW_Device?.RaiseAlert("ChannelDisconnected",
                string.Format("Channel {0} disconnected - no sensor detected", channel),
                channel.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }

        /// <summary>
        /// The other edge. The alert type is DataRestored and it carries the same channel number
        /// deliberately: the app closes a channel's disconnect range only when it sees a DataRestored
        /// on that exact deviceId:channel pair, and it renders no other restore type.
        /// </summary>
        private void NoteChannelRestored(int channel)
        {
            lock (_disconnectedChannels)
            {
                if (!_disconnectedChannels.Remove(channel)) return;
            }

            Libs.Trace.Tracer.Info("[HYDRA] CH{0} is reading again - sensor reconnected.", channel);

            HW_Device?.RaiseAlert("DataRestored",
                string.Format("Channel {0} reconnected - readings resumed", channel),
                channel.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }

        /// <summary>
        /// MBA-967 (review of #30): a channel the app was told is down, and that the configuration this
        /// init applies no longer scans (the operator's Confirm took it out), is never read again, so
        /// no scan will ever announce it back. It is forgotten here and closed with a DataRestored on
        /// that channel - otherwise the app keeps it shaded for good, and a later disconnect of the
        /// channel, scanned again, finds it already "down" and is never announced. The alert line
        /// carries the ids the disconnect went out under (ServerCore.BuildAlertLineFor), since the
        /// channel's label went with the Confirm.
        /// </summary>
        private void ForgetChannelsNoLongerScanned()
        {
            var scanned = new HashSet<int>(Cfg.Channels ?? new List<int>());
            List<int> dropped;
            lock (_disconnectedChannels)
            {
                dropped = _disconnectedChannels.Where(ch => !scanned.Contains(ch)).OrderBy(ch => ch).ToList();
                foreach (var ch in dropped) _disconnectedChannels.Remove(ch);
            }

            foreach (var channel in dropped)
            {
                Libs.Trace.Tracer.Info("[HYDRA] CH{0} was disconnected and is no longer scanned - closing its alert.", channel);

                HW_Device?.RaiseAlert("DataRestored",
                    string.Format("Channel {0} removed from the scan - no longer monitored", channel),
                    channel.ToString(System.Globalization.CultureInfo.InvariantCulture));
            }
        }

        private void HandleLogData(LogsResponse response)
        {
            HandleLogData(response, System.Threading.Volatile.Read(ref _pollGeneration));
        }

        private void HandleLogData(LogsResponse response, int generation)
        {
            // An outdated loop's entry is dropped whole: its batch count belongs to a loop that no longer
            // exists, and letting it run on would send the LOG_CLR that wipes the live loop's scans.
            if (IsStalePoll(generation, "LOGGED?")) return;

            var cfg = Cfg;
            Libs.Trace.Tracer.Info("[HYDRA HandleLogData] Received LogsResponse: Measurements.Count={0}, Configured Channels.Count={1}, ScanTime={2:HH:mm:ss}",
                response.Measurements.Count, cfg.Channels.Count, response.LogDate);

            for (int m = 0; m < response.Measurements.Count; m++)
            {
                Libs.Trace.Tracer.Info("[HYDRA HandleLogData]   Raw measurement[{0}] = {1}", m, response.Measurements[m]);
            }

            // TODO Change to Device ID
            HC.ProcessResults(response, cfg);

            // The batch goes out once its last entry is in. It used to broadcast only that last entry,
            // so when two scans were waiting the older one was cleared from the logger unsent (MBA-967).
            List<LogsResponse> batch = null;
            int remaining;
            lock (_logLock)
            {
                _pendingEntries.Add(response);
                remaining = --_pendingLogEntries;
                if (remaining <= 0)
                {
                    batch = OrderByScanTime(_pendingEntries);
                    _pendingEntries.Clear();
                }
            }

            if (batch == null)
            {
                Libs.Trace.Tracer.Info("[HYDRA HandleLogData] Holding the broadcast, {0} log entries still pending", remaining);
                return;
            }

            foreach (var entry in batch)
            {
                BroadcastEntry(entry);
            }

            // Clear logs AFTER all entries are read and broadcast, then resume polling
            var clearReq = new Common.API.RemoteProtocolService.LogsRequest(LogsRequest.LogCommands.ClearLogs);
            clearReq.Packet = Common.HydraProtocolHelper.Build_ClearLogsPacket();
            HW_Device.GetLogs(clearReq, r => LogClearAfterReadCallback(r, generation));
        }

        /// <summary>
        /// Oldest scan first. The manual numbers <c>LOGGED? &lt;index&gt;</c> 1..2047 without saying which
        /// end is 1, and the app appends points in arrival order, so the order is taken from the scan
        /// times rather than from the indexes. Stable, so entries without a scan time keep their order.
        /// </summary>
        internal static List<LogsResponse> OrderByScanTime(IEnumerable<LogsResponse> entries)
        {
            return entries.OrderBy(e => e.LogDate).ToList();
        }

        #region MBA-1012 stored scans (PR 4)

        /*  The 2625A keeps every scan in its own memory (up to 2047) until LOG_CLR. The polling loop
            reads and clears them as they come, but every init (*RST ... LOG_CLR) and every stop
            (SCAN 0 / LOG_CLR / *RST) used to wipe what had not been read yet: the scans taken while
            VCT was restarting, while the link was down, or since the last poll. Those are read back
            into the journal first - under the configuration and clock epoch they were recorded in, so
            the journal's own duplicate check (same epoch, logger time not newer) skips the ones it
            already has - and the memory is cleared only when every one of them was read. */

        /// <summary>Longest an init waits for the read-back: a full memory, 2047 scans, read one by one.</summary>
        internal static readonly TimeSpan ReadBackTimeout = TimeSpan.FromMinutes(15);

        /// <summary>The certificates this init corrects with, journaled with its configuration (<see cref="StartJournalEpoch"/>).</summary>
        private List<string> _initCertificates;

        /// <summary>
        /// The polling generation whose init has journaled its new epoch. A read-back of that generation
        /// that finishes after it (its state timed out and the init went on) writes and clears nothing:
        /// its scans would land in the new epoch and configuration. Read and set under
        /// <see cref="_readBackLock"/>.
        /// </summary>
        private int _epochGeneration = -1;

        /// <summary>
        /// Held by <see cref="StartJournalEpoch"/> and by the read-back while it writes and clears, so the
        /// new epoch never starts half way through the scans read back. Taken before the host's journal
        /// lock, never inside it.
        /// </summary>
        private readonly object _readBackLock = new object();

        /// <summary>One read-back in progress.</summary>
        private sealed class ReadBackRun
        {
            public string Why;
            public int Generation;
            public int Stored;
            public readonly List<LogsResponse> Entries = new List<LogsResponse>();
            public readonly HashSet<int> Retried = new HashSet<int>();
            /// <summary>Indexes still unusable after their retry; asked once more after the last one.</summary>
            public List<int> Failed = new List<int>();
            /// <summary>The pass that asks again for <see cref="Failed"/>, once the others are in.</summary>
            public Queue<int> FinalPass;
            public Action<bool> Done;
        }

        /// <summary>
        /// The init's first state. After a VCT restart, a logger the operator stopped is kept stopped
        /// (the tick carries out the stop, which reads back and halts this state machine); otherwise
        /// what the logger holds is read back before the init resets it.
        /// </summary>
        private CommonBL.SingleState.StepWorkResponses StateWork__ReadBack(CommonBL.SingleState singleState)
        {
            switch (singleState.CurrentStep)
            {
                case 0:
                    if (HW_Device != null && HW_Device.ResumeJournaledStop())
                    {
                        return CommonBL.SingleState.StepWorkResponses.Wait4Work;
                    }
                    var step = singleState.CurrentStep;
                    var generation = System.Threading.Volatile.Read(ref _pollGeneration);
                    ReadBackStoredScans("init", generation, true, _ =>
                    {
                        if (IsStalePoll(generation, "the read-back")) return;
                        singleState.NextStepFrom(step);
                    });
                    return CommonBL.SingleState.StepWorkResponses.Wait4Work;
            }
            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        /// <summary>
        /// MBA-1012: the init about to run sets the logger clock, so a new clock epoch starts here - not
        /// at the first clock read, which may fail: the first scans after the init carry logger times up
        /// to 59 s older than the last ones journaled, and in the old epoch they would be dropped as
        /// duplicates while the app was shown them. The offset follows when measured. Just before *RST,
        /// after the read-back, so the scans read back stay in the epoch they were recorded in.
        /// </summary>
        private void StartJournalEpoch()
        {
            lock (_readBackLock)
            {
                _epochGeneration = System.Threading.Volatile.Read(ref _pollGeneration);
                HW_Device?.JournalClockOffset(null, DateTime.Now, true);
                _journalChannels = (Cfg.Channels ?? new List<int>()).ToList();
                JournalConfiguration(_initCertificates ?? new List<string>());
                // A logger this init goes on to scan is scanning, whatever the session says.
                HW_Device?.JournalScanStartedIfMarkedStopped("set up and scanning again");
            }
        }

        /// <summary>
        /// [SCAN 0,] FORMAT 1, LOG_COUNT?, LOGGED? 1..n one after the other, journal them, LOG_CLR - then
        /// <paramref name="done"/>. <c>SCAN 0</c> first for an init, so nothing new is stored while the
        /// scans are read (the stop has sent its own). <c>FORMAT 1</c>: a logger power-cycled while VCT
        /// was away answers in its default format, which the reply parser does not read. The data
        /// watchdog leaves the device alone meanwhile (<see cref="HardwareDeviceHost.BeginReadBack"/>).
        /// Every step stops when <paramref name="generation"/> is retired (a re-init or a stop came
        /// meanwhile, and that one reads back again).
        /// <paramref name="done"/> gets true when the read-back settled the memory - read and cleared,
        /// empty, or left in the logger because something could not be read or written (see
        /// <see cref="JournalStoredScans"/> for what then becomes of it) - and false when it could not run
        /// at all (no link).
        /// </summary>
        internal void ReadBackStoredScans(string why, int generation, bool stopScanFirst, Action<bool> done)
        {
            if (HW_Device == null || !HW_Device.IsConnected)
            {
                done(false);
                return;
            }

            HW_Device.BeginReadBack(DateTime.UtcNow + ReadBackTimeout);
            var run = new ReadBackRun
            {
                Why = why,
                Generation = generation,
                Done = settled =>
                {
                    HW_Device?.EndReadBack();
                    done(settled);
                },
            };

            Action format = () =>
            {
                var req = new InitSystemRequest();
                req.Packet = HydraProtocolHelper.Build_SetFormatPacket();
                HW_Device.Format(req, _ =>
                {
                    if (IsStalePoll(generation, "read-back FORMAT")) return;
                    var count = new LogsRequest(LogsRequest.LogCommands.LogCount);
                    count.Packet = HydraProtocolHelper.Build_LogCountPacket();
                    HW_Device.GetLogs(count, r => OnStoredScanCount(r, run));
                });
            };

            if (!stopScanFirst)
            {
                format();
                return;
            }
            var stop = new LogsRequest(LogsRequest.LogCommands.StopScan);
            stop.Packet = HydraProtocolHelper.Build_ScanLogsPacket(stop);
            HW_Device.GetLogs(stop, _ =>
            {
                if (IsStalePoll(generation, "read-back SCAN 0")) return;
                format();
            });
        }

        private void OnStoredScanCount(LogsResponse response, ReadBackRun run)
        {
            if (IsStalePoll(run.Generation, "read-back LOG_COUNT?")) return;
            if (response == null || !response.Result)
            {
                Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) LOG_COUNT? got no answer; whatever the logger holds is left in it", run.Why);
                run.Done(true);
                return;
            }

            run.Stored = response.LogCount;
            if (run.Stored <= 0)
            {
                run.Done(true);
                return;
            }

            Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) the logger holds {1} scan(s); reading them back", run.Why, run.Stored);
            ReadStoredScan(run, 1);
        }

        /// <summary>
        /// <c>LOGGED? index</c>, the next one only once it is answered, so a retired read-back leaves no
        /// pile of requests in the queue. A reply that cannot be used is asked for again at once, and an
        /// index still unusable then is asked for a last time after all the others, when a passing
        /// disturbance on the line has had time to clear.
        /// </summary>
        private void ReadStoredScan(ReadBackRun run, int index)
        {
            var req = new LogsRequest(LogsRequest.LogCommands.GetLogs);
            req.Packet = HydraProtocolHelper.Build_GetChannelLogPacket(index);
            HW_Device.GetLogs(req, entry =>
            {
                if (IsStalePoll(run.Generation, "read-back LOGGED?")) return;
                if (IsUsableStoredScan(entry))
                {
                    run.Entries.Add(entry);
                }
                else if (run.FinalPass == null && run.Retried.Add(index))
                {
                    ReadStoredScan(run, index);
                    return;
                }
                else if (run.FinalPass == null)
                {
                    run.Failed.Add(index);
                }

                if (run.FinalPass == null && index < run.Stored)
                {
                    ReadStoredScan(run, index + 1);
                    return;
                }
                if (run.FinalPass == null && run.Failed.Count > 0)
                {
                    Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) asking once more for {1} stored scan(s) that could not be read", run.Why, run.Failed.Count);
                    run.FinalPass = new Queue<int>(run.Failed);
                }
                if (run.FinalPass != null && run.FinalPass.Count > 0)
                {
                    ReadStoredScan(run, run.FinalPass.Dequeue());
                    return;
                }
                JournalStoredScans(run.Entries, run.Stored, run.Why, run.Generation, run.Done);
            });
        }

        /// <summary>What happens next to scans a read-back leaves in the logger, for the log line.</summary>
        private static string WhatBecomesOfScansLeft(string why)
        {
            return why == "init"
                ? "the init clears the logger before its polling loop starts, so they are lost"
                : "they stay in the logger, and the next Start's read-back tries them again";
        }

        /// <summary>
        /// A reply with readings and the logger's own scan time. Without the time a stored scan cannot be
        /// placed - it would be journaled as "now" and escape the duplicate check - so it counts as
        /// unreadable.
        /// </summary>
        internal static bool IsUsableStoredScan(LogsResponse entry)
        {
            return entry != null && entry.Result && entry.Measurements.Count > 0 && entry.LogDate != default(DateTime);
        }

        /// <summary>
        /// Writes the scans read back, oldest first, against the channels they were scanned with: the
        /// ones this BL programmed, or after a VCT restart the ones the open session recorded. Clears the
        /// logger only when every stored scan was read and none failed to reach the journal; otherwise it
        /// leaves them. After a stop they then stay in the logger until the next Start's read-back tries
        /// again. An init, though, clears the memory itself before its polling loop starts (the
        /// <c>Logs</c> state's <c>LOG_CLR</c>), so there they are lost - counted in the event as
        /// <c>leftInLogger</c> and logged. Under <see cref="_readBackLock"/>, so the init's new epoch
        /// cannot start part way through.
        /// </summary>
        internal void JournalStoredScans(List<LogsResponse> entries, int stored, string why, int generation, Action<bool> done)
        {
            if (IsStalePoll(generation, "read-back journal")) return;

            lock (_readBackLock)
            {
                if (_epochGeneration == generation)
                {
                    Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) the init went on before the read-back finished; {1} stored scan(s) not journaled", why, entries.Count);
                    return;
                }

                var channels = _journalChannels ?? HW_Device?.JournalProgrammedChannels();
                var read = OrderByScanTime(entries.Where(IsUsableStoredScan));
                int unreadable = stored - read.Count;
                if (channels == null || channels.Count == 0)
                {
                    Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) the open session has no configuration for this logger; {1} stored scan(s) not journaled - {2}",
                        why, read.Count, WhatBecomesOfScansLeft(why));
                    done(true);
                    return;
                }

                int written = 0, failed = 0;
                foreach (var entry in read)
                {
                    try
                    {
                        ToJournalRow(entry, channels, out var raw, out var flags);
                        switch (HW_Device.JournalStoredScan(entry.LogDate, raw, flags))
                        {
                            case Maba.VCT.Core.Device.HardwareDeviceHost.StoredScanResult.Written: written++; break;
                            case Maba.VCT.Core.Device.HardwareDeviceHost.StoredScanResult.NotWritten: failed++; break;
                        }
                    }
                    catch (Exception ex)
                    {
                        failed++;
                        Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) a stored scan was not journaled: {1}", why, ex.Message);
                    }
                }

                var data = new Newtonsoft.Json.Linq.JObject
                {
                    ["reason"] = why,
                    ["stored"] = stored,
                    ["read"] = read.Count,
                    ["written"] = written,
                    ["unreadable"] = unreadable,
                };
                if (unreadable + failed > 0) data["leftInLogger"] = unreadable + failed;
                if (read.Count > 0)
                {
                    data["from"] = read[0].LogDate.ToString("yyyy-MM-dd'T'HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture);
                    data["to"] = read[read.Count - 1].LogDate.ToString("yyyy-MM-dd'T'HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture);
                }
                HW_Device.JournalEvent("StoredScansRecovered", data);
                Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) {1} stored, {2} read, {3} new in the journal, {4} unreadable, {5} not written",
                    why, stored, read.Count, written, unreadable, failed);

                if (unreadable > 0 || failed > 0)
                {
                    Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) not clearing the logger: {1} scan(s) could not be read or written - {2}",
                        why, unreadable + failed, WhatBecomesOfScansLeft(why));
                    done(true);
                    return;
                }

                var clear = new LogsRequest(LogsRequest.LogCommands.ClearLogs);
                clear.Packet = HydraProtocolHelper.Build_ClearLogsPacket();
                HW_Device.GetLogs(clear, r =>
                {
                    if (IsStalePoll(generation, "read-back LOG_CLR")) return;
                    if (r == null || !r.Result)
                    {
                        Libs.Trace.Tracer.Info("[HYDRA ReadBack] ({0}) LOG_CLR after the read-back was not acknowledged; the scans stay in the logger and the journal skips them next time", why);
                    }
                    done(true);
                });
            }
        }

        #endregion

        #region MBA-1012 session journal

        /// <summary>A logged entry against the channels it was scanned with: raw values in that order, a missing or open channel null with its flag.</summary>
        internal static void ToJournalRow(LogsResponse entry, IList<int> configured, out List<double?> raw, out Dictionary<int, string> flags)
        {
            raw = new List<double?>(configured.Count);
            flags = new Dictionary<int, string>();
            for (int i = 0; i < configured.Count; i++)
            {
                if (i >= entry.Measurements.Count)
                {
                    raw.Add(null);
                    flags[configured[i]] = "M";
                }
                else if (entry.Measurements[i] >= DISCONNECTED_CHANNEL_READING)
                {
                    raw.Add(null);
                    flags[configured[i]] = "D";
                }
                else
                {
                    raw.Add(entry.Measurements[i]);
                }
            }
        }

        /// <summary>
        /// The channel list last programmed into the logger (OnCreateStates, then the InitChannels
        /// state). Each scan is journaled against it rather than the live settings: a new channel
        /// list reaches the settings before the re-init that programs it, and the scans in between
        /// are still in the old order. Replaced whole, never changed in place.
        /// </summary>
        private volatile List<int> _journalChannels;

        /// <summary>What this init programs into the logger, and the certificates its readings are corrected with.</summary>
        private void JournalConfiguration(IEnumerable<string> certificates)
        {
            JournalScanConfigNow();
            foreach (var sensor in certificates)
            {
                JournalCertificateOf(sensor);
            }
        }

        /// <summary>
        /// The programmed channels with the sensor now associated with each. Written at each init and
        /// whenever the association changes (a sensor swapped in mid-run needs no re-init); the
        /// journal keeps the same version when nothing changed.
        /// </summary>
        private void JournalScanConfigNow()
        {
            try
            {
                if (HW_Device == null) return;

                var cfg = Cfg;
                var sensors = cfg.ChannelMasters ?? ChannelMasterMap.Empty;
                var fileMaster = cfg.Masters?.FirstOrDefault();
                var channels = new Newtonsoft.Json.Linq.JArray();
                foreach (var channel in _journalChannels ?? cfg.Channels ?? new List<int>())
                {
                    channels.Add(new Newtonsoft.Json.Linq.JObject
                    {
                        ["ch"] = channel,
                        ["sensor"] = sensors.IsEmpty ? fileMaster : sensors.MasterFor(channel),
                    });
                }

                HW_Device.JournalScanConfig(new Newtonsoft.Json.Linq.JObject
                {
                    ["family"] = SETTINGS_FAMILY,
                    ["channels"] = channels,
                    ["intervalSec"] = cfg.Interval,
                    ["rate"] = cfg.MeasurementRate.ToString(),
                });
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] Hydra configuration not journaled: {0}", ex.Message);
            }
        }

        /// <summary>The rows of a loaded certificate, as [temperature, deviation, humidity] - what a correction reads.</summary>
        private void JournalCertificateOf(string sensor)
        {
            try
            {
                var rows = HC.GetCorrectionValues(sensor);
                if (rows == null || rows.Count == 0 || HW_Device == null) return;
                HW_Device.JournalCertificate(sensor, new Newtonsoft.Json.Linq.JArray(
                    rows.Select(r => new Newtonsoft.Json.Linq.JArray(r.TemperatureValue, r.Deviation, r.HumidityValue))));
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] Certificate of '{0}' not journaled: {1}", sensor, ex.Message);
            }
        }

        /// <summary>
        /// The scan as read: every programmed channel in order, raw. A disconnected channel is null
        /// with "D"; a channel the reply did not reach is null with "M". Held-back channels (no
        /// certificate) are kept raw - the journal stores raw values and corrects when serving.
        /// Never throws: it runs just before the broadcast.
        /// </summary>
        private void JournalEntry(LogsResponse entry)
        {
            try
            {
                if (HW_Device == null) return;

                var configured = _journalChannels ?? Cfg.Channels ?? new List<int>();
                ToJournalRow(entry, configured, out var raw, out var flags);
                DateTime? loggerTime = entry.LogDate == default(DateTime) ? (DateTime?)null : entry.LogDate;
                HW_Device.JournalScan(loggerTime, loggerTime.HasValue ? (DateTime?)null : DateTime.Now, raw, flags);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] Hydra scan not journaled: {0}", ex.Message);
            }
        }

        #endregion

        /// <summary>
        /// One logged scan to the clients, with its own time: the logger's scan time moved onto the PC
        /// clock (<see cref="ScanTimeOnPcClock"/>), and the raw scan time for the stale-data check.
        /// <para>
        /// A scan no newer than the last one sent is dropped (<see cref="_lastBroadcastScanTime"/>). A
        /// logger that keeps returning one old entry therefore sends nothing at all, rather than the
        /// repeat the stale-data check used to catch, and the 60 s data watchdog reports it instead.
        /// </para>
        /// </summary>
        private void BroadcastEntry(LogsResponse entry)
        {
            // A failed read has nothing in it. Broadcasting it would tell the watchdog a scan arrived.
            if (entry.Measurements.Count == 0)
            {
                Libs.Trace.Tracer.Info("[HYDRA HandleLogData] Skipping an entry with no measurements (Result={0})", entry.Result);
                return;
            }

            if (entry.LogDate != default(DateTime))
            {
                if (_lastBroadcastScanTime.HasValue && entry.LogDate <= _lastBroadcastScanTime.Value)
                {
                    Libs.Trace.Tracer.Info("[HYDRA HandleLogData] Skipping scan {0:HH:mm:ss}: already sent (last sent {1:HH:mm:ss}) - the previous LOG_CLR did not clear it",
                        entry.LogDate, _lastBroadcastScanTime.Value);
                    return;
                }
                _lastBroadcastScanTime = entry.LogDate;
            }

            // MBA-1012: on disk before anyone is sent it.
            JournalEntry(entry);

            var channels = new System.Collections.Generic.List<int>();
            var values = new System.Collections.Generic.List<double>();

            // MBA-1007: each channel is compensated with the sensor the operator associated with it. Only
            // a client that never associated one (an app from before SensorsAssociation) gets the file's
            // master, as every channel did until now - 21-449 on the bench, for sensor 31-98.
            var cfg = Cfg;
            var sensors = cfg.ChannelMasters ?? ChannelMasterMap.Empty;
            var fileMaster = cfg.Masters?.FirstOrDefault();
            var heldBack = new List<int>();
            var scanned = cfg.Channels;
            for (int i = 0; i < entry.Measurements.Count && i < scanned.Count; i++)
            {
                int channel = scanned[i];
                double rawValue = entry.Measurements[i];

                if (rawValue >= DISCONNECTED_CHANNEL_READING)
                {
                    NoteChannelDisconnected(channel);
                    continue;
                }

                NoteChannelRestored(channel);

                var masterID = sensors.IsEmpty ? fileMaster : sensors.MasterFor(channel);
                var source = sensors.IsEmpty ? "settings file" : "sensor";

                // MBA-1007: a sensor whose certificate is not loaded is not compensated with another
                // sensor's, and its reading is not sent: an uncorrected value in the graph and the DB
                // cannot be told from a corrected one. The data watchdog is not starved by this -
                // the scan is still broadcast, as when every sensor is unplugged.
                if (!sensors.IsEmpty && !EnsureCertificate(masterID))
                {
                    heldBack.Add(channel);
                    continue;
                }

                // Apply deviation correction before broadcasting
                var corrected = HC.CalcDeviationForTemperature(rawValue, masterID);
                // Tracer.Info goes to logs\server.log, which is the file publish-logs.ps1 ships off
                // a customer station. This line used to be written a second time to a bare
                // "correction.log" - relative to the working directory, which for the service is
                // system32, and never rotated or deleted. It reached 53 MB on the bench machine
                // holding nothing that was not already here.
                Libs.Trace.Tracer.Info("[HYDRA Correction] CH{0} | Raw={1:F4} | Corrected={2:F4} | Status={3} | MasterID={4} | From={5}",
                    channel, rawValue, corrected.Item1, corrected.Item2, masterID, source);
                channels.Add(channel);
                values.Add(corrected.Item1);
            }

            ReportHeldBack(heldBack, sensors);

            DateTime? scanTime = entry.LogDate == default(DateTime) ? (DateTime?)null : entry.LogDate;
            var measuredAt = ScanTimeOnPcClock(entry.LogDate, _loggerClockOffset);

            Libs.Trace.Tracer.Info("[HYDRA HandleLogData] Broadcasting {0} channels, scan {1:HH:mm:ss} logger / {2} PC: [{3}] values: [{4}]",
                channels.Count,
                entry.LogDate,
                measuredAt.HasValue ? measuredAt.Value.ToString("HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture) : "send time",
                string.Join(",", channels),
                string.Join(",", values.Select(v => v.ToString(System.Globalization.CultureInfo.InvariantCulture))));

            HW_Device.BroadcastAllMeasurements(channels, values, scanTime, measuredAt);
        }

        /// <summary>
        /// MBA-1007: whether <paramref name="sensor"/>'s certificate is loaded. When it is not, and the
        /// database has not answered "none on file", a background load is started (see the notes on
        /// _certificateLock) and this scan goes without it. Never blocks the poll thread.
        /// </summary>
        private bool EnsureCertificate(string sensor)
        {
            if (string.IsNullOrWhiteSpace(sensor)) return false;
            if (HC.HasCorrectionValues(sensor)) return true;
            if (HC.IsKnownToHaveNoCorrections(sensor)) return false;

            lock (_certificateLock)
            {
                if (_certificatesLoading.Contains(sensor)) return false;
                if (_certificateRetryUtc.TryGetValue(sensor, out var retryAt) && DateTime.UtcNow < retryAt) return false;
                _certificatesLoading.Add(sensor);
            }

            System.Threading.Tasks.Task.Run(() => LoadCertificate(sensor));
            return false;
        }

        /// <summary>
        /// MBA-1007 (re-review of #41): the app associated sensors (every association of every Confirm).
        /// Each one is asked about afresh and its certificate fetched now, in the background:
        /// <list type="bullet">
        /// <item>A sensor answered "none on file" is asked again. A Confirm with the same setup does not
        /// re-init the logger, so before this a certificate saved after that answer stayed unused until the
        /// service restarted - while the log told the operator that confirming again was enough.</item>
        /// <item>A sensor switched in mid-run is loaded before the next scan instead of by it, so its
        /// channels are no longer held back for that scan (bench, 2026-10-29 11:06:24).</item>
        /// </list>
        /// A certificate already loaded is kept, as before; the next init reloads it.
        /// </summary>
        private void OnChannelMastersChanged(ChannelMasterMap sensors)
        {
            // MBA-1012: a new association re-labels the channels from the next scan on.
            JournalScanConfigNow();
            foreach (var sensor in sensors.AllMasters())
            {
                if (string.IsNullOrWhiteSpace(sensor) || HC.HasCorrectionValues(sensor)) continue;
                HC.ForgetNoCorrectionsOnFile(sensor);
                lock (_certificateLock)
                {
                    _certificateRetryUtc.Remove(sensor);
                    _certificatesReported.Remove(sensor);
                    _certificatesAlerted.Remove(sensor);
                }
                EnsureCertificate(sensor);
            }
        }

        private void LoadCertificate(string sensor)
        {
            try
            {
                lock (_certificateLoadLock)
                {
                    HC.Init(new List<string> { sensor }).GetAwaiter().GetResult();
                }
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[HYDRA Correction] Sensor '{0}': loading its certificate failed: {1}", sensor, ex.Message);
            }
            finally
            {
                var loaded = HC.HasCorrectionValues(sensor);
                var none = !loaded && HC.IsKnownToHaveNoCorrections(sensor);
                if (loaded)
                {
                    JournalCertificateOf(sensor);
                }
                lock (_certificateLock)
                {
                    _certificatesLoading.Remove(sensor);
                    if (loaded || none) _certificateRetryUtc.Remove(sensor);
                    else _certificateRetryUtc[sensor] = DateTime.UtcNow + CertificateRetryInterval;
                    // The next scan's held-back channels get a fresh line, naming the outcome.
                    _certificatesReported.Remove(sensor);
                    // its channels flow again: should they be held back later, that is news (review of #42)
                    if (loaded) _certificatesAlerted.Remove(sensor);
                }
                Libs.Trace.Tracer.Info(loaded
                    ? "[HYDRA Correction] Sensor '{0}': correction certificate loaded"
                    : none
                        ? "[HYDRA Correction] Sensor '{0}': no correction certificate on file"
                        : "[HYDRA Correction] Sensor '{0}': certificate could not be read - retrying in {1:F0} s",
                    sensor, CertificateRetryInterval.TotalSeconds);
            }
        }

        /// <summary>
        /// MBA-1007: one line per sensor per init for the channels held back because its certificate is not
        /// loaded, saying why. Logged again only once the reason has changed (a load attempt finished).
        /// MBA-1008: and alerted to the app, once per sensor and reason until the next association.
        /// </summary>
        private void ReportHeldBack(List<int> heldBack, ChannelMasterMap sensors)
        {
            if (heldBack.Count == 0) return;

            // a non-empty map names a sensor for every channel (MasterFor falls back to Last)
            foreach (var group in heldBack.GroupBy(ch => sensors.MasterFor(ch) ?? "", StringComparer.OrdinalIgnoreCase))
            {
                var sensor = group.Key;
                bool none, first, alert;
                lock (_certificateLock)
                {
                    // read under the lock with the marks, so an association clearing both cannot fall between
                    // them and leave a stale reason marked as told (review of #42)
                    none = HC.IsKnownToHaveNoCorrections(sensor);
                    first = _certificatesReported.Add(sensor);
                    // a load still running is not alerted yet: the scan after it ends is
                    var settled = none || _certificateRetryUtc.ContainsKey(sensor);
                    alert = settled && (!_certificatesAlerted.TryGetValue(sensor, out var alertedNone) || alertedNone != none);
                    if (alert) _certificatesAlerted[sensor] = none;
                }

                if (first)
                {
                    string why;
                    if (none)
                        why = "no correction certificate on file - not sent until one is saved and the logger is confirmed again";
                    else
                        why = "correction certificate not loaded yet - not sent until it is";
                    Libs.Trace.Tracer.Info("[HYDRA Correction] CH{0} | NOT SENT: sensor '{1}': {2}",
                        string.Join(",", group), sensor, why);
                }

                if (alert) AlertHeldBack(group, sensor, none);
            }
        }

        /// <summary>
        /// MBA-1008: a CorrectionUnavailable alert per channel held back for <paramref name="sensor"/>, so the
        /// operator sees why its readings are missing - before this only the server log said so. The app
        /// toasts the sensor's channels together, and needs the type in its TAlertType union.
        /// </summary>
        private void AlertHeldBack(IEnumerable<int> channels, string sensor, bool noneOnFile)
        {
            var why = noneOnFile
                ? "has no correction certificate on file"
                : "correction certificate could not be read - retrying";
            foreach (var channel in channels)
            {
                HW_Device?.RaiseAlert("CorrectionUnavailable",
                    string.Format("Channel {0} not sent - sensor {1} {2}", channel, sensor, why),
                    channel.ToString(System.Globalization.CultureInfo.InvariantCulture));
            }
        }
    }

    #endregion

    #endregion
}
