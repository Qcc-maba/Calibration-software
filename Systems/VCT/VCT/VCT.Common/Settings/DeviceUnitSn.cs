using System;
using System.Linq;
using System.Text.RegularExpressions;

namespace Maba.VCT.CommServer.BL.HydraDevices.Settings
{
    /// <summary>
    /// MBA-1129: a device's identification SN names its MODEL ("FLUKE,2625A"), and for a family whose units report
    /// their own serial, the UNIT too: model + "_" + serial ("FLUKE,2625A_0021337", "DAQ-9600_GEY150853"). Two units
    /// of one model then get one host, one BL and one journal ref each, instead of the second taking over the first's
    /// link. The serial is the one the instrument reports in *IDN? (a Hydra 2625A reports it once it has been written
    /// with SERIAL; Jira MBA-1129 39430), and the web app matches it to MeasurementDevices.SerialNumber.
    /// <para>
    /// The model is matched only on the part before the serial (<see cref="ModelOf"/>): a serial that happens to
    /// contain a model token ("GEY126250" holds "2625") must not hand the device to the wrong BL core. Only the two
    /// formats below carry a serial; any other SN is all model - PRODIGIT_3111's underscore is part of its name.
    /// </para>
    /// </summary>
    public static class DeviceUnitSn
    {
        public const string Separator = "_";

        /// <summary>MBA-1127: the SN of every HP/Agilent 34401A; with a unit serial "34401A_MY41052233" (MBA-1149).</summary>
        public const string Hp34401aModel = "34401A";

        // FLUKE,<model>_<serial> (Hydra 2625A / 2638A), DAQ-9600_<serial> (MBA-1058) and 34401A_<serial> (MBA-1149)
        private static readonly Regex UnitFormat =
            new Regex(@"^(?<model>FLUKE,[^_,]+|DAQ-9600|34401A)_(?<serial>[A-Za-z0-9]+)$", RegexOptions.CultureInvariant);

        // MBA-1149: a calibration message that is a serial - one token of letters and digits, with at least one digit
        private static readonly Regex CalibrationMessageSerial =
            new Regex(@"^(?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{5,20}$", RegexOptions.CultureInvariant);

        /// <summary>
        /// MBA-1149: the unit serial a 34401A keeps in its calibration message - the reply to <c>CAL:STR?</c>, a quoted
        /// string such as <c>"MY41052233"</c>. MABA writes the unit's manufacturer serial (MeasurementDevices.SerialNumber)
        /// there once, on the bench (Jira MBA-1149 39517). Only a single token of 5 to 20 letters and digits, with at least
        /// one digit, is a serial; anything else is a note and gives null - an empty message, a calibration lab's note
        /// with spaces (21-479 held <c>" 9 JUN 2004 23.9C"</c>), a reply that is not a quoted string, or none.
        /// </summary>
        public static string SerialFromCalibrationMessage(string reply)
        {
            if (reply == null)
                return null;
            var text = reply.Trim();
            if (text.Length < 2 || text[0] != '"' || text[text.Length - 1] != '"')
                return null;
            text = text.Substring(1, text.Length - 2).Trim();
            return CalibrationMessageSerial.IsMatch(text) ? text : null;
        }

        /// <summary>
        /// MBA-1149: the SN of a 34401A from its reply to <c>CAL:STR?</c>: "34401A_MY41052233" when the message holds a
        /// serial (<see cref="SerialFromCalibrationMessage"/>), else the model-only "34401A" it always had.
        /// </summary>
        public static string Hp34401aSn(string calibrationMessageReply)
        {
            var serial = SerialFromCalibrationMessage(calibrationMessageReply);
            return serial == null ? Hp34401aModel : Hp34401aModel + Separator + serial;
        }

        /// <summary>
        /// The SN of a Fluke instrument from its *IDN? reply "FLUKE,&lt;model&gt;,&lt;serial&gt;,&lt;firmware&gt;":
        /// "FLUKE,2625A" when the serial is missing or all zeros (a 2625A whose serial was never written answers 0),
        /// else "FLUKE,2625A_0021337". Only letters and digits of the serial are kept, so the SN cannot carry a comma
        /// into the E,SN,... packet or the WebSocket line. Null when the reply has no model field.
        /// </summary>
        public static string FlukeSn(string identificationReply)
        {
            var parts = (identificationReply ?? "").Trim().Split(',');
            if (parts.Length < 2)
                return null;

            var model = string.Concat(parts[0].Trim(), ",", parts[1].Trim());
            var serial = parts.Length > 2 ? new string(parts[2].Where(char.IsLetterOrDigit).ToArray()) : "";
            return IsNoSerial(serial) ? model : model + Separator + serial;
        }

        /// <summary>True for an empty serial or one of zeros only - "no serial" in *IDN?.</summary>
        public static bool IsNoSerial(string serial)
        {
            return string.IsNullOrEmpty(serial) || serial.All(c => c == '0');
        }

        /// <summary>The model part of an SN: "FLUKE,2625A" for "FLUKE,2625A_0021337"; any other SN unchanged.</summary>
        public static string ModelOf(string sn)
        {
            if (string.IsNullOrEmpty(sn))
                return sn;
            var m = UnitFormat.Match(sn);
            return m.Success ? m.Groups["model"].Value : sn;
        }

        /// <summary>The unit serial in an SN ("0021337"), or null when the SN names the model only.</summary>
        public static string SerialOf(string sn)
        {
            if (string.IsNullOrEmpty(sn))
                return null;
            var m = UnitFormat.Match(sn);
            return m.Success ? m.Groups["serial"].Value : null;
        }

        /// <summary>
        /// A serial as the web app and the database write it, for comparing with the one a device reports: letters
        /// and digits only, upper case, leading zeros dropped ("GEY 150853" = "GEY150853", "0021337" = "21337").
        /// Null for no serial.
        /// </summary>
        public static string NormalizeSerial(string serial)
        {
            if (serial == null)
                return null;
            var s = new string(serial.Where(char.IsLetterOrDigit).ToArray()).ToUpperInvariant().TrimStart('0');
            return s.Length == 0 ? null : s;
        }

        /// <summary>Whether two serials name the same unit (<see cref="NormalizeSerial"/>); never for a missing one.</summary>
        public static bool SameSerial(string a, string b)
        {
            var na = NormalizeSerial(a);
            return na != null && string.Equals(na, NormalizeSerial(b), StringComparison.Ordinal);
        }
    }
}
