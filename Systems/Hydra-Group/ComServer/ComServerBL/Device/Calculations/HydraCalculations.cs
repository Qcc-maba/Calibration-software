using ComServerBL.Hydra2.DAL.Calibration;
using Maba.DAL.BaseDAL.Records;
using Maba.VCT.Common;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.Common.Calibration_results;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading.Tasks;

namespace Maba.VCT.CommServer.BL.HydraDevices.Device.Calculations
{
    public class HydraCalculations
    {
        #region Enum

        public enum ConversionUnits
        {
            Kelvin,
            Celsius,
            Fahrenheit,
            Rankine,
            Millivolt,
            Ohm,
        }

        #endregion

        #region Members

        private readonly CalibrationRepository _repository;
        /// <summary>Masters already logged as having no ITS-90 coefficients, so a run logs each once.</summary>
        private readonly HashSet<string> _warnedNoCoefficients = new HashSet<string>();
        public CalibrationResults CalibrationResult { get; set; }

        #endregion

        #region Ctor

        public HydraCalculations(CalibrationRepository repository)
        {
            _repository = repository;
            CalibrationResult = new CalibrationResults();
        }

        #endregion

        #region Data Loading (delegates to DAL)

        public Task<bool> Init(List<string> masters)
        {
            return _repository.InitMasters(masters);
        }

        public Task<bool> LoadCorrectionValues(string procedureName, string parameterName, string loggerName)
        {
            return _repository.LoadCorrectionValues(procedureName, parameterName, loggerName);
        }

        public Tuple<double, CalibrationRepository.ResultStatus> CalcDeviationForTemperature(double value, string sensorID)
        {
            return _repository.CalcDeviationForTemperature(value, sensorID);
        }

        /// <summary>MBA-1007: whether <paramref name="sensorID"/>'s correction certificate is loaded.</summary>
        public bool HasCorrectionValues(string sensorID)
        {
            return _repository.HasCorrectionValues(sensorID);
        }

        /// <summary>MBA-1012: the loaded certificate rows of <paramref name="sensorID"/>, or null.</summary>
        public List<CorrectionValues> GetCorrectionValues(string sensorID)
        {
            return _repository.GetCorrectionValues(sensorID);
        }

        /// <summary>MBA-1007: whether the database answered that <paramref name="sensorID"/> has no certificate (not merely failed to say).</summary>
        public bool IsKnownToHaveNoCorrections(string sensorID)
        {
            return _repository.IsKnownToHaveNoCorrections(sensorID);
        }

        /// <summary>MBA-1007: forgets a "no certificate on file" answer, so the next load asks again.</summary>
        public void ForgetNoCorrectionsOnFile(string sensorID)
        {
            _repository.ForgetNoCorrectionsOnFile(sensorID);
        }

        #endregion

        #region Process Results

