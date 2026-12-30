using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using Maba.VCT.Common;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;


namespace Maba.VCT.CommServer.CommonBL
{
    /// <summary>
    /// Base class for a single device's business logic. Subclasses describe the instrument as an
    /// ordered set of <see cref="SingleState"/> steps returned from OnCreateStates (e.g.
    /// reset → configure → acquire); the base runs them on the server timer and exposes the
    /// device host as HW_Device. See docs/architecture.md.
    /// </summary>
    public abstract class BaseBLDevice : Core.Device.IDeviceBL
    {
        #region enums
        public enum DeviceSteps
        {
            Start,
            Routine,
            Close
        }

        #endregion

        #region members

        private int States_CurrentIndex = 0;
        private int States_Count = 0;

        private SingleState[] States = null;
        #endregion

        #region properties

        public IBLCore Parent { get; private set; }
        public Core.Device.HardwareDeviceHost HW_Device { get; private set; }
        public Core.Device.WebSocketDeviceHost WS_Device { get; private set; }
        public DeviceSteps CurrentStep { get; private set; } = DeviceSteps.Start;

        /// <summary>MBA-974: no settings family by default; a BL that registers one (e.g. Hydra2DeviceBL) overrides this.</summary>
        public virtual string SettingsFamily => null;

        /// <summary>
        /// MBA-1129: the SN of the device this BL drives ("FLUKE,2625A_0021337"), set by its core as it is made,
        /// before it starts - so its first init already knows which unit's setup to read. Null for a BL made by hand.
        /// </summary>
        public string UnitSn { get; internal set; }
        #endregion

        #region ctor

        public BaseBLDevice(IBLCore parent)
        {
            Parent = parent;
        }

        #endregion

        #region private methods

        private void Step__Routine_Work()
        {
            DateTime now = DateTime.UtcNow;

            for (int i = 0; i < States_Count; i++)
            {
                States[i].DoWork(now);
            }
        }

        private void Step__Start_Work()
        {
            DateTime now = DateTime.UtcNow;
            var state = States[States_CurrentIndex];

            //VCT.Libs.Trace.Tracer.Info($"Device #{this.VCT_Device.SN} - [Step__Start_Work] - [{state.State}:{state.Name}]");

            state.DoWork(now);

            if (state.StateMode == SingleState.StateModes.CyclePending)
            {
                //when arrived last state - go to next Step
                States_CurrentIndex++;

                if (States_CurrentIndex >= States_Count)
                {
                    if (OnStepStart(DeviceSteps.Routine))
                    {
                        VCT.Libs.Trace.Tracer.Info($"Device #{this.HW_Device.SN} - [Step__Routine_Work]");

                        //go to next step
                        CurrentStep = DeviceSteps.Routine;
                    }
                    else
                    {
                        CurrentStep = DeviceSteps.Close;

                        //disconnect VCT device as we done with this device.
                        //To see you next connection...
                        //this.VCT_Device.Disconnect();
                    }
                }
            }
        }

        #endregion

        #region IDeviceBL members

        public bool OnConnection(bool state)
        {
            if (state)
            {
                //VCT.Libs.Trace.Tracer.Info($"Device #{this.VCT_Device.SN} - [Start {this.GetType().Name} BL]");

                //reset step
                CurrentStep = DeviceSteps.Start;
                States_CurrentIndex = 0;

                this.States = OnCreateStates();

                //create states array if none..
                if (this.States == null || this.States.Length == 0)
                {
                    this.States = new SingleState[]
                    {
                            new SingleState(0)
                            {
                                 DefaultTimeOut = TimeSpan.FromSeconds(1),
                            }
                    };
                }

                this.States_Count = States.Length;

                //reset states array
                for (int i = 0; i < States_Count; i++)
                {
                    States[i].ResetState();
                }
            }

            return true;
        }

        public virtual void OnEvent(DeviceEventArgs e)
        {
        }

        public void OnTimer()
        {
            if (this.HW_Device != null && HW_Device.IsConnected)
            {
                switch (CurrentStep)
                {
                    case DeviceSteps.Start:
                        Step__Start_Work();
                        break;
                    case DeviceSteps.Routine:
                        Step__Routine_Work();
                        break;
                    default:
                    case DeviceSteps.Close:
                        //do nothing!!
                        break;
                }
            }
        }

        /// <summary>
        /// Whether a reading identical to the one before it means this instrument has stalled.
        /// True for anything that measures - noise alone moves the last digits, so a repeat is the
        /// same buffered entry being read again. False for a source, which is meant to report the
        /// setpoint it was given for as long as nobody changes it. See
        /// HardwareDeviceHost.StaleDataDetectionEnabled (MBA-962).
        /// </summary>
        protected virtual bool DetectsStaleData { get { return false; } }

        public void Start(IDeviceHost device)
        {
            if (device is HardwareDeviceHost host)
            {
                OnConnection(true);
                HW_Device = host;
                HW_Device.BL = this;

                // After the assignment, deliberately: OnConnection above runs OnCreateStates while
                // HW_Device is still null, so anything that configures the host has to happen here.
                HW_Device.StaleDataDetectionEnabled = DetectsStaleData;
            }
            else
            {
                WS_Device = (WebSocketDeviceHost)device;
                WS_Device.BL = this;
            }
        }

        public void Disconnect()
        {

        }

        /// <summary>MBA-967: nothing to stop by default; a BL that scans (Hydra2DeviceBL) overrides this.</summary>
        public virtual bool CanStopScanning => false;

        /// <summary>MBA-967: nothing to stop by default; a BL that scans (Hydra2DeviceBL) overrides this.</summary>
        public virtual bool StopScanning(string reason)
        {
            return false;
        }

        #endregion

        /// <summary>
        /// MBA-967: parks the state machine so the timer runs no further state - an init that was
        /// half way through does not go on to start a polling loop. Only <see cref="OnConnection"/>
        /// (true) starts it again. Called on the device tick thread, like OnTimer, so the two never
        /// touch the state array at the same time.
        /// </summary>
        protected void HaltStateMachine()
        {
            CurrentStep = DeviceSteps.Close;
        }

        #region protected/virtual methods

        protected abstract SingleState[] OnCreateStates();

        protected abstract bool OnStepStart(DeviceSteps step);

        #endregion
    }
}
