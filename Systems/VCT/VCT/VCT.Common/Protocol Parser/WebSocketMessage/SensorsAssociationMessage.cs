using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Maba.VCT.Common.Protocol_Parser.WebSocketMessage
{
    public class SensorsAssociationMessage : BaseMessage
    {
        public string DeviceId { get; set; }
        public string LoggerId { get; set; }
        /// <summary>
        /// MBA-1129: the serial of the logger's unit as the web app has it (MeasurementDevices.SerialNumber), letters
        /// and digits only; null when the app sent none. It tells two units of one model apart.
        /// </summary>
        public string LoggerSerial { get; set; }
        public string BatchId { get; set; }
        public string BatchChannels { get; set; }
        public string Units { get; set; }
        public string Resolution { get; set; }
        public bool SendData { get; set; }
    }

}