        public void ProcessResults(LogsResponse response, HardwareBL_DeviceType DeviceType)
        {
            Sample s = null;
            Tuple<double, CalibrationRepository.ResultStatus> results = null;
            if (response == null || DeviceType == null || DeviceType.Sensor == null)
            {
                Trace.WriteLine("ProcessResults: response or DeviceType is null");
                return;
            }

            if (response.Measurements == null || response.Measurements.Count == 0)
            {
                Trace.WriteLine("ProcessResults: no measurements");
                return;
            }

            string masterID = DeviceType.Masters?.FirstOrDefault();
            if (string.IsNullOrEmpty(masterID))
            {
                Trace.WriteLine("ProcessResults: no master configured for device");
                return;
            }

            switch (DeviceType.Sensor.MeasureType)
            {
                case SensorType.MeasureTypes.None:
                    break;
                case SensorType.MeasureTypes.TEMP:
                    for (int i = 0; i < response.Measurements.Count; i++)
                    {
                        results = _repository.CalcDeviationForTemperature(response.Measurements[i], masterID);
                        s = new Sample(results.Item1, response.Measurements[i], (int)results.Item2, DeviceType.Channels[i], Sample.Units.Celsius);
                        CalibrationResult.MasterValues.Add(s);
                    }
                    break;
                case SensorType.MeasureTypes.VDC:
                    for (int i = 0; i < response.Measurements.Count; i++)
                    {
                        results = CalcResistanceToTemperatureITS90(masterID, response.Measurements[i]);
                        s = new Sample(results.Item1, response.Measurements[i], (int)results.Item2, DeviceType.Channels[i], Sample.Units.Celsius);
                        CalibrationResult.MasterValues.Add(s);
                    }
                    break;
                case SensorType.MeasureTypes.Resistance:
                    break;
                case SensorType.MeasureTypes.Dew:
                    if (response.Measurements.Count % 2 != 0)
                    {
                        results = _repository.CalcDeviationForTemperature(response.Measurements[response.Measurements.Count - 1], masterID);
                        s = new Sample(results.Item1, response.Measurements[0], (int)results.Item2, DeviceType.Channels[0], Sample.Units.Celsius);
                        CalibrationResult.MasterValues.Add(s);
                    }
                    else
                    {
                        results = _repository.CalcDeviationForTemperature(response.Measurements[response.Measurements.Count - 1], masterID);
                        var Pdry = CalcDewPointDeviation(results.Item1);
                        var PDew = CalcDewPointDeviation(response.Measurements[1]);
                        var HumidityPercent = (PDew.Item1 / Pdry.Item1) * 100;
                        s = new Sample(results.Item1, response.Measurements[0], (int)results.Item2, DeviceType.Channels[0], Sample.Units.Celsius, response.Measurements[1], Sample.Units.Humidity, HumidityPercent);
                        CalibrationResult.MasterValues.Add(s);
                    }
                    break;
                case SensorType.MeasureTypes.Humidity:
                    if (response.Measurements.Count < 2)
                    {
                        Trace.WriteLine("ProcessResults: Humidity requires at least 2 measurements");
                        break;
                    }
                    var temp = _repository.CalcDeviationForTemperature(response.Measurements[0], masterID);
                    var hum = _repository.CalcDeviationForTemperatureAndHumidity(temp.Item1, response.Measurements[1], masterID);
                    s = new Sample(temp.Item1, response.Measurements[0], (int)temp.Item2, DeviceType.Channels[0], Sample.Units.Celsius, hum.Item1, Sample.Units.Humidity, double.NaN);
                    CalibrationResult.MasterValues.Add(s);
                    break;
                default:
                    break;
            }

            if (s != null && s.Alert != 3)
            {
                CalibrationResult.CalcStability();
                CalibrationResult.CalcUniformity();
            }

            Trace.WriteLine(string.Format("Number of samples received: {0}", CalibrationResult.MasterValues.Count));
        }

        #endregion

        #region Pure Calculations (no DB dependency)

        public Tuple<double, CalibrationRepository.ResultStatus> CalcDewPointDeviation(double value)
        {
            double P = 0;

            if (value >= 0.01 && value <= 100)
            {
                P = Math.Exp(16.635794 - 6096.9385 / (value + 273.15) - 0.02711193 * (value + 273.15) + 0.00001673952 * Math.Pow(value + 273.15, 2) + 2.433502 * Math.Log(Math.E, (value + 273.15)));
            }
            else if (value < 0.01 && value > -100)
            {
                P = Math.Exp(24.7219 - 6024.5282 / (value + 273.15) + 0.010613868 * (value + 273.15) - 0.000013198825 * Math.Pow(value + 273.15, 2) - 0.49382577 * Math.Log(Math.E, (value + 273.15)));
            }
            else
            {
                return new Tuple<double, CalibrationRepository.ResultStatus>(P, CalibrationRepository.ResultStatus.WrongValue);
            }

            return new Tuple<double, CalibrationRepository.ResultStatus>(P, CalibrationRepository.ResultStatus.OK);
        }

