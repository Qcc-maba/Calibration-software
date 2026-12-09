using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Maba.VCT.ComLayer
{
    public class Tunnel
    {
        #region Properties

        // TCP tunnel settings
        public int BacklogClients { get; set; } = 5000;
        public string Name { get; set; }
        public string Address { get; set; } = "";
        public int[] Ports { get; set; }
        public string SettingsName { get; set; } = "";

        // Serial tunnel settings (set SerialPortName to enable serial mode, e.g. "COM3")
        public string SerialPortName { get; set; } = null;
        public int SerialBaudRate { get; set; } = 9600;
        public int SerialTimeout { get; set; } = 100;

        // GPIB (IEEE-488) tunnel settings. Set GpibPrimaryAddress >= 0 to enable GPIB mode
        // (via the NI-488.2 driver / a GPIB-USB adapter). GpibBoardIndex is usually 0.
        public int GpibPrimaryAddress { get; set; } = -1;
        public int GpibBoardIndex { get; set; } = 0;

        // VISA / USBTMC tunnel settings. Set VisaResource to enable VISA mode - either a concrete
        // resource string ("USB0::0x2A8D::0x178B::CN59280205::INSTR") or "AUTO" to take the first USB
        // instrument VISA can see. Needs a VISA runtime (NI-VISA with the USB Passport, or the
        // Keysight IO Libraries Suite). This is the only way to reach an instrument whose sole
        // computer port is USB, such as the Keysight EDU-X 1002A oscilloscope.
        public string VisaResource { get; set; } = null;
        public int VisaTimeoutMs { get; set; } = 5000;

        // Network instrument tunnel settings (MBA-1058). Set TcpClientAddress (an IP or a host name) to enable it:
        // the server connects OUT to the instrument's raw SCPI socket, and reconnects on every rediscovery pass
        // while the link is down. The port is whatever the instrument is set to - 5025 is the SCPI convention, the
        // GW Instek DAQ-9600 ships with 3490. Unlike the listening tunnel above (Address/Ports), this one dials.
        public string TcpClientAddress { get; set; } = null;
        public int TcpClientPort { get; set; } = 5025;
        public int TcpConnectTimeoutMs { get; set; } = 3000;

        /// <summary>
        /// True when this tunnel connects out to a network instrument. A method, not a property: VCTSettings saves the
        /// tunnels back to VCT.json on every load, and a property would be written into every station's file.
        /// </summary>
        public bool IsTcpClient()
        {
            return !string.IsNullOrWhiteSpace(TcpClientAddress);
        }

        #endregion

        #region Ctor
        public Tunnel()
        {

        }

        #endregion
    }
}
