using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.CommonBL;

namespace Maba.VCT.CommServer.BL.HydraDevices.BLCore
{
    /// <summary>
    /// BL core for the Agilent/HP 34401A multimeter ("HEWLETT-PACKARD,34401A,..."). Claimed by the MODEL
    /// token: <c>HardwareDeviceHost.IsHp34401a</c> gives it the SN "34401A". It used to claim the vendor token
    /// "HEWLETT", which took every HP instrument except the 53181A (MBA-1127, PR #169 review).
    /// See docs/devices/temperature/Agilent-34401A/protocol.md.
    /// </summary>
    public class Agilent34401aBLCore : BaseBLCore
    {
        protected override string DeviceIdToken
        {
            get { return "34401A"; }
        }

        protected override BaseBLDevice CreateDeviceBL()
        {
            return new Agilent34401aBL(this);
        }
    }
}