        /// <summary>Whether <paramref name="masterID"/> has ITS-90 coefficients loaded (MBA-1058: tells "none on file"
        /// apart from a resistance they could not convert, which both answer WrongValue).</summary>
        public bool HasSensorCoefficients(string masterID)
        {
            return _repository.TryGetSensorCoefficients(masterID, out _);
        }

        /// <summary>MBA-1012: the loaded ITS-90 coefficients of <paramref name="masterID"/>, or null.</summary>
        public SensorCoefficients GetSensorCoefficients(string masterID)
        {
            return _repository.TryGetSensorCoefficients(masterID, out var coefficients) ? coefficients : null;
        }

        /// <summary>
        /// Converts the master's reading (ohms) to degrees Celsius per ITS-90, with that master's own
        /// coefficients - loaded by Init from dbo.GetSensorCoefficients (MBA-816, MBA-831).
        /// </summary>
        /// <remarks>
        /// Until MBA-831 every precision sensor was converted with sensor 21-214's coefficients,
        /// hard-coded here. A master with no coefficients on file is now refused - 9999 and
        /// WrongValue, as CalcDeviationForTemperature answers for a master with no correction table -
        /// because another sensor's coefficients give a plausible temperature that is wrong.
        /// Coefficients saved after Init are picked up by the next one (Confirm, or a reconnect).
        /// </remarks>
        public Tuple<double, CalibrationRepository.ResultStatus> CalcResistanceToTemperatureITS90(string masterID, double value)
        {
            if (!_repository.TryGetSensorCoefficients(masterID, out var coefficients))
            {
                bool firstTime;
                lock (_warnedNoCoefficients)
                    firstTime = _warnedNoCoefficients.Add(masterID ?? string.Empty);
                // Tracer, not Trace.WriteLine: nothing listens to Trace on a station, and this is the
                // line an operator needs in logs\server.log to see why the readings stopped.
                if (firstTime)
                    Libs.Trace.Tracer.Info("[ITS-90] master '{0}' has no ITS-90 coefficients on file - its readings are not converted (MBA-831)", masterID);
                return new Tuple<double, CalibrationRepository.ResultStatus>(9999, CalibrationRepository.ResultStatus.WrongValue);
            }

            return ResistanceToTemperatureITS90(value, coefficients);
        }

        /// <summary>
        /// MBA-831: where a converted temperature lies against the master's working range - 0 inside it, or
        /// when the master has no coefficients or no range on file; -1 below; +1 above. Outside the range
        /// the master's coefficients can be off by degrees, so the reading is shown with a warning
        /// (Nofar, Jira 38172: warn and keep working). <paramref name="range"/> is the range as text.
        /// </summary>
        public int CompareToMasterWorkRange(string masterID, double celsius, out string range, double insideMargin = 0)
        {
            range = null;
            if (!_repository.TryGetSensorCoefficients(masterID, out var coefficients))
                return 0;
            range = coefficients.WorkRangeText("degC");
            return coefficients.CompareToWorkRange(celsius, insideMargin);
        }

        /// <summary>
        /// The ITS-90 conversion itself, for one sensor's coefficients.
        /// </summary>
        /// <remarks>
        /// Two kinds of constants appear here, and only one of them belongs in code.
        ///
        /// The REFERENCE-FUNCTION constants - the polynomial coefficients below (0.183324722 ...,
        /// 439.932854 ...), 273.16, and the 0.65/0.35 and 2.64/1.64 scalings - are defined by the
        /// ITS-90 standard itself. They are the same for every sensor and never change, so they are
        /// hard-coded on purpose.
        ///
        /// RTP, A4, B4, A7, B7 and C7 are NOT ITS-90 constants. They are one sensor's own calibration
        /// results - RTP its resistance at the triple point of water, A4/B4 its deviation function below
        /// 0 degC (W &lt;= 1), A7/B7/C7 above it - and every sensor has its own, stored by MabaID in
        /// dbo.ConversionParameters.
        /// </remarks>
        public static Tuple<double, CalibrationRepository.ResultStatus> ResistanceToTemperatureITS90(double value, SensorCoefficients coefficients)
        {
            // MBA-831 (review of #63): a resistance far outside what the coefficients describe can take W - dW
            // below zero, and the sixth root of a negative number is NaN - which used to go out as an OK reading.
            var result = ResistanceToTemperatureITS90Unchecked(value, coefficients);
            if (result.Item2 == CalibrationRepository.ResultStatus.OK && (double.IsNaN(result.Item1) || double.IsInfinity(result.Item1)))
                return new Tuple<double, CalibrationRepository.ResultStatus>(9999, CalibrationRepository.ResultStatus.WrongValue);
            return result;
        }

