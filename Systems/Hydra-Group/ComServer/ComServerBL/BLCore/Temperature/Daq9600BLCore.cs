using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.CommonBL;

namespace Maba.VCT.CommServer.BL.HydraDevices.BLCore
{
    /// <summary>
    /// BL core for the GW Instek DAQ-9600 (MBA-1058). HardwareDeviceHost names the instrument "DAQ-9600_&lt;serial&gt;"
    /// (one BL per unit; the token below is contained in it) when its *IDN? reply carries both the vendor and the
    /// model ("GWInstek,DAQ-9600,GEY150853,M1.07_S1.02"), ahead of the vendor-wide "Instek" branch, so the old
    /// <c>InstekBLCore</c> never claims it.
    /// <para>
    /// Two units on one station get a BL each. They share the Daq9600 settings family until one of them is configured
    /// by serial while the other is live (MBA-1129); from then on each unit keeps its own copy of the setup, and a
    /// Confirm reaches only its own unit.
    /// </para>
    /// See docs/devices/temperature/GW-Instek-DAQ-9600/protocol.md.
    /// </summary>
    public class Daq9600BLCore : BaseBLCore
    {
        protected override string DeviceIdToken
        {
            get { return "DAQ-9600"; }
        }

        protected override BaseBLDevice CreateDeviceBL()
        {
            return new Daq9600BL(this, null);
        }

        /// <summary>Each unit's BL logs under its own SN ("DAQ-9600_GEY150853"), so two units' lines can be told apart.</summary>
        protected override BaseBLDevice CreateDeviceBL(string sn)
        {
            return new Daq9600BL(this, sn);
        }
    }
}
