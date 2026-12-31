using Maba.VCT.Common;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.CommServer.BL.HydraDevices.BLCore;
using Maba.VCT.CommServer.BL.HydraDevices.Device.Calculations;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Events;
using System;
using System.Collections.Generic;
using System.Linq;

namespace Maba.VCT.CommServer.BL.HydraDevices.Device
{
    /// <summary>
    /// Agilent/Keysight 34401A digital multimeter over RS-232 (SCPI).
    /// Verified protocol (2026-07-16, fw 10-5-2): 9600 8-N-1, DTR/DSR, "\r\n".
    /// Sequence: *RST -> *CLS -> SYST:REM (mandatory) -> CONF:&lt;func&gt; -> &lt;func&gt;:RANG:AUTO ON -> READ? loop.
    /// READ? returns a scientific-notation value; 9.9E37 = over-range / open.
    /// See docs/devices/temperature/Agilent-34401A/protocol.md.
    /// </summary>
    public class Agilent34401aBL : CommonBL.BaseBLDevice
    {
        #region CONSTANTS

        public const int STATE_MACHINE__InitSystem = 1;
        public const int STATE_MACHINE__Logs = 2;

        /// <summary>The HardwareBL_Settings family this BL drives, for routing the app's configuration to it.</summary>
        public const string SETTINGS_FAMILY = "Agilent";

        /// <summary>The 34401A has one input; the app knows it as channel 1.</summary>
        internal const int Channel = 1;

        private const string LogTag = "34401A";

        /// <summary>
        /// MBA-1127 (review of #186): the family this BL drives, so a Confirm re-inits the meter (ServerCore marks the
        /// devices of the family it routed to) and a dropped link takes the family off the live list.
        /// </summary>
        public override string SettingsFamily => SETTINGS_FAMILY;

        public CommonBL.SingleState StateMachine_InitSystem { get; private set; }
        public CommonBL.SingleState StateMachine_Logs { get; private set; }
        #endregion

        #region properties

        private readonly HydraCalculations HC;
        private readonly HardwareBL_Settings settings;

        /// <summary>Consecutive failed/empty READ? responses; reset on every good reading.</summary>
        private int _consecutiveFailures;

        /// <summary>Stop re-queueing after this many consecutive failures (resumes on reconnect).</summary>
        private const int MaxConsecutiveFailures = 10;

        /// <summary>
        /// MBA-831: the master's excursions outside its working range, one alert each. Reset by every init, so a
        /// master still outside after a Confirm is reported again.
        /// </summary>
        private readonly MasterWorkRangeMonitor _workRange;

        /// <summary>
        /// MBA-1127: the PRT whose ITS-90 coefficients convert the reading is the sensor the operator associated in
        /// the app, as on the Hydra 2625A and the DAQ-9600 (Nofar, Jira 39477), not a fixed master in the settings
        /// file. Same rules as the DAQ-9600: loaded without blocking a reading, and the operator told once when a
        /// reading is held back for want of a sensor or its coefficients.
        /// </summary>
        private readonly ChannelCertificates _certificates;
        #endregion

        #region ctor

        public Agilent34401aBL(Agilent34401aBLCore parent) : base(parent)
        {
            HC = new HydraCalculations(new ComServerBL.Hydra2.DAL.Calibration.CalibrationRepository());
            _workRange = new MasterWorkRangeMonitor(HC);
            settings = parent.DeviceSettings;
            _certificates = new ChannelCertificates(HC, LogTag, (type, message, channel) => HW_Device?.RaiseAlert(type, message, channel));
            // Review of #186: only a PRT reading is converted; in DC-volts or thermocouple mode an association changes
            // nothing, and fetching its certificate would be a query for nothing.
            settings.Agilent.ChannelMastersChanged += sensors =>
            {
                if (Agilent34401aReadings.RequiresTemperatureConversion(settings.Agilent.Sensor))
                    _certificates.OnAssociated(sensors, needCoefficients: true);
            };
        }

        #endregion

        #region overridden from CommonBL.BaseBLDevice