        private static Tuple<double, CalibrationRepository.ResultStatus> ResistanceToTemperatureITS90Unchecked(double value, SensorCoefficients coefficients)
        {
            double A4 = coefficients.A4;
            double B4 = coefficients.B4;
            double C7 = coefficients.C7;
            double B7 = coefficients.B7;
            double A7 = coefficients.A7;
            double RTP = coefficients.RTP;

            if (RTP == 0)
                return new Tuple<double, CalibrationRepository.ResultStatus>(0, CalibrationRepository.ResultStatus.WrongValue);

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
                return new Tuple<double, CalibrationRepository.ResultStatus>(273.16 * res - 273.15, CalibrationRepository.ResultStatus.OK);
            }
            else
            {
                dW = B7 * Math.Pow(W - 1, 2) + C7 * Math.Pow(W - 1, 3) + A7 * Math.Pow(W - 1, 1);
                var x = (W - dW - 2.64) / 1.64;
                return new Tuple<double, CalibrationRepository.ResultStatus>(439.932854 + 472.418020 * x + 37.684494 * Math.Pow(x, 2) + 7.472018 * Math.Pow(x, 3)
                    + 2.920828 * Math.Pow(x, 4) + 0.005184 * Math.Pow(x, 5) - 0.963864 * Math.Pow(x, 6)
                    - 0.188732 * Math.Pow(x, 7) + 0.191203 * Math.Pow(x, 8) + 0.049025 * Math.Pow(x, 9), CalibrationRepository.ResultStatus.OK);
            }
        }

        public Tuple<double, CalibrationRepository.ResultStatus> CalcConversionUnits(double value, ConversionUnits source, ConversionUnits destination, string ID)
        {
            switch (source)
            {
                case ConversionUnits.Celsius:
                    switch (destination)
                    {
                        case ConversionUnits.Kelvin:
                            return new Tuple<double, CalibrationRepository.ResultStatus>(value + 273.15, CalibrationRepository.ResultStatus.OK);
                        case ConversionUnits.Celsius:
                            return new Tuple<double, CalibrationRepository.ResultStatus>(value, CalibrationRepository.ResultStatus.OK);
                        case ConversionUnits.Fahrenheit:
                            return new Tuple<double, CalibrationRepository.ResultStatus>(value * 1.8 + 32, CalibrationRepository.ResultStatus.OK);
                        case ConversionUnits.Rankine:
                            return new Tuple<double, CalibrationRepository.ResultStatus>((value * 1.8) + 491.67, CalibrationRepository.ResultStatus.OK);
                        default:
                            return new Tuple<double, CalibrationRepository.ResultStatus>(0, CalibrationRepository.ResultStatus.WrongValue);
                    }
                case ConversionUnits.Ohm:
                    switch (destination)
                    {
                        case ConversionUnits.Celsius:
                            return CalcResistanceToTemperatureITS90(ID, value);
                    }
                    break;
            }
            return new Tuple<double, CalibrationRepository.ResultStatus>(0, CalibrationRepository.ResultStatus.WrongValue);
        }

        #endregion
    }
}
