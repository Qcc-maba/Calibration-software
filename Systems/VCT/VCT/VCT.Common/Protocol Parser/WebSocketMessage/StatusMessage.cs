namespace Maba.VCT.Common.Protocol_Parser.WebSocketMessage
{
    public class StatusMessage : BaseMessage
    {
        public string Value { get; set; }
        public string DeviceID { get; set; }
        /// <summary>
        /// MBA-1129: the serial of the logger's unit as the web app has it (MeasurementDevices.SerialNumber), letters
        /// and digits only; null when the app sent none. It tells two units of one model apart.
        /// </summary>
        public string LoggerSerial { get; set; }
    }
}