        protected override CommonBL.SingleState[] OnCreateStates()
        {
            // MBA-1127: says "a 34401A is the thing being driven here", so the app's configuration and its sensor
            // association reach this family although the meter's MABA id is in no Masters list (see
            // HardwareBL_Settings.ApplyWebSocketConfig).
            HardwareBL_Settings.RegisterActiveFamily(SETTINGS_FAMILY);

            // MBA-967: the operator's first Confirm arrives before the meter is identified and is held; applied
            // here, before the certificates are loaded, so the first init already uses the operator's sensor.
            var held = settings.ApplyPendingWebSocketConfig(SETTINGS_FAMILY, DateTime.UtcNow, out var ambiguous);
            if (held != null)
                Libs.Trace.Tracer.Info("[WS->HW] Applied the configuration received before the 34401A was identified: {0}", held);
            else if (ambiguous != null)
                Libs.Trace.Tracer.Info("[WS->HW] Configurations for loggers {0} were held before any device was identified; " +
                                       "cannot tell which is this one, so none was applied. Using the current settings until the next Confirm.", ambiguous);

            // Review of #186: the init waits for these queries, so only when a reading will be converted (PRT mode)
            if (Agilent34401aReadings.RequiresTemperatureConversion(settings.Agilent.Sensor))
                _certificates.LoadForInit(settings.Agilent.Masters, settings.Agilent.ChannelMasters);
            _workRange.Reset();

            if (this.StateMachine_InitSystem == null)
            {
                this.StateMachine_InitSystem = new CommonBL.SingleState(STATE_MACHINE__InitSystem, "Init System")
                {
                    Action_DoWork = StateWork__InitSystem
                };
            }

            if (this.StateMachine_Logs == null)
            {
                this.StateMachine_Logs = new CommonBL.SingleState(STATE_MACHINE__Logs, "Logs")
                {
                    Action_DoWork = StateWork__Logs
                };
            }

            this.StateMachine_InitSystem.IsActive = true;
            this.StateMachine_Logs.IsActive = true;

            var states = new CommonBL.SingleState[]
            {
                this.StateMachine_InitSystem,
                this.StateMachine_Logs,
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
                    return false;
                case DeviceSteps.Close:
                    return true;
            }
            return false;
        }

        public override void OnEvent(DeviceEventArgs e)
        {
            base.OnEvent(e);
        }

        #endregion

        #region state machine :: InitSystem (verified 34401A sequence)

