using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.CommonBL;

namespace Maba.VCT.CommServer.BL.HydraDevices.BLCore
{
    /// <summary>
    /// BL core for the HP 53181A frequency counter, reached over GPIB.
    /// <para>
    /// Claimed by the MODEL token, not the vendor: the counter answers
    /// "HEWLETT-PACKARD,53181A,0,3703", the same vendor as the 34401A multimeter and every other HP
    /// instrument. <c>HardwareDeviceHost.handlePacket</c> gives this model the SN "53181A" (and the 34401A
    /// "34401A", MBA-1127) so no two HP instruments share an SN.
    /// </para>
    /// See docs/devices/electronics/HP-53181A/protocol.md.
    /// </summary>
    public class Hp53181aBLCore : BaseBLCore
    {
        protected override string DeviceIdToken
        {
            get { return "53181A"; }
        }

        protected override BaseBLDevice CreateDeviceBL()
        {
            return new Hp53181aBL(this);
        }
    }
}
