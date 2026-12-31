using Maba.DAL.BaseDAL;
using Maba.DAL.BaseDAL.Records;
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Data;
using System.Data.Common;
using System.Diagnostics;
using System.Linq;
using System.Threading.Tasks;

namespace ComServerBL.Hydra2.DAL.Calibration
{
    public class CalibrationRepository : BaseConnector
    {
        #region Enums

        public enum ResultStatus : int
        {
            OK = 0,
            LowValue = 1,
            HighValue = 2,
            WrongValue = 3,
        }

        #endregion

        #region Constants

        public const string DEFAULT_STRING_CONNECTION_NAME = "REMOTE_DATABASE_URL";
        public const string DEFAULT_PROCEDURE_NAME = "GetMeasurementDevicesCorrections";
        public const string DEFAULT_PARAMETER_NAME = "@MabaID";
        public const string PARAM_LATEST_VERSION_ONLY = "@GetLatestVersionOnly";
        public const string COEFFICIENTS_PROCEDURE_NAME = "GetSensorCoefficients";

        #endregion

        #region Members

        private readonly ConcurrentDictionary<string, List<CorrectionValues>> _correctionValuesDic = new ConcurrentDictionary<string, List<CorrectionValues>>();
        private readonly ConcurrentDictionary<string, SensorCoefficients> _coefficientsDic = new ConcurrentDictionary<string, SensorCoefficients>();

        /// <summary>MBA-1007: sensors whose last load answered "no certificate on file", as opposed to failing.</summary>
        private readonly ConcurrentDictionary<string, bool> _noCorrectionsOnFile = new ConcurrentDictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// MBA-1127 (review of #186): sensors whose last ITS-90 coefficients read succeeded and found none on file.
        /// A failed read (exception, no reader) is not that answer and leaves the sensor out, so it is asked again.
        /// </summary>
        private readonly ConcurrentDictionary<string, bool> _noCoefficientsOnFile = new ConcurrentDictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

        private static readonly object _correctionLogLock = new object();

        #endregion

        /// <summary>
        /// MBA-1007: one writer at a time for correction.log, and never an exception. Every BL's repository
        /// writes this one file while loading certificates; two loads at once (an init beside a background
        /// load, or two instruments) threw "being used by another process" out of the load - and out of a
        /// BL's init. A line lost is a diagnostic lost, nothing more.
        /// </summary>
        private static void AppendCorrectionLog(string text)
        {
            try
            {
                lock (_correctionLogLock)
                {
                    System.IO.File.AppendAllText("correction.log", text);
                }
            }
            catch (Exception e)
            {
                Trace.WriteLine($"CalibrationRepository: correction.log not written: {e.Message}");
            }
        }

        #region Properties

        public string ProcedureName { get; set; } = DEFAULT_PROCEDURE_NAME;
        public string ParameterName { get; set; } = DEFAULT_PARAMETER_NAME;

        #endregion

        #region Ctor

        public CalibrationRepository()
            : base(DEFAULT_STRING_CONNECTION_NAME)
        {
        }

        public CalibrationRepository(string stringConnectionSectionName)
            : base(stringConnectionSectionName)
        {
        }

        public CalibrationRepository(string stringConnectionSectionName, string procedureName, string parameterName)
            : base(stringConnectionSectionName)
        {
            ProcedureName = procedureName;
            ParameterName = parameterName;
        }

        #endregion

        #region Data Access