        private CommonBL.SingleState.StepWorkResponses StateWork__InitSystem(CommonBL.SingleState singleState)
        {
            var req = new InitSystemRequest();

            switch (singleState.CurrentStep)
            {
                case 0: // *RST
                    req.Packet = Common.HydraProtocolHelper.Build_ResetPacket(false);
                    HW_Device.Reset(req);
                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
                case 1: // *CLS
                    req.Packet = Common.HydraProtocolHelper.buildClearBuffer();
                    HW_Device.Reset(req);
                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
                case 2: // SYST:REM — mandatory over RS-232 (else error 550 "Command not allowed in local")
                    req.Packet = Common.HydraProtocolHelper.Build_RemotePacket();
                    HW_Device.Reset(req);
                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
                case 3: // CONF:<func>  (VOLT:DC / RES / FRES per settings.Agilent.Sensor)
                    req.Packet = Common.HydraProtocolHelper.Build_Configuration(settings.Agilent.Sensor);
                    HW_Device.Reset(req);
                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
                case 4: // <func>:RANG:AUTO ON
                    req.Packet = Common.HydraProtocolHelper.Build_AutoRange(settings.Agilent.Sensor);
                    HW_Device.Reset(req);
                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
            }

            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        #endregion

        #region state machine :: Logs (READ? acquisition loop)

        private CommonBL.SingleState.StepWorkResponses StateWork__Logs(CommonBL.SingleState singleState)
        {
            switch (singleState.CurrentStep)
            {
                case 0:
                    var req = new LogsRequest(LogsRequest.LogCommands.GetLogs);
                    req.Packet = Common.HydraProtocolHelper.Build_ReadValue(); // "READ?"
                    HW_Device.GetLogs(req, ReadValueCallback);
                    return CommonBL.SingleState.StepWorkResponses.Skip2NextStep;
            }
            return CommonBL.SingleState.StepWorkResponses.StateFinished;
        }

        private void ReadValueCallback(LogsResponse response)
        {
            try
            {
                // Only broadcast a genuine reading: a successful response that carries a value which
                // is not the 34401A over-range / open sentinel (empty responses must not become 0).
                if (response != null && response.Result &&
                    response.Measurements != null && response.Measurements.Count > 0)
                {
                    _consecutiveFailures = 0;
                    var raw = response.Measurements[0];
                    if (!Agilent34401aReadings.IsOverload(raw))
                    {
                        var value = raw;
                        var sensor = settings.Agilent.Sensor;

                        // RTD/FRTD: convert the measured resistance to temperature (°C) with the PRT's coefficients.
                        if (Agilent34401aReadings.RequiresTemperatureConversion(sensor))
                        {
                            var prt = ChannelCertificates.SensorFor(Channel, settings.Agilent.ChannelMasters, settings.Agilent.Masters);
                            // No sensor, or no usable coefficients (MBA-831): no temperature, so nothing is sent
                            // rather than a number the app would plot. The finally still queues the next READ?.
                            var celsius = double.NaN;
                            var holdBack = HoldWhileLoading(_certificates, prt) ?? ConvertPrt(HC, raw, prt, out celsius);
                            if (holdBack.HasValue)
                            {
                                _certificates.ReportHeldBack(new Dictionary<int, ChannelCertificates.HeldBack>
                                {
                                    [Channel] = new ChannelCertificates.HeldBack(prt, holdBack.Value),
                                });
                                return;
                            }
                            value = celsius;
                            ReportWorkRange(prt, value);
                        }

                        HW_Device.BroadcastAllMeasurements(new List<int> { 1 }, new List<double> { value });
                    }
                }
                else
                {
                    _consecutiveFailures++;
                }
            }
            finally
            {
                RequestNextReading();
            }
        }

        /// <summary>
        /// MBA-1127 (review of #186): the reading waits, unalerted, while <paramref name="prt"/>'s coefficients are
        /// being fetched or retried - an association made mid-run must not be told "no coefficients on file" before
        /// the database answered. Null when they are loaded or the database answered (ConvertPrt then decides).
        /// </summary>
        internal static ChannelCertificates.HoldReason? HoldWhileLoading(ChannelCertificates certificates, string prt)
        {
            if (string.IsNullOrWhiteSpace(prt)) return null;
            return certificates.EnsureCoefficients(prt) == ChannelCertificates.CoefficientsState.Pending
                ? ChannelCertificates.HoldReason.CoefficientsLoading
                : (ChannelCertificates.HoldReason?)null;
        }

        /// <summary>
        /// MBA-1127: ohms to °C with <paramref name="prt"/>'s ITS-90 coefficients. Null when converted; otherwise why
        /// the reading is held back: no sensor associated (and none in the settings file), no coefficients on file
        /// for it, or coefficients that cannot convert this resistance (open or shorted probe).
        /// </summary>
        internal static ChannelCertificates.HoldReason? ConvertPrt(HydraCalculations hc, double ohms, string prt, out double celsius)
        {
            celsius = double.NaN;
            if (string.IsNullOrWhiteSpace(prt)) return ChannelCertificates.HoldReason.NoSensor;

            var converted = hc.CalcConversionUnits(ohms, HydraCalculations.ConversionUnits.Ohm,
                                                   HydraCalculations.ConversionUnits.Celsius, prt);
            if (converted.Item2 == ComServerBL.Hydra2.DAL.Calibration.CalibrationRepository.ResultStatus.WrongValue)
                return Daq9600BL.PtWrongValueReason(hc.HasSensorCoefficients(prt));

            celsius = converted.Item1;
            return null;
        }

        /// <summary>
        /// MBA-831: warns when the master reads outside its working range, where its ITS-90 coefficients are
        /// not valid (21-290 would be off by about 87 degC at 100 degC, Jira 38168). The reading is still sent:
        /// Nofar asked to warn and keep working (Jira 38172). One OutOfRange alert and one server.log line per
        /// excursion (MasterWorkRangeMonitor); coming back inside is logged only, since the app pairs DataRestored
        /// with disconnects.
        /// </summary>
        private void ReportWorkRange(string masterId, double celsius)
        {
            var change = _workRange.Observe(masterId, celsius, out var range);
            var value = celsius.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture);

            if (change == 0)
            {
                Libs.Trace.Tracer.Info("[34401A] master '{0}' back inside its working range ({1}) at {2} degC (MBA-831)",
                    masterId, range, value);
                return;
            }
            if (change == MasterWorkRangeMonitor.NoChange)
                return;

            // ASCII in server.log (root CLAUDE.md); the degree sign only in the text the app shows
            Libs.Trace.Tracer.Info("[34401A] master '{0}' reads {1} degC, outside its working range ({2}) (MBA-831)",
                masterId, value, range);
            var message = string.Format(System.Globalization.CultureInfo.InvariantCulture,
                "Master {0} reads {1} °C, outside its working range ({2}) - the temperature may be wrong",
                masterId, value, range?.Replace(" degC", " °C"));
            HW_Device?.RaiseAlert(change < 0 ? "OutOfRange_Low" : "OutOfRange_High", message, "1");
        }


        /// <summary>
        /// Queues the next READ?. A single bad/empty read (or an overload) must not stop acquisition,
        /// but we stop re-queueing once the device is gone or keeps failing — otherwise the callback
        /// chain would pile unbounded requests onto a disconnected instrument's queue.
        /// </summary>
        private void RequestNextReading()
        {
            if (HW_Device == null || !HW_Device.IsConnected)
                return;

            if (_consecutiveFailures >= MaxConsecutiveFailures)
            {
                Libs.Trace.Tracer.Info(
                    "[34401A] {0} consecutive failed reads on {1} - stopping acquisition until reconnect.",
                    _consecutiveFailures, HW_Device.SN);
                return;
            }

            var next = new LogsRequest(LogsRequest.LogCommands.GetLogs);
            next.Packet = Common.HydraProtocolHelper.Build_ReadValue();
            HW_Device.GetLogs(next, ReadValueCallback);
        }

        #endregion
    }
}
