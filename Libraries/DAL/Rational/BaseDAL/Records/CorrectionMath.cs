using System;
using System.Collections.Generic;

namespace Maba.DAL.BaseDAL.Records
{
    /// <summary>Where a corrected value lies against its certificate. Same numbers as CalibrationRepository.ResultStatus.</summary>
    public enum CorrectionStatus
    {
        OK = 0,
        LowValue = 1,
        HighValue = 2,
        WrongValue = 3,
    }

    /// <summary>
    /// MBA-1012: the correction arithmetic itself, with no database and no cache - one function used by
    /// the live path (CalibrationRepository, HydraCalculations) and by VCT when it serves a reading from
    /// the session journal with the certificate recorded there. Moved here unchanged, so a reading served
    /// from the journal is the number the live path showed.
    /// </summary>
    public static class CorrectionMath
    {
        /// <summary>
        /// A reading corrected with a temperature certificate table (rows sorted by temperature):
        /// linear interpolation of the deviation between the two surrounding points; below or above the
        /// table, the end point's deviation. 9999 / WrongValue for an empty table.
        /// </summary>
        public static Tuple<double, CorrectionStatus> TemperatureTable(IList<CorrectionValues> sortedList, double value)
        {
            if (sortedList == null || sortedList.Count == 0)
            {
                return new Tuple<double, CorrectionStatus>(9999, CorrectionStatus.WrongValue);
            }

            var minTemp = sortedList[0].TemperatureValue;
            var maxTemp = sortedList[sortedList.Count - 1].TemperatureValue;

            if (value < minTemp)
            {
                return new Tuple<double, CorrectionStatus>(value - sortedList[0].Deviation, CorrectionStatus.LowValue);
            }
            if (value > maxTemp)
            {
                return new Tuple<double, CorrectionStatus>(value - sortedList[sortedList.Count - 1].Deviation, CorrectionStatus.HighValue);
            }

            for (int c = 0; c < sortedList.Count - 1; c++)
            {
                if (value == sortedList[c].TemperatureValue)
                {
                    return new Tuple<double, CorrectionStatus>(value - sortedList[c].Deviation, CorrectionStatus.OK);
                }
                // Linear interpolation between two surrounding points
                if (sortedList[c].TemperatureValue < value && sortedList[c + 1].TemperatureValue > value)
                {
                    var y31 = sortedList[c + 1].Deviation - sortedList[c].Deviation;
                    var x31 = sortedList[c + 1].TemperatureValue - sortedList[c].TemperatureValue;
                    var x21 = value - sortedList[c].TemperatureValue;
                    var deviation = ((y31 / x31) * x21) + sortedList[c].Deviation;
                    return new Tuple<double, CorrectionStatus>(value - deviation, CorrectionStatus.OK);
                }
            }

            if (value == sortedList[sortedList.Count - 1].TemperatureValue)
            {
                // As it always was: the deviation itself, not value - deviation. Kept so the journal
                // serves what the live path shows; see the MBA-1012 PR 3 notes.
                return new Tuple<double, CorrectionStatus>(sortedList[sortedList.Count - 1].Deviation, CorrectionStatus.OK);
            }

            return new Tuple<double, CorrectionStatus>(9999, CorrectionStatus.WrongValue);
        }

        /// <summary>
        /// A resistance (ohm) converted to degC per ITS-90 with one sensor's own coefficients. The
        /// reference-function constants are the standard's; RTP, A4, B4, A7, B7, C7 are the sensor's.
        /// 9999 / WrongValue when the result is not a number (a resistance the coefficients cannot convert).
        /// </summary>
        public static Tuple<double, CorrectionStatus> ResistanceToCelsiusIts90(double value, SensorCoefficients coefficients)
        {
            var result = ResistanceToCelsiusIts90Unchecked(value, coefficients);
            if (result.Item2 == CorrectionStatus.OK && (double.IsNaN(result.Item1) || double.IsInfinity(result.Item1)))
                return new Tuple<double, CorrectionStatus>(9999, CorrectionStatus.WrongValue);
            return result;
        }

        private static Tuple<double, CorrectionStatus> ResistanceToCelsiusIts90Unchecked(double value, SensorCoefficients coefficients)
        {
            if (coefficients == null)
                return new Tuple<double, CorrectionStatus>(9999, CorrectionStatus.WrongValue);

            double A4 = coefficients.A4;
            double B4 = coefficients.B4;
            double C7 = coefficients.C7;
            double B7 = coefficients.B7;
            double A7 = coefficients.A7;
            double RTP = coefficients.RTP;

            if (RTP == 0)
                return new Tuple<double, CorrectionStatus>(0, CorrectionStatus.WrongValue);

            var W = Math.Abs(value / RTP);
            double dW;

            if (W <= 1)
            {
                dW = (A4 + B4 * Math.Log(W, Math.E)) * (W - 1);
                double x = (Math.Pow((W - dW), 0.1666666666666667) - 0.65) / 0.35;
                var res = 0.183324722 + 0.240975303 * x + 0.209108771 * Math.Pow(x, 2) + 0.190439972 * Math.Pow(x, 3)
                    + 0.142648498 * Math.Pow(x, 4) + 0.077993465 * Math.Pow(x, 5) + 0.012475611 * Math.Pow(x, 6)
                    - 0.032267127 * Math.Pow(x, 7) - 0.075291522 * Math.Pow(x, 8) - 0.056470670 * Math.Pow(x, 9)
                    + 0.076201285 * Math.Pow(x, 10) + 0.123893204 * Math.Pow(x, 11) - 0.029201193 * Math.Pow(x, 12)
                    - 0.091173542 * Math.Pow(x, 13) + 0.001317696 * Math.Pow(x, 14) + 0.026025526 * Math.Pow(x, 15);
                return new Tuple<double, CorrectionStatus>(273.16 * res - 273.15, CorrectionStatus.OK);
            }
            else
            {
                dW = B7 * Math.Pow(W - 1, 2) + C7 * Math.Pow(W - 1, 3) + A7 * Math.Pow(W - 1, 1);
                var x = (W - dW - 2.64) / 1.64;
                return new Tuple<double, CorrectionStatus>(439.932854 + 472.418020 * x + 37.684494 * Math.Pow(x, 2) + 7.472018 * Math.Pow(x, 3)
                    + 2.920828 * Math.Pow(x, 4) + 0.005184 * Math.Pow(x, 5) - 0.963864 * Math.Pow(x, 6)
                    - 0.188732 * Math.Pow(x, 7) + 0.191203 * Math.Pow(x, 8) + 0.049025 * Math.Pow(x, 9), CorrectionStatus.OK);
            }
        }
    }
}