        public async Task<List<CorrectionValues>> GetCorrectionValuesAsync(string procedureName, string parameterName, string loggerName)
        {
            try
            {
                var parameter = this.Connector.CreateParameter(parameterName, loggerName);
                var latestVersionParam = this.Connector.CreateParameter(PARAM_LATEST_VERSION_ONLY, 1);

                DbDataReader dbResults = await this.Connector.RunProcedureAsync(
                    procedureName,
                    new IDataParameter[] { parameter, latestVersionParam });

                if (dbResults == null)
                {
                    return null;
                }

                // The connector keeps one connection open and the station's has no MARS, so a reader
                // left open makes the next procedure on it fail ("already an open DataReader").
                using (dbResults)
                {
                    var correctionValues = new List<CorrectionValues>();

                    // Log column schema on first read
                    var cols = new List<string>();
                    for (int c = 0; c < dbResults.FieldCount; c++)
                        cols.Add($"{dbResults.GetName(c)}({dbResults.GetFieldType(c).Name})");
                    AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + " SP columns: " + string.Join(", ", cols) + Environment.NewLine);

                    // Resolve column indices by name
                    int colValue1 = dbResults.GetOrdinal("Value1");
                    int colDeviation = dbResults.GetOrdinal("Deviation");
                    int colValue2 = -1;
                    try { colValue2 = dbResults.GetOrdinal("Value2"); } catch { }

                    while (dbResults.Read())
                    {
                        double temperature = dbResults.IsDBNull(colValue1) ? 0 : Convert.ToDouble(dbResults.GetValue(colValue1));
                        double deviation = dbResults.IsDBNull(colDeviation) ? 0 : Convert.ToDouble(dbResults.GetValue(colDeviation));
                        double humidity = (colValue2 >= 0 && !dbResults.IsDBNull(colValue2)) ? Convert.ToDouble(dbResults.GetValue(colValue2)) : 0;

                        var cv = new CorrectionValues
                        {
                            TemperatureValue = temperature,
                            Deviation = deviation,
                            HumidityValue = humidity
                        };
                        correctionValues.Add(cv);
                    }

                    return correctionValues;
                }
            }
            catch (Exception e)
            {
                AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + $" GetCorrectionValuesAsync ERROR: {e.Message}" + Environment.NewLine);
                Trace.WriteLine($"CalibrationRepository.GetCorrectionValuesAsync error: {e.Message}");
                return null;
            }
        }

        /// <summary>
        /// The sensor's current ITS-90 coefficients from dbo.GetSensorCoefficients (MBA-816), or null
        /// when none are on file. Most masters are not precision resistance sensors, so "none" is the
        /// usual answer. A MabaID held by two live devices makes the procedure raise (THROW 51000); that is
        /// logged and also treated as none, since converting with either one's coefficients would be a guess -
        /// and a set cached before goes too (MBA-1127). Any other exception is a failed read, asked again.
        /// </summary>
        public async Task<SensorCoefficients> GetSensorCoefficientsAsync(string mabaID)
        {
            try
            {
                var parameter = this.Connector.CreateParameter(DEFAULT_PARAMETER_NAME, mabaID);

                DbDataReader dbResults = await this.Connector.RunProcedureAsync(
                    COEFFICIENTS_PROCEDURE_NAME,
                    new IDataParameter[] { parameter });

                if (dbResults == null)
                {
                    // MBA-1127: no reader is a failed read, not "none on file"
                    _noCoefficientsOnFile.TryRemove(mabaID, out _);
                    return null;
                }

                using (dbResults)
                {
                    if (!dbResults.Read())
                    {
                        _noCoefficientsOnFile[mabaID] = true;   // MBA-1127: the database answered - none on file
                        return null;
                    }

                    _noCoefficientsOnFile.TryRemove(mabaID, out _);
                    return new SensorCoefficients(
                        Convert.ToDouble(dbResults["RTP"]),
                        Convert.ToDouble(dbResults["A4"]),
                        Convert.ToDouble(dbResults["B4"]),
                        Convert.ToDouble(dbResults["A7"]),
                        Convert.ToDouble(dbResults["B7"]),
                        Convert.ToDouble(dbResults["C7"]))
                    {
                        WorkRangeMin = OptionalDouble(dbResults, "WorkRangeMin"),
                        WorkRangeMax = OptionalDouble(dbResults, "WorkRangeMax"),
                        WorkRangeMin2 = OptionalDouble(dbResults, "WorkRangeMin2"),
                        WorkRangeMax2 = OptionalDouble(dbResults, "WorkRangeMax2"),
                    };
                }
            }
            catch (Exception e)
            {
                if (IsProcedureRefusal(e))
                {
                    // MBA-1127 (review of #186): the procedure's own THROW 51000 (the MabaID is held by two live
                    // devices) is its answer, not a failed read - none, as documented above, and a cached set goes too
                    SetNoCoefficientsOnFile(mabaID);
                }
                else
                {
                    _noCoefficientsOnFile.TryRemove(mabaID, out _);   // MBA-1127: a failed read, asked again
                }
                AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + $" GetSensorCoefficientsAsync ERROR for '{mabaID}': {e.Message}" + Environment.NewLine);
                Trace.WriteLine($"CalibrationRepository.GetSensorCoefficientsAsync error for '{mabaID}': {e.Message}");
                return null;
            }
        }

        /// <summary>The error number dbo.GetSensorCoefficients raises (THROW 51000) when it refuses to choose a device.</summary>
        public const int ProcedureRefusalNumber = 51000;

        /// <summary>
        /// MBA-1127 (review of #186): whether <paramref name="e"/>, or an exception inside it, is a SQL error numbered
        /// <see cref="ProcedureRefusalNumber"/>. Read by reflection, so it holds for either SQL client the connector uses.
        /// </summary>
        public static bool IsProcedureRefusal(Exception e)
        {
            for (var x = e; x != null; x = x.InnerException)
            {
                if (x.GetType().GetProperty("Number")?.GetValue(x) is int number && number == ProcedureRefusalNumber)
                    return true;
            }
            return false;
        }

        /// <summary>
        /// MBA-831: a column the procedure may not return yet. A server whose GetSensorCoefficients predates
        /// the working range has no such column: the sensor then has no range on file, and is not checked.
        /// </summary>
        private static double? OptionalDouble(DbDataReader reader, string column)
        {
            for (int i = 0; i < reader.FieldCount; i++)
            {
                if (string.Equals(reader.GetName(i), column, StringComparison.OrdinalIgnoreCase))
                    return reader.IsDBNull(i) ? (double?)null : Convert.ToDouble(reader.GetValue(i));
            }
            return null;
        }

        #endregion

        #region Load & Cache

        public async Task<bool> InitMasters(List<string> masters)
        {
            if (masters == null || masters.Count == 0)
            {
                Trace.WriteLine("CalibrationRepository.InitMasters: no masters provided");
                return false;
            }

            var initMsg = $"CalibrationRepository.InitMasters: loading {masters.Count} master(s) from DB (one-time) using SP={ProcedureName}";
            Trace.WriteLine(initMsg);
            AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + " " + initMsg + Environment.NewLine);
            bool allLoaded = true;
            foreach (string master in masters)
            {
                var result = await LoadCorrectionValues(ProcedureName, ParameterName, master);
                var masterMsg = $"  Master '{master}' -> {(result ? "loaded OK" : "FAILED")}";
                Trace.WriteLine(masterMsg);
                AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + " " + masterMsg + Environment.NewLine);
                if (!result)
                    allLoaded = false;

                // Not part of allLoaded: a master with no ITS-90 coefficients is normal for every
                // sensor that is not a precision resistance thermometer.
                await LoadSensorCoefficients(master);
            }
            var doneMsg = $"CalibrationRepository.InitMasters: done. Cache has {_correctionValuesDic.Count} sensor(s). All loaded={allLoaded}";
            Trace.WriteLine(doneMsg);
            AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + " " + doneMsg + Environment.NewLine);
            return allLoaded;
        }

        public async Task<bool> LoadCorrectionValues(string procedureName, string parameterName, string loggerName)
        {
            try
            {
                var correctionValues = await GetCorrectionValuesAsync(procedureName, parameterName, loggerName);

                if (correctionValues == null || correctionValues.Count == 0)
                {
                    // MBA-1007: 0 rows is an answer - no certificate on file. null is a failed read (the
                    // query threw, or returned nothing at all), which must not be taken for that answer.
                    if (correctionValues != null) _noCorrectionsOnFile[loggerName] = true;
                    AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + $" LoadCorrectionValues: '{loggerName}' returned {(correctionValues == null ? "null" : "0 rows")} from SP={procedureName}" + Environment.NewLine);
                    return false;
                }
                _noCorrectionsOnFile.TryRemove(loggerName, out _);

                bool isTemperatureOnly = correctionValues[0].HumidityValue == 0 &&
                    correctionValues.All(cv => cv.HumidityValue == 0);

                if (!isTemperatureOnly)
                {
                    correctionValues.AddRange(CalculateCornersValues(correctionValues));
                }

                correctionValues = correctionValues.OrderBy(o => o.TemperatureValue).ToList();
                _correctionValuesDic[loggerName] = correctionValues;
                Trace.WriteLine($"CalibrationRepository.LoadCorrectionValues: '{loggerName}' -> {correctionValues.Count} correction points cached (temp range: {correctionValues.First().TemperatureValue} to {correctionValues.Last().TemperatureValue})");
                return true;
            }
            catch (Exception e)
            {
                AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + $" LoadCorrectionValues ERROR: {e.Message}" + Environment.NewLine);
                Trace.WriteLine($"CalibrationRepository.LoadCorrectionValues error: {e.Message}");
                return false;
            }
        }

        /// <summary>
        /// Reloads the master's ITS-90 coefficients into the cache, so coefficients saved since the
        /// last init are picked up by the next one. No set on file removes any cached one.
        /// </summary>
        public async Task<bool> LoadSensorCoefficients(string mabaID)
        {
            var coefficients = await GetSensorCoefficientsAsync(mabaID);
            string msg;
            if (coefficients == null && !IsKnownToHaveNoCoefficients(mabaID))
            {
                // MBA-1127 (review of #186): a failed read is not "none on file" - a set already cached keeps working
                msg = $"  Master '{mabaID}' -> ITS-90 coefficients could not be read" +
                      (_coefficientsDic.ContainsKey(mabaID) ? " - the cached set is kept" : "");
            }
            else if (coefficients == null)
            {
                _coefficientsDic.TryRemove(mabaID, out _);
                msg = $"  Master '{mabaID}' -> no ITS-90 coefficients on file";
            }
            else
            {
                _coefficientsDic[mabaID] = coefficients;
                msg = $"  Master '{mabaID}' -> ITS-90 coefficients loaded (RTP={coefficients.RTP}, working range {coefficients.WorkRangeText("degC") ?? "not on file"})";
            }
            Trace.WriteLine(msg);
            AppendCorrectionLog(DateTime.Now.ToString("HH:mm:ss") + " " + msg + Environment.NewLine);
            return coefficients != null;
        }

        public bool TryGetSensorCoefficients(string mabaID, out SensorCoefficients coefficients)
        {
            coefficients = null;
            return !string.IsNullOrEmpty(mabaID) && _coefficientsDic.TryGetValue(mabaID, out coefficients);
        }

        /// <summary>Puts a set straight into the cache, without the database.</summary>
        public void SetSensorCoefficients(string mabaID, SensorCoefficients coefficients)
        {
            _coefficientsDic[mabaID] = coefficients;
        }

        /// <summary>MBA-1007: whether a correction certificate for <paramref name="mabaID"/> is cached.</summary>
        public bool HasCorrectionValues(string mabaID)
        {
            return !string.IsNullOrEmpty(mabaID)
                && _correctionValuesDic.TryGetValue(mabaID, out var values)
                && values != null && values.Count > 0;
        }

        /// <summary>
        /// MBA-1012: a copy of the cached certificate rows for <paramref name="mabaID"/>, in the order
        /// corrections use them, or null when none is cached. The station journal records them, so a
        /// reading can be corrected later exactly as it was the day it was taken.
        /// </summary>
        public List<CorrectionValues> GetCorrectionValues(string mabaID)
        {
            if (string.IsNullOrEmpty(mabaID) || !_correctionValuesDic.TryGetValue(mabaID, out var values) || values == null)
            {
                return null;
            }
            return values.ToList();
        }

        /// <summary>Puts a certificate straight into the cache, without the database, ordered as a load orders it.</summary>
        public void SetCorrectionValues(string mabaID, List<CorrectionValues> values)
        {
            _correctionValuesDic[mabaID] = values.OrderBy(o => o.TemperatureValue).ToList();
            _noCorrectionsOnFile.TryRemove(mabaID, out _);
        }

        /// <summary>
        /// MBA-1007: whether the database answered that <paramref name="mabaID"/> has no certificate. False
        /// when it was never asked, or the read failed - both are worth asking again.
        /// </summary>
        public bool IsKnownToHaveNoCorrections(string mabaID)
        {
            return !string.IsNullOrEmpty(mabaID) && _noCorrectionsOnFile.ContainsKey(mabaID);
        }

        /// <summary>
        /// MBA-1007: forgets a "no certificate on file" answer, so the next load asks again - for a
        /// sensor associated anew, whose certificate may have been saved since.
        /// </summary>
        public void ForgetNoCorrectionsOnFile(string mabaID)
        {
            if (!string.IsNullOrEmpty(mabaID)) _noCorrectionsOnFile.TryRemove(mabaID, out _);
        }

        /// <summary>
        /// MBA-1127 (review of #186): whether the last coefficients read of <paramref name="mabaID"/> succeeded and
        /// found none. False when never asked or when the read failed - both are worth asking again.
        /// </summary>
        public bool IsKnownToHaveNoCoefficients(string mabaID)
        {
            return !string.IsNullOrEmpty(mabaID) && _noCoefficientsOnFile.ContainsKey(mabaID);
        }

        /// <summary>MBA-1127: forgets a "no coefficients on file" answer - for a PRT associated anew.</summary>
        public void ForgetNoCoefficientsOnFile(string mabaID)
        {
            if (!string.IsNullOrEmpty(mabaID)) _noCoefficientsOnFile.TryRemove(mabaID, out _);
        }

        /// <summary>Records "no coefficients on file" for <paramref name="mabaID"/> without the database.</summary>
        public void SetNoCoefficientsOnFile(string mabaID)
        {
            _coefficientsDic.TryRemove(mabaID, out _);
            _noCoefficientsOnFile[mabaID] = true;
        }

        /// <summary>Records "no certificate on file" for <paramref name="mabaID"/> without the database.</summary>
        public void SetNoCorrectionsOnFile(string mabaID)
        {
            _correctionValuesDic.TryRemove(mabaID, out _);
            _noCorrectionsOnFile[mabaID] = true;
        }

        #endregion

        #region Calibration Calculations

        public Tuple<double, ResultStatus> CalcDeviationForTemperature(double value, string sensorID)
        {
            if (_correctionValuesDic == null || _correctionValuesDic.Count == 0 || !_correctionValuesDic.ContainsKey(sensorID))
            {
                return new Tuple<double, ResultStatus>(9999, ResultStatus.WrongValue);
            }
            // MBA-1012: the arithmetic lives in CorrectionMath, shared with the session journal's feed.
            var result = CorrectionMath.TemperatureTable(_correctionValuesDic[sensorID], value);
            return new Tuple<double, ResultStatus>(result.Item1, (ResultStatus)(int)result.Item2);
        }

        public Tuple<double, ResultStatus> CalcDeviationForTemperatureAndHumidity(double temperature, double humidity, string sensorID)
        {
            if (!_correctionValuesDic.ContainsKey(sensorID))
            {
                return new Tuple<double, ResultStatus>(0, ResultStatus.WrongValue);
            }
            var correctionList = _correctionValuesDic[sensorID];

            if (correctionList == null || correctionList.Count == 0)
            {
                return new Tuple<double, ResultStatus>(0, ResultStatus.WrongValue);
            }

            Tuple<int, int, int, double, double, double> bestTriangle = new Tuple<int, int, int, double, double, double>(0, 0, 0, 0, 0, 0);
            double w3min = double.MaxValue;

            for (int i = 0; i < correctionList.Count; i++)
            {
                for (int j = i + 1; j < correctionList.Count; j++)
                {
                    for (int k = j + 1; k < correctionList.Count; k++)
                    {
                        var p1 = correctionList[i];
                        var p2 = correctionList[j];
                        var p3 = correctionList[k];

                        var x1 = ((p1.TemperatureValue * (p3.HumidityValue - p1.HumidityValue)) +
                            (humidity - p1.HumidityValue) * (p3.TemperatureValue - p1.TemperatureValue)) -
                            (temperature * (p3.HumidityValue - p1.HumidityValue));

                        var x2 = ((p2.HumidityValue - p1.HumidityValue) * (p3.TemperatureValue - p1.TemperatureValue)) -
                            ((p2.TemperatureValue - p1.TemperatureValue) * (p3.HumidityValue - p1.HumidityValue));

                        if (x2 == 0) continue;

                        var w1 = x1 / x2;
                        var w2 = (humidity - p1.HumidityValue - (w1 * (p2.HumidityValue - p1.HumidityValue)))
                            / (p3.HumidityValue - p1.HumidityValue);

                        if (w1 < 0 || w2 < 0 || w1 + w2 > 1) continue;

                        var w3 = Math.Sqrt(Math.Pow(p1.HumidityValue - humidity, 2) + Math.Pow(p1.TemperatureValue - temperature, 2))
                               + Math.Sqrt(Math.Pow(p2.HumidityValue - humidity, 2) + Math.Pow(p2.TemperatureValue - temperature, 2))
                               + Math.Sqrt(Math.Pow(p3.HumidityValue - humidity, 2) + Math.Pow(p3.TemperatureValue - temperature, 2));

                        if (w3 < w3min)
                        {
                            w3min = w3;
                            bestTriangle = new Tuple<int, int, int, double, double, double>(i, j, k, w3min, w1, w2);
                        }
                    }
                }
            }

            if (w3min == double.MaxValue)
            {
                return new Tuple<double, ResultStatus>(0, ResultStatus.WrongValue);
            }

            try
            {
                var deviation = correctionList[bestTriangle.Item1].Deviation +
                    (bestTriangle.Item5 * (correctionList[bestTriangle.Item2].Deviation - correctionList[bestTriangle.Item1].Deviation)) +
                    (bestTriangle.Item6 * (correctionList[bestTriangle.Item3].Deviation - correctionList[bestTriangle.Item1].Deviation));
                return new Tuple<double, ResultStatus>(Math.Round(humidity - deviation, 2), ResultStatus.OK);
            }
            catch (Exception e)
            {
                Trace.WriteLine(e.Message);
                return new Tuple<double, ResultStatus>(0, ResultStatus.WrongValue);
            }
        }

        #endregion

        #region Private Methods

        private List<CorrectionValues> CalculateCornersValues(List<CorrectionValues> c)
        {
            double minTemp = c.Min(cv => cv.TemperatureValue);
            double maxTemp = c.Max(cv => cv.TemperatureValue);
            double minHum = c.Min(cv => cv.HumidityValue);
            double maxHum = c.Max(cv => cv.HumidityValue);
            double tempRange = maxTemp - minTemp;
            double humRange = maxHum - minHum;

            var x1 = new CorrectionValues { TemperatureValue = minTemp - 10, HumidityValue = 0 };
            var x2 = new CorrectionValues { TemperatureValue = maxTemp + 10, HumidityValue = 0 };
            var x3 = new CorrectionValues { TemperatureValue = minTemp - 10, HumidityValue = 100 };
            var x4 = new CorrectionValues { TemperatureValue = maxTemp + 10, HumidityValue = 100 };

            var sortedByHumAscTempAsc = c.OrderBy(cv => (int)cv.HumidityValue / 5 * 5).ThenBy(cv => cv.TemperatureValue).ToList();
            var sortedByHumAscTempDesc = c.OrderBy(cv => (int)cv.HumidityValue / 5 * 5).ThenByDescending(cv => cv.TemperatureValue).ToList();
            var sortedByHumDescTempAsc = c.OrderByDescending(cv => (int)cv.HumidityValue / 5 * 5).ThenBy(cv => cv.TemperatureValue).ToList();
            var sortedByHumDescTempDesc = c.OrderByDescending(cv => (int)cv.HumidityValue / 5 * 5).ThenByDescending(cv => cv.TemperatureValue).ToList();

            var extrimTempMinTempMinHum = sortedByHumAscTempAsc[0];
            var extrimTempMaxTempMinHum = sortedByHumAscTempDesc[0];
            var extrimTempMinTempMaxHum = sortedByHumDescTempAsc[0];
            var extrimTempMaxTempMaxHum = sortedByHumDescTempDesc[0];

            double w1eh = (maxTemp - extrimTempMinTempMinHum.TemperatureValue) / tempRange;
            double w2eh = (extrimTempMaxTempMinHum.TemperatureValue - minTemp) / tempRange;
            double w3eh = (maxTemp - extrimTempMinTempMaxHum.TemperatureValue) / tempRange;
            double w4eh = (maxTemp - extrimTempMaxTempMaxHum.TemperatureValue) / tempRange;

            var sortedByTempAscHumAsc = c.OrderBy(cv => (int)cv.TemperatureValue).ThenBy(cv => ((int)cv.HumidityValue / 5) * 5).ToList();
            var sortedByTempAscHumDesc = c.OrderBy(cv => (int)cv.TemperatureValue).ThenByDescending(cv => ((int)cv.HumidityValue / 5) * 5).ToList();
            var sortedByTempDescHumAsc = c.OrderByDescending(cv => (int)cv.TemperatureValue).ThenBy(cv => ((int)cv.HumidityValue / 5) * 5).ToList();
            var sortedByTempDescHumDesc = c.OrderByDescending(cv => (int)cv.TemperatureValue).ThenByDescending(cv => ((int)cv.HumidityValue / 5) * 5).ToList();

            var extrimHumMinTempMinHum = sortedByTempAscHumAsc[0];
            var extrimHumMaxTempMinHum = sortedByTempAscHumDesc[0];
            var extrimHumMinTempMaxHum = sortedByTempDescHumAsc[0];
            var extrimHumMaxTempMaxHum = sortedByTempDescHumDesc[0];

            double w1et = (maxHum - extrimHumMinTempMinHum.HumidityValue) / humRange;
            double w2et = (extrimHumMaxTempMinHum.HumidityValue - minHum) / humRange;
            double w3et = (maxHum - extrimHumMinTempMaxHum.HumidityValue) / humRange;
            double w4et = (extrimHumMaxTempMaxHum.HumidityValue - minHum) / humRange;

            x1.Deviation = ((w1et * extrimHumMinTempMinHum.Deviation) + (w1eh * extrimTempMinTempMinHum.Deviation)) / (w1et + w1eh);
            x2.Deviation = ((w3et * extrimHumMinTempMaxHum.Deviation) + (w2eh * extrimTempMaxTempMinHum.Deviation)) / (w3et + w2eh);
            x3.Deviation = ((w2et * extrimHumMaxTempMinHum.Deviation) + (w3eh * extrimTempMinTempMaxHum.Deviation)) / (w2et + w3eh);
            x4.Deviation = ((w4et * extrimHumMaxTempMaxHum.Deviation) + (w4eh * extrimTempMaxTempMaxHum.Deviation)) / (w4et + w4eh);

            return new List<CorrectionValues> { x1, x2, x3, x4 };
        }

        #endregion
    }
}
