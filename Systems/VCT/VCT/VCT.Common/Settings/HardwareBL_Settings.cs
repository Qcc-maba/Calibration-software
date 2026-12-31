using Newtonsoft.Json;
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.IO;
using System.Linq;

namespace Maba.VCT.CommServer.BL.HydraDevices.Settings
{
    public class HardwareBL_Settings
    {
        #region Constant

        public const string DEFAULT_SETTINGS_FOLDER = "Settings";
        public const string DEFAULT_FILE_NAME = "HydraBL_Settings.json";
        #endregion

        #region Device Members
        public static HardwareBL_Settings _settings = null;

        public HardwareBL_DeviceType Hydra3type { get; private set; }
        public HardwareBL_DeviceType Hydra2type { get; private set; }
        public HardwareBL_DeviceType Agilent { get; private set; }
        public HardwareBL_DeviceType Additel { get; private set; }
        public HardwareBL_DeviceType Optidew { get; private set; }
        public HardwareBL_DeviceType TTI22 { get; private set; }
        public HardwareBL_DeviceType Instek { get; private set; }
        /// <summary>Keysight EDUX1002A oscilloscope (1000 X-Series).</summary>
        public HardwareBL_DeviceType Edux1002a { get; private set; }
        /// <summary>Pendulum CNT-90 timer/counter/analyzer.</summary>
        public HardwareBL_DeviceType Cnt90 { get; private set; }
        /// <summary>Siglent SDG6052X arbitrary waveform generator (a source, not a logger).</summary>
        public HardwareBL_DeviceType Sdg6052x { get; private set; }
        /// <summary>PRODIGIT 3111 DC electronic load.</summary>
        public HardwareBL_DeviceType Prodigit3111 { get; private set; }
        /// <summary>HP 53181A frequency counter.</summary>
        public HardwareBL_DeviceType Hp53181a { get; private set; }
        /// <summary>Fluke 5522A multi-product calibrator (a source, not a logger).</summary>
        public HardwareBL_DeviceType Fluke5522a { get; private set; }
        /// <summary>Fluke 5322A electrical tester calibrator (a source, not a logger).</summary>
        public HardwareBL_DeviceType Fluke5322a { get; private set; }
        /// <summary>Meatest M-142 multifunction calibrator - a source that also has an internal meter.</summary>
        public HardwareBL_DeviceType MeatestM142 { get; private set; }
        /// <summary>GW Instek DAQ-9600 with DAQ-901 cards, a multi-channel temperature logger (MBA-1058).</summary>
        public HardwareBL_DeviceType Daq9600 { get; private set; }

        #endregion

        #region Ctor

        public HardwareBL_Settings()
        {
            Hydra3type = new HardwareBL_DeviceType();
            Hydra2type = new HardwareBL_DeviceType();
            Agilent = new HardwareBL_DeviceType();
            Additel = new HardwareBL_DeviceType();
            Optidew = new HardwareBL_DeviceType();
            TTI22 = new HardwareBL_DeviceType();
            Instek = new HardwareBL_DeviceType();
            Edux1002a = new HardwareBL_DeviceType();
            Cnt90 = new HardwareBL_DeviceType();
            Sdg6052x = new HardwareBL_DeviceType();
            Prodigit3111 = new HardwareBL_DeviceType();
            Hp53181a = new HardwareBL_DeviceType();
            Fluke5522a = new HardwareBL_DeviceType();
            Fluke5322a = new HardwareBL_DeviceType();
            MeatestM142 = new HardwareBL_DeviceType();
            Daq9600 = new HardwareBL_DeviceType();
        }

        #endregion

        #region private methods
        [ExcludeFromCodeCoverage]
        private void Save(string fullPath, HardwareBL_Settings obj)
        {
            try
            {
                lock (Hydra3type)
                {
                    var Jset = new JsonSerializerSettings()
                    {
                        Formatting = Formatting.Indented
                    };

                    // FileMode.Create, not OpenOrCreate: OpenOrCreate does not truncate, so saving a settings
                    // file shorter than the one on disk left the tail of the old content behind and
                    // produced a file that is valid JSON followed by garbage.
                    using (var st = new FileStream(fullPath, FileMode.Create, FileAccess.Write))
                    {
                        using (var txtWriter = new StreamWriter(st))
                        {
                            using (var jWrite = new JsonTextWriter(txtWriter))
                            {
                                var jSer = JsonSerializer.Create(Jset);
                                jSer.Serialize(jWrite, obj);
                            }
                        }
                    }
                }
            }
            catch
            {
            }
        }

        #endregion

        #region public methods

        [ExcludeFromCodeCoverage]
        public void Save()
        {
            var fullPath = GetSettingsFullPath();

            Save(fullPath, this);

            Save(Path.ChangeExtension(fullPath, "default.json"), CreateDefaultSettings());

        }

        public static HardwareBL_Settings CreateDefaultSettings()
        {
            var defaultSettings = new HardwareBL_Settings()
            {
                Hydra3type = new HardwareBL_DeviceType()
                {
                    Channels = new List<int>() { 101, 102 },
                    Interval = 30,
                    MeasurementRate = HardwareBL_DeviceType.MeasurementRates.FAST,
                    MaxNumOfChannels = 200,
                    Sensor = new SensorType
                    {
                        ThermocoupleType = SensorType.ThermocoupleTypes.K,
                        MeasureType = SensorType.MeasureTypes.TEMP,
                    },
                    Masters = new List<string>() { "21-449" }
                },
                Hydra2type = new HardwareBL_DeviceType()
                {
                    Channels = new List<int>() { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 },
                    Interval = 30,
                    MeasurementRate = HardwareBL_DeviceType.MeasurementRates.SLOW,
                    MaxNumOfChannels = 200,
                    Sensor = new SensorType
                    {
                        ThermocoupleType = SensorType.ThermocoupleTypes.K,
                        MeasureType = SensorType.MeasureTypes.TEMP,
                    },
                    Masters = new List<string>() { "21-449" }
                },
                Agilent = new HardwareBL_DeviceType()
                {
                    Channels = new List<int> { 1 },
                    MaxNumOfChannels = 1,
                    // MBA-1127: no fixed master. The PRT is the sensor the app associates; 21-114, the old
                    // default, is a 34401A meter with no ITS-90 coefficients, so every reading was dropped.
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.FRTD,
                        MeasureType = SensorType.MeasureTypes.VDC,
                    }
                },
                Additel = new HardwareBL_DeviceType()
                {
                    Channels = new List<int> { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>() { "21-702" },
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.FRTD,
                        MeasureType = SensorType.MeasureTypes.Resistance,
                    }
                },
                Optidew = new HardwareBL_DeviceType()
                {
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>() { "21-711" },
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.Dew,
                    }
                },
                TTI22 = new HardwareBL_DeviceType()
                {
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>() { "21-422" },
                    Sensor = new SensorType
                    {
                        // Reads the resistance of a 4-wire PRT, and is used for temperature as well as
                        // ohms. Naming the probe keeps it reporting Celsius through the general rule
                        // rather than a per-device exception. ProcessResults switches on MeasureType
                        // only, so this changes no measurement behaviour.
                        SensType = SensorType.SensorTypes.FRTD,
                        MeasureType = SensorType.MeasureTypes.Resistance,
                    }
                },
                Instek = new HardwareBL_DeviceType()
                {
                    Channels = new List<int>() { 101, 102 },
                    Interval = 30,
                    MeasurementRate = HardwareBL_DeviceType.MeasurementRates.SLOW,
                    MaxNumOfChannels = 50,
                    Masters = new List<string>() { "21-999" },
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.TCouple,
                        ThermocoupleType = SensorType.ThermocoupleTypes.K,
                        MeasureType = SensorType.MeasureTypes.TEMP,
                    },
                },
                Edux1002a = new HardwareBL_DeviceType()
                {
                    // The EDUX1002A has exactly two analog channels; both are acquired by default.
                    Channels = new List<int>() { 1, 2 },
                    MaxNumOfChannels = 2,
                    // Left empty on purpose: the scope reads a signal directly, it applies no master
                    // correction curve. Fill in the real MabaID only to let the app's
                    // LoggerConfiguration message (ApplyWebSocketConfig) reach this family.
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.VoltagePP,
                    },
                },
                Cnt90 = new HardwareBL_DeviceType()
                {
                    // Measurement inputs A and B. (@3) is the optional prescaler and (@4) the rear
                    // arming input, neither of which this BL acquires.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 2,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.Frequency,
                    },
                },
                Sdg6052x = new HardwareBL_DeviceType()
                {
                    // A source: what it "reports" is the setpoint it is configured to produce, which
                    // is what a calibration compares the counter's reading against.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 2,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.Frequency,
                    },
                },
                Prodigit3111 = new HardwareBL_DeviceType()
                {
                    // Single-channel load. It measures the voltage across, and current through, its
                    // own input; MeasureType picks which of the three the BL broadcasts.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.VoltageDC,
                    },
                },
                Hp53181a = new HardwareBL_DeviceType()
                {
                    // Channel 1 is the 225 MHz input; channel 2 is the optional high-frequency one.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 2,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.Frequency,
                    },
                },
                Fluke5522a = new HardwareBL_DeviceType()
                {
                    // A source: what it "reports" is the setpoint it is configured to produce, which
                    // is what a calibration compares a meter's reading against.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.VoltageDC,
                    },
                },
                Fluke5322a = new HardwareBL_DeviceType()
                {
                    // A source: what it "reports" is the setpoint it is configured to produce.
                    // Resistance rather than volts, because ground bond and the two resistance
                    // simulations are what an electrical-tester calibrator spends nearly all its
                    // time in - the voltage function is one mode out of twenty-odd.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.Resistance,
                    },
                },
                MeatestM142 = new HardwareBL_DeviceType()
                {
                    // Both a source and a meter. Unlike the other calibrators here it can report a
                    // value it actually measured (MEAS?), and falls back to its own setpoint only
                    // when the internal multimeter is switched off.
                    Channels = new List<int>() { 1 },
                    MaxNumOfChannels = 1,
                    Masters = new List<string>(),
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.None,
                        MeasureType = SensorType.MeasureTypes.VoltageDC,
                    },
                },
                Daq9600 = new HardwareBL_DeviceType()
                {
                    // App numbering (1-60); the BL maps 1-20 to 101-120, 21-40 to 201-220. The operator's
                    // Confirm replaces the list. Five channels, as on the bench (21-675's K probes, 101-105).
                    Channels = new List<int>() { 1, 2, 3, 4, 5 },
                    Interval = 10,
                    MeasurementRate = HardwareBL_DeviceType.MeasurementRates.FAST,
                    MaxNumOfChannels = 60,
                    Sensor = new SensorType
                    {
                        SensType = SensorType.SensorTypes.TCouple,
                        ThermocoupleType = SensorType.ThermocoupleTypes.K,
                        MeasureType = SensorType.MeasureTypes.TEMP,
                    },
                    // No station master: each channel is compensated with the sensor the operator associates.
                    Masters = new List<string>()
                }
            };

            return defaultSettings;
        }

        #endregion


        #region default measurement units

        // The unit that goes out on a LoggerData broadcast when the web app has NOT associated a
        // sensor. An association always wins - these are only the server's own defaults, and they
        // used to be a flat "Celsius" for every instrument, which is plainly wrong for one that
        // measures electricity (a scope reporting volts as Celsius).

        public const string Units_Temperature = "Celsius";
        public const string Units_Voltage = "Volt";
        public const string Units_Resistance = "Ohm";
        public const string Units_Frequency = "Hertz";
        public const string Units_Humidity = "Percent";
        public const string Units_Current = "Ampere";
        public const string Units_Power = "Watt";

        /// <summary>
        /// The unit a sensor configuration produces.
        /// <para>
        /// This must agree with <c>HydraCalculations.ProcessResults</c>, which is what actually turns a
        /// reading into a broadcast value - the unit is a property of the value that comes OUT, not of
        /// the quantity the instrument probes. Two consequences that are easy to get backwards:
        /// </para>
        /// <list type="bullet">
        /// <item><c>VDC</c> does not mean volts here. ProcessResults runs it through
        /// CalcResistanceToTemperatureITS90 and emits Celsius; it is the legacy spelling for
        /// "resistance read as a temperature" and is how the 34401A is configured. An instrument that
        /// genuinely reports DC volts uses <c>VoltageDC</c>.</item>
        /// <item>An RTD / 4-wire RTD / thermocouple sensor reports a temperature whatever the
        /// MeasureType says, because the BL converts before broadcasting (see
        /// Agilent34401aReadings.RequiresTemperatureConversion).</item>
        /// </list>
        /// </summary>
        public static string UnitsForSensor(SensorType sensor)
        {
            if (sensor == null)
                return Units_Temperature;

            // A temperature probe yields a temperature no matter which MeasureType names it.
            if (sensor.SensType == SensorType.SensorTypes.RTD ||
                sensor.SensType == SensorType.SensorTypes.FRTD ||
                sensor.SensType == SensorType.SensorTypes.TCouple)
                return Units_Temperature;

            switch (sensor.MeasureType)
            {
                case SensorType.MeasureTypes.VoltageDC:
                case SensorType.MeasureTypes.VoltagePP:
                case SensorType.MeasureTypes.VoltageRMS:
                    return Units_Voltage;
                case SensorType.MeasureTypes.Frequency:
                    return Units_Frequency;
                case SensorType.MeasureTypes.Current:
                    return Units_Current;
                case SensorType.MeasureTypes.Power:
                    return Units_Power;
                case SensorType.MeasureTypes.Resistance:
                    return Units_Resistance;
                case SensorType.MeasureTypes.Humidity:
                    // ProcessResults reports temperature as the primary value and humidity as the
                    // second one; the LoggerData broadcast carries the primary.
                    return Units_Temperature;
                case SensorType.MeasureTypes.VDC:   // resistance converted to temperature (ITS-90)
                case SensorType.MeasureTypes.TEMP:
                case SensorType.MeasureTypes.Dew:   // dew point is a temperature
                case SensorType.MeasureTypes.None:
                default:
                    return Units_Temperature;
            }
        }

        /// <summary>
        /// Finds the family bucket that configures the device with this identification SN. The tokens
        /// are the same ones the BL cores claim devices by (see each BLCore.DeviceIdToken) - keep the
        /// two lists in step when adding an instrument.
        /// </summary>
        public HardwareBL_DeviceType ResolveFamilyBySN(string sn)
        {
            if (string.IsNullOrEmpty(sn))
                return null;

            sn = DeviceUnitSn.ModelOf(sn);   // MBA-1129: never match a token inside a unit serial

            if (sn.IndexOf("2625", StringComparison.OrdinalIgnoreCase) >= 0) return Hydra2type;
            if (sn.IndexOf("2638", StringComparison.OrdinalIgnoreCase) >= 0) return Hydra3type;
            if (sn.IndexOf("53181A", StringComparison.OrdinalIgnoreCase) >= 0) return Hp53181a;
            if (sn.IndexOf("5522A", StringComparison.OrdinalIgnoreCase) >= 0) return Fluke5522a;
            if (sn.IndexOf("5322A", StringComparison.OrdinalIgnoreCase) >= 0) return Fluke5322a;
            if (sn.IndexOf("M-142", StringComparison.OrdinalIgnoreCase) >= 0) return MeatestM142;
            // before "Instek": the DAQ-9600 has its own SN, and the vendor-wide family is the never-finished BL
            if (sn.IndexOf("DAQ-9600", StringComparison.OrdinalIgnoreCase) >= 0) return Daq9600;
            if (sn.IndexOf("34401A", StringComparison.OrdinalIgnoreCase) >= 0) return Agilent; // MBA-1127: the 34401A's own SN
            if (sn.IndexOf("HEWLETT", StringComparison.OrdinalIgnoreCase) >= 0) return Agilent;
            if (sn.IndexOf("TAU", StringComparison.OrdinalIgnoreCase) >= 0) return Additel;
            if (sn.IndexOf("Optidew", StringComparison.OrdinalIgnoreCase) >= 0) return Optidew;
            if (sn.IndexOf("TTI", StringComparison.OrdinalIgnoreCase) >= 0) return TTI22;
            if (sn.IndexOf("Instek", StringComparison.OrdinalIgnoreCase) >= 0) return Instek;
            if (sn.IndexOf("EDUX1002A", StringComparison.OrdinalIgnoreCase) >= 0) return Edux1002a;
            if (sn.IndexOf("CNT-90", StringComparison.OrdinalIgnoreCase) >= 0) return Cnt90;
            if (sn.IndexOf("SDG6052X", StringComparison.OrdinalIgnoreCase) >= 0) return Sdg6052x;
            if (sn.IndexOf("PRODIGIT", StringComparison.OrdinalIgnoreCase) >= 0) return Prodigit3111;

            return null;
        }

        /// <summary>
        /// Default units for the device with this identification SN, used only when the app has sent
        /// no sensor association.
        /// </summary>
        public string DefaultUnitsForDeviceSN(string sn)
        {
            // The Datron/Wavetek 9100 is a source, not a logger, so it has no family bucket here - but
            // it is unambiguously an electrical instrument.
            if (!string.IsNullOrEmpty(sn) && sn.IndexOf("Datron9100", StringComparison.OrdinalIgnoreCase) >= 0)
                return Units_Voltage;

            var family = ResolveFamilyBySN(sn);
            if (family == null)
                return Units_Temperature;

            // MBA-1127 (PR #169 review): the 34401A converts only RTD/FRTD (Agilent34401aReadings.
            // RequiresTemperatureConversion). A thermocouple on it is read as DC volts and sent unconverted, so it
            // is labelled Volt, not the Celsius UnitsForSensor gives every TCouple. MBA-1123 adds the mV -> degC.
            if (ReferenceEquals(family, Agilent) && family.Sensor?.SensType == SensorType.SensorTypes.TCouple)
                return Units_Voltage;

            return UnitsForSensor(family.Sensor);
        }

        #endregion

        #region WebSocket-driven config (MBA-485)

        /// <summary>All per-family buckets paired with a display name, for routing WS config.</summary>
        #region live families

        /*  Which settings family a connected instrument is actually being driven by. A BL registers
            itself when it starts, and that is the only thing in the process that knows the answer -
            the settings file describes every family we support, not the one plugged in today.  */
        private static readonly HashSet<string> _activeFamilies =
            new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private static readonly object _activeFamiliesLock = new object();

        /// <summary>Called by a device BL as it starts, and again on every re-initialisation. Idempotent.</summary>
        public static void RegisterActiveFamily(string familyName)
        {
            if (string.IsNullOrWhiteSpace(familyName)) return;
            lock (_activeFamiliesLock) { _activeFamilies.Add(familyName.Trim()); }
        }

        /// <summary>Called when a device's BL stops driving it, so a family that is gone stops being a candidate.</summary>
        public static void UnregisterActiveFamily(string familyName)
        {
            if (string.IsNullOrWhiteSpace(familyName)) return;
            lock (_activeFamiliesLock)
            {
                _activeFamilies.Remove(familyName.Trim());
                _activeUnits.Remove(familyName.Trim());
                _droppedUnits.Remove(familyName.Trim());
                _seenSerials.Clear();
            }
        }

        /// <summary>A snapshot, so callers never enumerate the set while a device connects.</summary>
        public static List<string> ActiveFamilies()
        {
            lock (_activeFamiliesLock) { return _activeFamilies.ToList(); }
        }

        #endregion

        #region units of one family (MBA-1129)

        /*  MBA-1129: two loggers of one model on one station ("FLUKE,2625A_0021337" and "FLUKE,2625A_0021357").
            The settings are per family, so both units used to scan one channel list at one rate. A family keeps
            that single block while only one of its units is live - exactly as before. Once a message targets one
            unit and another unit of the family is live, every live unit of the family gets its own copy of the
            block ("split"), frozen at what it is running, and the message changes only its unit's copy. The
            family block stays the template for a unit identified later. Copies are never saved to the file. */

        /// <summary>The device SNs live per family. Guarded by <see cref="_activeFamiliesLock"/>.</summary>
        private static readonly Dictionary<string, HashSet<string>> _activeUnits =
            new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// Called by a BL that keeps a setup per unit, as it starts and on every re-initialisation, with the SN it
        /// drives. Registers the family too. Idempotent.
        /// </summary>
        public static void RegisterActiveUnit(string familyName, string deviceSn)
        {
            if (string.IsNullOrWhiteSpace(familyName)) return;
            var family = familyName.Trim();
            lock (_activeFamiliesLock)
            {
                _activeFamilies.Add(family);
                if (string.IsNullOrWhiteSpace(deviceSn)) return;
                if (_droppedUnits.TryGetValue(family, out var dropped)) dropped.Remove(deviceSn.Trim());
                var seen = DeviceUnitSn.NormalizeSerial(DeviceUnitSn.SerialOf(deviceSn));
                if (seen != null) _seenSerials.Remove(seen);
                if (!_activeUnits.TryGetValue(family, out var units))
                {
                    units = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    _activeUnits[family] = units;
                }
                units.Add(deviceSn.Trim());
            }
        }

        /// <summary>
        /// Review of #181: a unit whose link dropped is no longer live - an unplugged logger must not count as a unit
        /// the setup could go to. Its own copy of the setup is kept; it is live again when it registers.
        /// </summary>
        public static void UnregisterActiveUnit(string familyName, string deviceSn)
        {
            if (string.IsNullOrWhiteSpace(familyName) || string.IsNullOrWhiteSpace(deviceSn)) return;
            lock (_activeFamiliesLock)
            {
                if (_activeUnits.TryGetValue(familyName.Trim(), out var units) && units.Remove(deviceSn.Trim()))
                {
                    if (!_droppedUnits.TryGetValue(familyName.Trim(), out var dropped))
                    {
                        dropped = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        _droppedUnits[familyName.Trim()] = dropped;
                    }
                    dropped.Add(deviceSn.Trim());
                }
            }
        }

        /// <summary>
        /// Review of #181: a unit that was live and dropped is live again when its link is back - before its BL
        /// registers it at the next init. Only a unit dropped by <see cref="UnregisterActiveUnit"/>.
        /// </summary>
        public static void ReactivateUnit(string familyName, string deviceSn)
        {
            if (string.IsNullOrWhiteSpace(familyName) || string.IsNullOrWhiteSpace(deviceSn)) return;
            bool wasDropped;
            lock (_activeFamiliesLock)
            {
                wasDropped = _droppedUnits.TryGetValue(familyName.Trim(), out var dropped) && dropped.Contains(deviceSn.Trim());
            }
            if (wasDropped) RegisterActiveUnit(familyName, deviceSn);
        }

        private static readonly Dictionary<string, HashSet<string>> _droppedUnits =
            new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);

        /*  Review of #181: serials of units port discovery heard answer *IDN? that are not identified yet - on a station
            with configured tunnels identification waits for the first Start. A setup for such a serial waits for its
            unit rather than go to another logger's. Fed by ServerCore; a unit leaves it when it registers. */
        private static readonly HashSet<string> _seenSerials = new HashSet<string>(StringComparer.Ordinal);

        /// <summary>Review of #181: port discovery heard a unit with this SN, not identified yet.</summary>
        public static void NoteUnitSeenBeforeIdentification(string deviceSn)
        {
            var serial = DeviceUnitSn.NormalizeSerial(DeviceUnitSn.SerialOf(deviceSn));
            if (serial == null) return;
            // only a unit of a family that registers its units, or the setup would wait for one that never registers
            var family = Read().FamilyKeyBySN(deviceSn);
            if (family == null || !UnitFamilies.Contains(family)) return;
            lock (_activeFamiliesLock) { _seenSerials.Add(serial); }
        }

        /// <summary>Review of #181: the unit port discovery heard is gone (no reply, or its port went away).</summary>
        public static void ForgetUnitSeenBeforeIdentification(string deviceSn)
        {
            var serial = DeviceUnitSn.NormalizeSerial(DeviceUnitSn.SerialOf(deviceSn));
            if (serial == null) return;
            lock (_activeFamiliesLock) { _seenSerials.Remove(serial); }
        }

        private static bool IsUnitSeenBeforeIdentification(string serial)
        {
            var s = DeviceUnitSn.NormalizeSerial(serial);
            if (s == null) return false;
            lock (_activeFamiliesLock) { return _seenSerials.Contains(s); }
        }

        /// <summary>
        /// MBA-1129: the families whose BL registers the unit it drives (Hydra2DeviceBL, Daq9600BL) and so can keep a
        /// setup per unit. The rest keep one setup per family and never register a unit.
        /// </summary>
        public static readonly IReadOnlyCollection<string> UnitFamilies =
            new HashSet<string>(new[] { "Hydra2", "Daq9600" }, StringComparer.OrdinalIgnoreCase);

        /// <summary>The SNs of the family's live units, in a stable order; empty for a family no unit registered.</summary>
        public static List<string> UnitsOf(string familyName)
        {
            if (string.IsNullOrWhiteSpace(familyName)) return new List<string>();
            lock (_activeFamiliesLock)
            {
                return _activeUnits.TryGetValue(familyName.Trim(), out var units)
                    ? units.OrderBy(sn => sn, StringComparer.OrdinalIgnoreCase).ToList()
                    : new List<string>();
            }
        }

        /// <summary>The family of the live unit whose serial is <paramref name="serial"/> and that unit's SN, or false.</summary>
        public static bool TryFindUnitBySerial(string serial, out string familyName, out string deviceSn)
        {
            familyName = null;
            deviceSn = null;
            if (DeviceUnitSn.NormalizeSerial(serial) == null) return false;
            lock (_activeFamiliesLock)
            {
                foreach (var family in _activeUnits.OrderBy(f => f.Key, StringComparer.OrdinalIgnoreCase))
                {
                    var sn = family.Value.Where(u => DeviceUnitSn.SameSerial(DeviceUnitSn.SerialOf(u), serial))
                                         .OrderBy(u => u, StringComparer.OrdinalIgnoreCase).FirstOrDefault();
                    if (sn == null) continue;
                    familyName = family.Key;
                    deviceSn = sn;
                    return true;
                }
            }
            return false;
        }

        /// <summary>
        /// Review of #181 (round 2): as <see cref="TryFindUnitBySerial"/>, also among units whose link dropped
        /// (<see cref="UnregisterActiveUnit"/>) - an unplugged logger is still that unit, not an unknown serial.
        /// <paramref name="live"/> says which.
        /// </summary>
        public static bool TryFindKnownUnitBySerial(string serial, out string familyName, out string deviceSn, out bool live)
        {
            live = TryFindUnitBySerial(serial, out familyName, out deviceSn);
            if (live) return true;
            if (DeviceUnitSn.NormalizeSerial(serial) == null) return false;
            lock (_activeFamiliesLock)
            {
                foreach (var family in _droppedUnits.OrderBy(f => f.Key, StringComparer.OrdinalIgnoreCase))
                {
                    var sn = family.Value.Where(u => DeviceUnitSn.SameSerial(DeviceUnitSn.SerialOf(u), serial))
                                         .OrderBy(u => u, StringComparer.OrdinalIgnoreCase).FirstOrDefault();
                    if (sn == null) continue;
                    familyName = family.Key;
                    deviceSn = sn;
                    return true;
                }
            }
            return false;
        }

        [JsonIgnore]
        private readonly ConcurrentDictionary<string, HardwareBL_DeviceType> _unitConfigs =
            new ConcurrentDictionary<string, HardwareBL_DeviceType>(StringComparer.OrdinalIgnoreCase);

        private static string UnitKey(string familyName, string deviceSn) => familyName.Trim() + "|" + deviceSn.Trim();

        /// <summary>
        /// Raised once for each unit copy, after it is made, on the thread that made it: (family, SN, copy). A BL
        /// listening to its family block's <see cref="HardwareBL_DeviceType.ChannelMastersChanged"/> moves to its copy.
        /// </summary>
        public event Action<string, string, HardwareBL_DeviceType> UnitConfigCreated;

        /// <summary>MBA-1129: the family name of a device SN ("Hydra2" for "FLUKE,2625A_0021337"), or null.</summary>
        public string FamilyKeyBySN(string sn)
        {
            var block = ResolveFamilyBySN(sn);
            return block == null ? null : Families().FirstOrDefault(f => ReferenceEquals(f.Value, block)).Key;
        }

        /// <summary>The family's own block ("Hydra2" → <see cref="Hydra2type"/>), or null for an unknown family.</summary>
        public HardwareBL_DeviceType FamilyBlock(string familyName)
        {
            if (string.IsNullOrWhiteSpace(familyName)) return null;
            var name = familyName.Trim();
            return Families().FirstOrDefault(f => string.Equals(f.Key, name, StringComparison.OrdinalIgnoreCase)).Value;
        }

        /// <summary>
        /// The setup a unit runs: its own copy once its family was split, else the family block. A BL reads it once
        /// per scan or method, so one scan never mixes two objects.
        /// </summary>
        public HardwareBL_DeviceType ConfigFor(string familyName, string deviceSn)
        {
            if (!string.IsNullOrWhiteSpace(familyName) && !string.IsNullOrWhiteSpace(deviceSn)
                && _unitConfigs.TryGetValue(UnitKey(familyName, deviceSn), out var unit))
                return unit;
            return FamilyBlock(familyName);
        }

        /// <summary>Whether the unit runs its own copy of the family's setup.</summary>
        public bool HasUnitConfig(string familyName, string deviceSn)
        {
            return !string.IsNullOrWhiteSpace(familyName) && !string.IsNullOrWhiteSpace(deviceSn)
                   && _unitConfigs.ContainsKey(UnitKey(familyName, deviceSn));
        }

        /// <summary>
        /// The unit's own copy, made from the family block when it has none yet (the block's current values: what
        /// the unit is running). Null for an unknown family or a blank SN.
        /// </summary>
        public HardwareBL_DeviceType EnsureUnitConfig(string familyName, string deviceSn)
        {
            if (string.IsNullOrWhiteSpace(familyName) || string.IsNullOrWhiteSpace(deviceSn)) return null;
            var key = UnitKey(familyName, deviceSn);
            if (_unitConfigs.TryGetValue(key, out var existing)) return existing;

            var family = FamilyBlock(familyName);
            if (family == null) return null;

            HardwareBL_DeviceType made = null;
            HardwareBL_DeviceType copy;
            lock (WebConfigGate)
            {
                copy = _unitConfigs.GetOrAdd(key, _ => made = family.CopyForUnit());
            }
            if (made != null && ReferenceEquals(made, copy))
                UnitConfigCreated?.Invoke(familyName.Trim(), deviceSn.Trim(), copy);
            return copy;
        }

        /// <summary>Gives every live unit of the family its own copy, frozen at what it runs now.</summary>
        private void SplitFamily(string familyName)
        {
            foreach (var sn in UnitsOf(familyName))
                EnsureUnitConfig(familyName, sn);
        }

        #endregion

        private IEnumerable<KeyValuePair<string, HardwareBL_DeviceType>> Families()
        {
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Hydra2", Hydra2type);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Hydra3", Hydra3type);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Agilent", Agilent);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Additel", Additel);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Optidew", Optidew);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("TTI22", TTI22);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Instek", Instek);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Edux1002a", Edux1002a);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Cnt90", Cnt90);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Sdg6052x", Sdg6052x);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Prodigit3111", Prodigit3111);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Hp53181a", Hp53181a);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Fluke5522a", Fluke5522a);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Fluke5322a", Fluke5322a);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("MeatestM142", MeatestM142);
            yield return new KeyValuePair<string, HardwareBL_DeviceType>("Daq9600", Daq9600);
        }

        /// <summary>Maps the app's Rate free-text ('איטי'/'מהיר', 'slow'/'fast') to the BL rate enum.</summary>
        private static HardwareBL_DeviceType.MeasurementRates? ParseRate(string rate)
        {
            if (string.IsNullOrWhiteSpace(rate)) return null;
            var r = rate.Trim();
            if (r.IndexOf("מהיר", StringComparison.Ordinal) >= 0 || r.IndexOf("fast", StringComparison.OrdinalIgnoreCase) >= 0)
                return HardwareBL_DeviceType.MeasurementRates.FAST;
            if (r.IndexOf("איטי", StringComparison.Ordinal) >= 0 || r.IndexOf("slow", StringComparison.OrdinalIgnoreCase) >= 0)
                return HardwareBL_DeviceType.MeasurementRates.SLOW;
            return null;
        }

        /// <summary>
        /// Parses a channel list into a distinct, ordered set. Accepts the web app's format
        /// (space-separated with ranges, e.g. "0-10 11 20-23" or "1-5") as well as comma-separated
        /// (e.g. the DB ChannelList "0,1,2"). Ranges "a-b" are expanded inclusively.
        /// Public because the WebSocket host labels readings per channel from the same BatchChannels
        /// text (MBA-967), and two parsers of one field would sooner or later disagree on a channel.
        /// </summary>
        public static List<int> ParseChannels(string spec)
        {
            var set = new SortedSet<int>();
            if (!string.IsNullOrWhiteSpace(spec))
            {
                var tokens = spec.Replace(',', ' ').Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                foreach (var raw in tokens)
                {
                    var token = raw.Trim();
                    var dash = token.IndexOf('-');
                    if (dash > 0 && dash < token.Length - 1)
                    {
                        if (int.TryParse(token.Substring(0, dash).Trim(), out var lo)
                            && int.TryParse(token.Substring(dash + 1).Trim(), out var hi)
                            && hi >= lo && hi - lo < 10000)
                        {
                            for (var ch = lo; ch <= hi; ch++) set.Add(ch);
                        }
                    }
                    else if (int.TryParse(token, out var single))
                    {
                        set.Add(single);
                    }
                }
            }
            return set.ToList();
        }

        /// <summary>MBA-967: the distinct, ascending union of two channel lists.</summary>
        private static List<int> UnionChannels(IEnumerable<int> current, IEnumerable<int> added)
        {
            var set = new SortedSet<int>(current ?? Enumerable.Empty<int>());
            set.UnionWith(added ?? Enumerable.Empty<int>());
            return set.ToList();
        }

        /// <summary>
        /// MBA-485: applies a logger configuration pushed by the web app over WebSocket
        /// (CMD:"LoggerConfiguration") to the in-memory per-family settings, so the BL drives the
        /// device by what the logged-in operator configured — no DB and no restart. Routes to the
        /// family whose <see cref="HardwareBL_DeviceType.Masters"/> includes <paramref name="loggerId"/>.
        /// Returns a short summary of what changed, or null if no family matched / nothing applied.
        /// Mutates in place (the BL holds the same instance), so it takes effect on the next scan setup.
        /// </summary>
        public string ApplyWebSocketConfig(string loggerId, string rate, string interval, string channelsCsv)
        {
            return ApplyWebSocketConfig(loggerId, rate, interval, channelsCsv, addChannels: false, loggerSerial: null, out _);
        }

        /// <summary>
        /// MBA-1129: as <see cref="ApplyWebSocketConfig(string,string,string,string)"/>, for the logger whose unit
        /// reports <paramref name="loggerSerial"/> (null when the app sent none). <paramref name="routed"/> says which
        /// family, and which unit, the setup went to - the devices to set up again - or null when it was held.
        /// </summary>
        public string ApplyWebSocketConfig(string loggerId, string loggerSerial, string rate, string interval, string channelsCsv,
                                           out WebConfigTarget routed)
        {
            return ApplyWebSocketConfig(loggerId, rate, interval, channelsCsv, addChannels: false, loggerSerial: loggerSerial, out routed);
        }

        /// <summary>
        /// MBA-967: applies the channels of one sensor (CMD:"SensorsAssociation") by ADDING them to the
        /// logger's channel list instead of replacing it. One Confirm sends LoggerConfiguration with
        /// every channel of the logger and then one SensorsAssociation per sensor, each carrying only
        /// that sensor's channels. When each of those replaced the list, sensor A on 1-3 and sensor B
        /// on 4-6 left the logger scanning 4-6 only - A's channels were never measured. The list is
        /// set by LoggerConfiguration; a sensor can only add to it. A sensor whose channels are all
        /// present already changes nothing and returns null, so it never triggers a re-init.
        /// Held (unidentified-logger) configurations get the same union.
        /// </summary>
        public string AddWebSocketSensorChannels(string loggerId, string channelsCsv)
        {
            return ApplyWebSocketConfig(loggerId, null, null, channelsCsv, addChannels: true, loggerSerial: null, out _);
        }

        /// <summary>MBA-1129: as <see cref="AddWebSocketSensorChannels(string,string)"/>, routed by the logger's unit serial.</summary>
        public string AddWebSocketSensorChannels(string loggerId, string loggerSerial, string channelsCsv, out WebConfigTarget routed)
        {
            return ApplyWebSocketConfig(loggerId, null, null, channelsCsv, addChannels: true, loggerSerial: loggerSerial, out routed);
        }

        private string ApplyWebSocketConfig(string loggerId, string rate, string interval, string channelsCsv, bool addChannels,
                                            string loggerSerial, out WebConfigTarget routed)
        {
            routed = null;
            if (string.IsNullOrWhiteSpace(loggerId)) return null;
            var id = loggerId.Trim();

            if (!TryRoute(id, loggerSerial, out routed))
            {
                // review of #181: a setup no unit can be told to take is reported as not applied, not held
                if (routed?.Ambiguous != true)
                    HoldPendingWebSocketConfig(id, rate, interval, channelsCsv, DateTime.UtcNow, addChannels, routed?.Serial);
                routed = null;
                return null;
            }

            // A routed message supersedes anything held for this logger from before it was identified.
            ClearPendingWebSocketConfig(id);

            return ApplyTo(routed.Config, routed.Name, id, rate, interval, channelsCsv, addChannels);
        }

        /// <summary>
        /// MBA-1129: where a logger's setup goes. <see cref="Family"/> is the settings family; <see cref="UnitSn"/>
        /// the one unit whose own copy it is written to, or null for the family block (every unit of the family that
        /// has no copy of its own).
        /// </summary>
        public sealed class WebConfigTarget
        {
            public string Family { get; internal set; }
            public string UnitSn { get; internal set; }
            internal HardwareBL_DeviceType Config;
            internal string Name;
            /// <summary>The serial the message named or the logger is bound to; kept with a held setup.</summary>
            internal string Serial;
            /// <summary>Not routed and not to be held: several units could be the logger's (review of #181).</summary>
            internal bool Ambiguous;
        }

        /*  MBA-1129: which setup a message for logger M goes to. Its serial - from the message, else the one M was
            bound to by an earlier message - finds M's unit among the live ones. A unit alone in its family keeps
            the family block, as before; with another unit of the family live, every unit of the family gets its
            own copy and only M's changes. Without a live unit of that serial, the family is routed as before
            (Masters, else the one live family, see below):
              - one unit of it live: that unit only when it reports no serial (it cannot be told apart; the app
                warns the operator). A unit reporting a different serial is another device: the setup is held for
                M's own unit and the app blocks Confirm (Jira MBA-1129 39466);
              - none live, in a family that keeps units (UnitFamilies): held for M's unit, not written into the
                family block;
              - several: only a unit that reports no serial can be M's; with none, M's unit is not identified
                yet and the setup is held for it;
              - a message with no serial at all keeps today's rule: the family block.

            The operator's screen is authoritative about which logger is on the bench, and the app sends that
            logger's MABA id. Requiring the id to appear in a Masters list written into HydraBL_Settings.json by
            hand meant that on every station whose logger was not the one the file happened to name, the whole
            message was dropped and the device kept the file's default of twenty channels - which is also what
            made start-up take about a minute, at two seconds per channel (MBA-962).

            So when the id is unknown, fall back to the family a live device is actually driving. Only when
            exactly one is live: with two loggers connected there is no honest way to decide which one the
            message is about, and guessing would configure the wrong instrument. Masters is deliberately NOT
            extended here - it selects correction curves, and a channel list must not quietly change which
            corrections a reading gets.  */

        /// <returns>False when the setup must be held; <paramref name="routed"/> then carries only the serial.</returns>
        private bool TryRoute(string id, string loggerSerial, out WebConfigTarget routed)
        {
            var serial = DeviceUnitSn.NormalizeSerial(loggerSerial) != null ? loggerSerial.Trim() : null;
            if (serial != null) LoggerUnitBindings.Bind(id, serial);
            else serial = LoggerUnitBindings.SerialOf(id);

            routed = new WebConfigTarget { Serial = serial };

            if (serial != null && TryFindUnitBySerial(serial, out var unitFamily, out var unitSn))
            {
                if (UnitsOf(unitFamily).Count > 1 || HasUnitConfig(unitFamily, unitSn))
                    return RouteToUnit(routed, unitFamily, unitSn, "unit " + DeviceUnitSn.SerialOf(unitSn));
                return RouteToFamily(routed, unitFamily, null);
            }

            // review of #181 (round 2): its unit was live and its link dropped - still that unit. Its own copy takes the
            // setup (applied when the unit is back); without a copy the setup waits for it. Never another unit.
            if (serial != null && TryFindKnownUnitBySerial(serial, out var droppedFamily, out var droppedSn, out _))
            {
                if (HasUnitConfig(droppedFamily, droppedSn))
                    return RouteToUnit(routed, droppedFamily, droppedSn, "unit " + DeviceUnitSn.SerialOf(droppedSn) + ", disconnected");
                return false;
            }

            // review of #181: its unit is plugged in but not identified yet (port discovery heard it) - wait for it
            // rather than set up another logger's unit
            if (serial != null && IsUnitSeenBeforeIdentification(serial))
                return false;

            var family = ResolveLiveFamilyKey(id);
            if (family == null) return false;

            var units = UnitsOf(family);

            // Decision 2026-12-30 (Jira MBA-1129): the one unit connected reports a serial, and it is not the logger's -
            // it is another device. The setup waits for the logger's own unit; the dialog blocks Confirm and names the
            // device that is connected. Only a unit with no serial cannot be told apart, and still takes it.
            if (serial != null && units.Count == 1 && DeviceUnitSn.SerialOf(units[0]) != null)
                return false;

            // Review of #181 (round 3): the same decision with no unit of the family connected - the setup waits for
            // the logger's unit rather than go into the family block every unit identified later would run. Only for
            // the families that keep units (UnitFamilies); the others never register one and are routed as before.
            if (serial != null && units.Count == 0 && UnitFamilies.Contains(family))
                return false;

            if (units.Count <= 1)
            {
                var how = IsInMasters(family, id) ? null : "matched by the live device, not by Masters";
                return units.Count == 1 && HasUnitConfig(family, units[0])
                    ? RouteToUnit(routed, family, units[0], how)
                    : RouteToFamily(routed, family, how);
            }

            if (serial != null)
            {
                var noSerial = units.Where(u => DeviceUnitSn.SerialOf(u) == null).ToList();
                return noSerial.Count == 1 && RouteToUnit(routed, family, noSerial[0], "the one unit with no serial");
            }

            // No serial at all: the family block, as before - while no unit of the family has a copy of its own.
            if (!units.Any(u => HasUnitConfig(family, u)))
                return RouteToFamily(routed, family, null);

            // Split already (review of #181): the family block reaches no unit, so the one unit not bound to another
            // logger takes it; with none or several, nothing is applied.
            var free = units.Where(u =>
            {
                var bound = LoggerUnitBindings.LoggerIdOfDevice(u);
                return bound == null || string.Equals(bound, id, StringComparison.OrdinalIgnoreCase);
            }).ToList();
            if (free.Count == 1)
                return RouteToUnit(routed, family, free[0], "the one unit not bound to another logger");
            routed.Ambiguous = true;
            return false;
        }

        private bool RouteToFamily(WebConfigTarget routed, string family, string how)
        {
            routed.Family = family;
            routed.Config = FamilyBlock(family);
            routed.Name = how == null ? family : family + " (" + how + ")";
            return routed.Config != null;
        }

        private bool RouteToUnit(WebConfigTarget routed, string family, string unitSn, string how)
        {
            SplitFamily(family);
            routed.Family = family;
            routed.UnitSn = unitSn;
            routed.Config = EnsureUnitConfig(family, unitSn);
            routed.Name = family + " " + unitSn + (how == null ? "" : " (" + how + ")");
            return routed.Config != null;
        }

        private bool IsInMasters(string family, string id)
        {
            var masters = FamilyBlock(family)?.Masters;
            return masters != null && masters.Any(m => string.Equals((m ?? "").Trim(), id, StringComparison.OrdinalIgnoreCase));
        }

        /// <summary>
        /// MBA-1113: guards a family's rate, interval and channels between the web app's configuration (applied on
        /// the WebSocket thread) and the database's (a sign-in reload, on a pool thread), together with
        /// the family's RateStamp, IntervalStamp and ChannelsStamp.
        /// </summary>
        public static readonly object WebConfigGate = new object();

        private static long _webConfigStamp;

        /// <summary>
        /// MBA-1113: the stamp of the last web configuration applied to any family (0 before the first). A sign-in
        /// reload takes it when the sign-in arrives; a field whose own stamp is higher was set by the page after that
        /// sign-in, and the reload leaves it as the page set it.
        /// </summary>
        public static long CurrentWebConfigStamp => System.Threading.Interlocked.Read(ref _webConfigStamp);

        private static string ApplyTo(HardwareBL_DeviceType target, string targetName, string id,
                                      string rate, string interval, string channelsCsv, bool addChannels = false)
        {
            lock (WebConfigGate)
            {
                /*  Each field the message carries a value for is stamped, even when the value does not differ: the
                    page has said what it wants, and the database must not undo it. A field the message leaves out
                    (a SensorsAssociation's rate and interval) is not, so the database may still set it. */
                var stamp = System.Threading.Interlocked.Increment(ref _webConfigStamp);
                if (ParseRate(rate).HasValue) target.RateStamp = stamp;
                if (int.TryParse((interval ?? "").Trim(), out var iv) && iv > 0) target.IntervalStamp = stamp;
                if (ParseChannels(channelsCsv).Count > 0) target.ChannelsStamp = stamp;
                return ApplyToUnderGate(target, targetName, id, rate, interval, channelsCsv, addChannels);
            }
        }

        private static string ApplyToUnderGate(HardwareBL_DeviceType target, string targetName, string id,
                                               string rate, string interval, string channelsCsv, bool addChannels)
        {
            /*  MBA-974: only report a field as applied when it actually differs from what target
                already holds. Before this, resending the same rate/interval/channels (e.g. the app
                re-sending SensorsAssociation because an unrelated field like units changed) always
                reported "applied", even though nothing was new - which would make a live-hardware
                reinitialization triggered on "applied != null" fire on every no-op resend instead of
                only on a genuine change. */
            var applied = new List<string>();

            var r = ParseRate(rate);
            if (r.HasValue && target.MeasurementRate != r.Value) { target.MeasurementRate = r.Value; applied.Add("rate=" + r.Value); }

            if (int.TryParse((interval ?? "").Trim(), out var iv) && iv > 0 && target.Interval != iv) { target.Interval = iv; applied.Add("interval=" + iv); }

            var chans = ParseChannels(channelsCsv);
            // MBA-967: a sensor's channels join the list (see AddWebSocketSensorChannels). Checked as
            // containment first, so channels already present change nothing even when the current
            // list is not in ascending order (a hand-written settings file need not be).
            if (addChannels && chans.Count > 0)
            {
                var current = target.Channels ?? new List<int>();
                chans = chans.All(current.Contains) ? new List<int>() : UnionChannels(current, chans);
            }
            if (chans.Count > 0 && !chans.SequenceEqual(target.Channels ?? new List<int>()))
            {
                target.Channels = chans;
                applied.Add("channels=[" + string.Join(",", chans) + "]");
            }

            if (applied.Count == 0) return null;
            return string.Format("{0} (master {1}): {2}", targetName, id, string.Join(", ", applied));
        }

        /// <summary>
        /// MBA-1007: the families whose BL compensates each channel with its own associated sensor. The
        /// others still compensate with <see cref="HardwareBL_DeviceType.Masters"/>, so a sensor is not
        /// recorded for them - the log would name a sensor that is not used. MBA-1127: the 34401A (Agilent)
        /// converts with the PRT the app associated (Nofar, Jira 39477).
        /// </summary>
        public static readonly IReadOnlyCollection<string> ChannelMasterFamilies =
            new HashSet<string>(new[] { "Hydra2", "Daq9600", "Agilent" }, StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// MBA-1007: records that <paramref name="channelsCsv"/> of logger <paramref name="loggerId"/>
        /// carry sensor <paramref name="masterId"/>, so their readings are compensated with that sensor's
        /// certificate rather than the settings file's master. Routed exactly as the channel list is
        /// (<see cref="ResolveLiveFamilyKey"/>), and held the same way when no logger is identified yet,
        /// because the first Confirm arrives before identification.
        /// <para>
        /// The map is per family, not per connection like the labels: a reading is compensated once, in the
        /// BL, before it is broadcast to every client. So, like the channel list, the last client to
        /// configure the logger decides.
        /// </para>
        /// Returns a summary for the log, or null when nothing was routed or nothing changed.
        /// </summary>
        /// <param name="replace">True for an association that is the whole channel list (no LoggerConfiguration on its connection).</param>
        public string SetWebSocketChannelMasters(string loggerId, string channelsCsv, string masterId, bool replace)
        {
            return SetWebSocketChannelMasters(loggerId, null, channelsCsv, masterId, replace);
        }

        /// <summary>MBA-1129: as <see cref="SetWebSocketChannelMasters(string,string,string,bool)"/>, routed by the logger's unit serial.</summary>
        public string SetWebSocketChannelMasters(string loggerId, string loggerSerial, string channelsCsv, string masterId, bool replace)
        {
            if (string.IsNullOrWhiteSpace(loggerId) || string.IsNullOrWhiteSpace(masterId)) return null;
            var id = loggerId.Trim();
            var master = masterId.Trim();
            var channels = ParseChannels(channelsCsv);

            if (!TryRouteChannelMasters(id, loggerSerial, out var key, out var target, out var serial))
            {
                if (key == null) HoldPendingChannelMasters(id, m => m.With(channels, master, replace), DateTime.UtcNow, serial);
                return null;
            }

            var before = target.ChannelMasters ?? ChannelMasterMap.Empty;
            var after = before.With(channels, master, replace);
            target.ChannelMasters = after;
            var text = after.ToString();
            if (text == before.ToString() && string.Equals(after.Last, before.Last, StringComparison.OrdinalIgnoreCase)) return null;
            return string.Format("{0} (logger {1}): compensation {2}", key, id, text);
        }

        /// <summary>
        /// MBA-1007 (review of #41): a LoggerConfiguration forgets which sensor each channel carried, keeping
        /// the last one. It clears the logger's channel labels too, so a channel no association names again
        /// was labelled with the last association but still compensated with its old sensor - run 1 had
        /// 31-98 on 11-14, run 2 associated 21-675 with 11-13 only, and channel 14 was shown as 21-675 and
        /// corrected as 31-98. Keeping <see cref="ChannelMasterMap.Last"/> means a scan that lands between
        /// the configuration and its associations (the graph screen re-sends both mid-run) is compensated
        /// with the previous sensor, the one it is labelled with, never with the settings file's master.
        /// </summary>
        public string ClearWebSocketChannelMasters(string loggerId)
        {
            return ClearWebSocketChannelMasters(loggerId, null);
        }

        /// <summary>MBA-1129: as <see cref="ClearWebSocketChannelMasters(string)"/>, routed by the logger's unit serial.</summary>
        public string ClearWebSocketChannelMasters(string loggerId, string loggerSerial)
        {
            if (string.IsNullOrWhiteSpace(loggerId)) return null;
            var id = loggerId.Trim();

            if (!TryRouteChannelMasters(id, loggerSerial, out var key, out var target, out var serial))
            {
                if (key == null) HoldPendingChannelMasters(id, m => m.WithoutChannels(), DateTime.UtcNow, serial);
                return null;
            }

            var before = target.ChannelMasters ?? ChannelMasterMap.Empty;
            if (before.ByChannel.Count == 0) return null;
            target.ChannelMasters = before.WithoutChannels();
            return string.Format("{0} (logger {1}): compensation per channel cleared, {2} until the sensors are associated again",
                key, id, before.Last ?? "the settings file's master");
        }

        /// <summary>
        /// MBA-1007: the family a logger's sensors are recorded on. False with a null key when no logger is
        /// identified yet (the caller holds them), false with a key when that family does not compensate per
        /// channel (<see cref="ChannelMasterFamilies"/>).
        /// </summary>
        /// <param name="serial">The serial the logger is known by, for a held setup (MBA-1129).</param>
        private bool TryRouteChannelMasters(string loggerId, string loggerSerial, out string key, out HardwareBL_DeviceType target,
                                            out string serial)
        {
            var routable = TryRoute(loggerId, loggerSerial, out var routed);
            serial = routed?.Serial;
            key = routable ? routed.Family : null;
            // review of #181: an ambiguous one is neither applied nor held - a non-null key says "do not hold"
            if (!routable && routed?.Ambiguous == true) key = "";
            target = null;
            if (key == null || !ChannelMasterFamilies.Contains(key)) return false;
            key = key + (routed.UnitSn == null ? "" : " " + routed.UnitSn);
            target = routed.Config;
            return target != null;
        }

        /// <summary>
        /// MBA-1012 PR 5: one logger's setup from the session journal, applied straight to the family the
        /// session bound it to (<c>LoggerBound.family</c>) - not routed by its MABA id like a message from the
        /// app. Routing falls back to the single live family, which after a restart is the FIRST logger's
        /// family by the time a second is identified, and would put the second logger's channels and sensors
        /// on the first. Replaces the family's channel list, rate and interval, and its per-channel sensors,
        /// as a Confirm does; drops anything held for the logger. Null when the family is unknown.
        /// </summary>
        /// <param name="sensors">Each sensor's MABA id and its channels.</param>
        public string RestoreFamilyConfig(string familyName, string loggerId, string rate, string interval, string channelsCsv,
                                          IEnumerable<KeyValuePair<string, string>> sensors)
        {
            if (string.IsNullOrWhiteSpace(familyName) || string.IsNullOrWhiteSpace(loggerId)) return null;
            var fam = Families().FirstOrDefault(f => string.Equals(f.Key, familyName.Trim(), StringComparison.OrdinalIgnoreCase));
            if (fam.Value == null) return null;

            return RestoreInto(fam.Key, fam.Value, fam.Key + " (restored from the session journal)", loggerId.Trim(),
                               rate, interval, channelsCsv, sensors);
        }

        /// <summary>
        /// MBA-1129: as <see cref="RestoreFamilyConfig"/>, into the unit's own copy of its family's setup - for a session
        /// that ran two units of the family, each restored with its own setup. Null when the family is unknown.
        /// </summary>
        public string RestoreUnitConfig(string familyName, string deviceSn, string loggerId, string rate, string interval,
                                        string channelsCsv, IEnumerable<KeyValuePair<string, string>> sensors)
        {
            if (string.IsNullOrWhiteSpace(familyName) || string.IsNullOrWhiteSpace(loggerId) || string.IsNullOrWhiteSpace(deviceSn)) return null;
            var fam = Families().FirstOrDefault(f => string.Equals(f.Key, familyName.Trim(), StringComparison.OrdinalIgnoreCase));
            if (fam.Value == null) return null;
            var copy = EnsureUnitConfig(fam.Key, deviceSn);
            if (copy == null) return null;

            return RestoreInto(fam.Key, copy, fam.Key + " " + deviceSn.Trim() + " (restored from the session journal)", loggerId.Trim(),
                               rate, interval, channelsCsv, sensors);
        }

        private string RestoreInto(string family, HardwareBL_DeviceType target, string name, string id, string rate, string interval,
                                   string channelsCsv, IEnumerable<KeyValuePair<string, string>> sensors)
        {
            ClearPendingWebSocketConfig(id);
            var summary = ApplyTo(target, name, id, rate, interval, channelsCsv);

            if (ChannelMasterFamilies.Contains(family))
            {
                var map = ChannelMasterMap.Empty;
                foreach (var sensor in sensors ?? Enumerable.Empty<KeyValuePair<string, string>>())
                {
                    if (string.IsNullOrWhiteSpace(sensor.Key)) continue;
                    map = map.With(ParseChannels(sensor.Value), sensor.Key.Trim(), replace: false);
                }
                if (!map.IsEmpty || !target.ChannelMasters.IsEmpty)
                {
                    target.ChannelMasters = map;
                    summary = (summary ?? string.Format("{0} (master {1}): ", name, id)) + (summary == null ? "" : ", ") + "compensation " + map;
                }
            }
            return summary ?? name + ": unchanged";
        }

        #region configuration that arrives before the logger is identified (MBA-967)

        /*  On the operator's first Confirm the app sends LoggerConfiguration, SensorsAssociation and
            Status:Start together, in that order. Identification waits for the Start, so when the
            channel list arrives no BL is live and the logger's MABA id is normally not in any
            Masters list: nothing can be routed, and the list used to be dropped ("no matching
            family ... kept current settings"). The logger was then set up from the settings file -
            twenty channels on Nofar's station - and only the second Confirm, arriving while it was
            live, applied the operator's channels. Measured 2026-09-30: channels 1,3,5,6,7 selected,
            FUNC sent for 1,11,15,5,2,3.

            So an unroutable message is held, and the BL applies it as it registers - before its
            channel-setup state runs - so the first init already uses the operator's channels. It is
            held per logger id (a later message for the same logger merges into it), and it expires:
            a list typed long ago must not configure an instrument plugged in much later.

            The BL cannot tell which held configuration is its own. Identification yields the
            logger's serial number ("FLUKE,2625A,..."), and nothing on the server maps that to the
            MABA id the app sends (21-337). So a configuration is applied only when it is the only one
            held. With two - the app configured loggers A and B before either was identified - applying
            either could set up A with B's channels, rate and interval; none is applied, both are
            dropped, and the second Confirm, arriving while the logger is live, configures it by the
            normal path.  */

        private sealed class PendingWebSocketConfig
        {
            public string LoggerId;
            public string Rate;
            public string Interval;
            public string Channels;
            /// <summary>MBA-1007: the sensor on each channel, held with the channel list it came with.</summary>
            public ChannelMasterMap ChannelMasters = ChannelMasterMap.Empty;
            public DateTime ReceivedUtc;
            /// <summary>MBA-1129: the serial of the logger's unit, when known; such a setup waits for that unit.</summary>
            public string Serial;
        }

        /// <summary>Held configurations by logger id. Guarded by <see cref="_activeFamiliesLock"/>.</summary>
        private static readonly Dictionary<string, PendingWebSocketConfig> _pendingConfigs =
            new Dictionary<string, PendingWebSocketConfig>(StringComparer.OrdinalIgnoreCase);

        /// <summary>How long a held configuration waits for a logger to be identified.</summary>
        public static readonly TimeSpan PendingConfigLifetime = TimeSpan.FromMinutes(5);

        /// <param name="addChannels">
        /// MBA-967: true for a SensorsAssociation - its channels join the held list rather than
        /// replace it, for the same reason as on a live logger (sensor A on 1-3, then B on 4-6, must
        /// leave 1-6 held, not 4-6).
        /// </param>
        /// <param name="serial">MBA-1129: the serial of the logger's unit, when known.</param>
        internal static void HoldPendingWebSocketConfig(string loggerId, string rate, string interval, string channelsCsv, DateTime nowUtc,
                                                        bool addChannels = false, string serial = null)
        {
            lock (_activeFamiliesLock)
            {
                if (!_pendingConfigs.TryGetValue(loggerId, out var p) || nowUtc - p.ReceivedUtc > PendingConfigLifetime)
                {
                    p = new PendingWebSocketConfig { LoggerId = loggerId };
                }
                if (serial != null) p.Serial = serial;

                // Merge: SensorsAssociation carries channels only, LoggerConfiguration all three.
                if (!string.IsNullOrWhiteSpace(rate)) p.Rate = rate;
                if (!string.IsNullOrWhiteSpace(interval)) p.Interval = interval;
                if (!string.IsNullOrWhiteSpace(channelsCsv))
                {
                    p.Channels = addChannels && !string.IsNullOrWhiteSpace(p.Channels)
                        ? string.Join(",", UnionChannels(ParseChannels(p.Channels), ParseChannels(channelsCsv)))
                        : channelsCsv;
                }
                p.ReceivedUtc = nowUtc;
                _pendingConfigs[loggerId] = p;
            }
        }

        /// <summary>MBA-1007: applies <paramref name="change"/> to the sensors held with the logger's held configuration.</summary>
        internal static void HoldPendingChannelMasters(string loggerId, Func<ChannelMasterMap, ChannelMasterMap> change, DateTime nowUtc,
                                                       string serial = null)
        {
            lock (_activeFamiliesLock)
            {
                if (!_pendingConfigs.TryGetValue(loggerId, out var p) || nowUtc - p.ReceivedUtc > PendingConfigLifetime)
                {
                    p = new PendingWebSocketConfig { LoggerId = loggerId };
                }
                if (serial != null) p.Serial = serial;

                p.ChannelMasters = change(p.ChannelMasters ?? ChannelMasterMap.Empty);
                p.ReceivedUtc = nowUtc;
                _pendingConfigs[loggerId] = p;
            }
        }

        /// <summary>Drops every held configuration.</summary>
        public static void ClearPendingWebSocketConfig()
        {
            lock (_activeFamiliesLock) { _pendingConfigs.Clear(); }
        }

        /// <summary>Drops the held configuration of one logger, when a message for it has been routed.</summary>
        private static void ClearPendingWebSocketConfig(string loggerId)
        {
            lock (_activeFamiliesLock) { _pendingConfigs.Remove(loggerId); }
        }

        /// <summary>True when a configuration for <paramref name="loggerId"/> is held. For the log line that says so.</summary>
        public static bool IsWebSocketConfigHeld(string loggerId)
        {
            if (string.IsNullOrWhiteSpace(loggerId)) return false;
            lock (_activeFamiliesLock) { return _pendingConfigs.ContainsKey(loggerId.Trim()); }
        }

        /// <summary>
        /// Called by a BL as it registers its family, before it sets the instrument up: applies and
        /// clears a configuration held because it arrived before any logger was identified. Returns a
        /// summary of what changed, or null when nothing was held, it expired, it changed nothing, or
        /// more than one logger's configuration was held.
        /// </summary>
        public string ApplyPendingWebSocketConfig(string familyName, DateTime nowUtc)
        {
            return ApplyPendingWebSocketConfig(familyName, nowUtc, out _);
        }

        /// <param name="familyName">The family of the BL that is registering.</param>
        /// <param name="nowUtc">Now, for the expiry.</param>
        /// <param name="ambiguousLoggerIds">
        /// When configurations for more than one logger were held, their ids, comma-separated - none
        /// was applied and all were dropped. Otherwise null.
        /// </param>
        public string ApplyPendingWebSocketConfig(string familyName, DateTime nowUtc, out string ambiguousLoggerIds)
        {
            return ApplyPendingWebSocketConfig(familyName, null, nowUtc, out ambiguousLoggerIds);
        }

        /// <summary>
        /// MBA-1129: as <see cref="ApplyPendingWebSocketConfig(string,DateTime,out string)"/>, for the unit
        /// <paramref name="deviceSn"/> of the family, which must already be registered
        /// (<see cref="RegisterActiveUnit"/>). A setup held for this unit's serial is applied first, routed like a
        /// message (so a second unit of the family gets its own copy). Otherwise the old rule runs over the setups
        /// that do not wait for another live unit: one is applied, several are ambiguous. Setups held for the serial
        /// of a unit not identified yet stay held for it.
        /// </summary>
        /// <param name="deviceSn">The unit's SN; null for a BL that keeps one setup per family (every held setup is a candidate, as before).</param>
        public string ApplyPendingWebSocketConfig(string familyName, string deviceSn, DateTime nowUtc, out string ambiguousLoggerIds)
        {
            ambiguousLoggerIds = null;
            var unitSerial = DeviceUnitSn.SerialOf(deviceSn);
            PendingWebSocketConfig mine = null;
            List<PendingWebSocketConfig> candidates;
            lock (_activeFamiliesLock)
            {
                var live = _pendingConfigs.Values.Where(c => nowUtc - c.ReceivedUtc <= PendingConfigLifetime).ToList();
                if (deviceSn != null)
                {
                    mine = live.Where(c => DeviceUnitSn.SameSerial(c.Serial, unitSerial))
                               .OrderByDescending(c => c.ReceivedUtc).FirstOrDefault();
                }

                if (mine != null)
                {
                    candidates = new List<PendingWebSocketConfig>();
                    _pendingConfigs.Remove(mine.LoggerId);
                }
                else if (deviceSn == null)
                {
                    candidates = live;
                }
                else
                {
                    // a setup that names a serial no live unit reports may be this unit's when it reports none
                    // (review of #181: nor when its own unit was heard by port discovery and is about to be identified)
                    candidates = live.Where(c => c.Serial == null
                                                 || (unitSerial == null && !IsLiveSerialUnlocked(c.Serial)
                                                     && !_seenSerials.Contains(DeviceUnitSn.NormalizeSerial(c.Serial) ?? ""))).ToList();
                }

                // review of #181: ambiguous - drop the setups that name no serial; one held for a serial waits for its unit
                foreach (var c in candidates.Where(c => candidates.Count == 1 || c.Serial == null))
                    _pendingConfigs.Remove(c.LoggerId);
                foreach (var key in _pendingConfigs.Where(kv => nowUtc - kv.Value.ReceivedUtc > PendingConfigLifetime).Select(kv => kv.Key).ToList())
                    _pendingConfigs.Remove(key);
            }

            if (mine != null)
                return ApplyHeld(mine, familyName, deviceSn, routeBySerial: true);

            if (candidates.Count == 0) return null;
            if (candidates.Count > 1)
            {
                ambiguousLoggerIds = string.Join(",", candidates.Select(c => c.LoggerId).OrderBy(id => id, StringComparer.OrdinalIgnoreCase));
                return null;
            }

            return ApplyHeld(candidates[0], familyName, deviceSn, routeBySerial: false);
        }

        /// <summary>Whether a live unit reports <paramref name="serial"/>. Call under <see cref="_activeFamiliesLock"/>.</summary>
        private static bool IsLiveSerialUnlocked(string serial)
        {
            return _activeUnits.Values.Any(units => units.Any(u => DeviceUnitSn.SameSerial(DeviceUnitSn.SerialOf(u), serial)));
        }

        private string ApplyHeld(PendingWebSocketConfig p, string familyName, string deviceSn, bool routeBySerial)
        {
            WebConfigTarget routed = null;
            if (routeBySerial && TryRoute(p.LoggerId, p.Serial, out var bySerial))
                routed = bySerial;

            string family;
            HardwareBL_DeviceType target;
            string name;
            if (routed != null)
            {
                family = routed.Family;
                target = routed.Config;
                name = routed.Name + " (held until the logger was identified)";
            }
            else
            {
                var fam = Families().FirstOrDefault(f => string.Equals(f.Key, familyName, StringComparison.OrdinalIgnoreCase));
                if (fam.Value == null) return null;
                family = fam.Key;
                // review of #181: with another unit of the family live, this setup is this unit's only - written to its
                // own copy, so the other unit's channel list does not change under it
                var ownCopy = deviceSn != null && (HasUnitConfig(fam.Key, deviceSn) || UnitsOf(fam.Key).Count > 1);
                if (ownCopy) SplitFamily(fam.Key);
                target = ownCopy ? EnsureUnitConfig(fam.Key, deviceSn) : fam.Value;
                name = fam.Key + (ownCopy ? " " + deviceSn : "") + " (held until the logger was identified)";
                if (p.Serial != null) LoggerUnitBindings.Bind(p.LoggerId, p.Serial);
            }

            var summary = ApplyTo(target, name, p.LoggerId, p.Rate, p.Interval, p.Channels);

            // MBA-1007: the sensors came with the same Confirm, so they replace whatever the
            // family was compensating with, the way its channel list was just replaced.
            if (p.ChannelMasters != null && !p.ChannelMasters.IsEmpty && ChannelMasterFamilies.Contains(family))
            {
                target.ChannelMasters = p.ChannelMasters;
                summary = (summary ?? string.Format("{0} (master {1}): ", name, p.LoggerId)) +
                          (summary == null ? "" : ", ") + "compensation " + p.ChannelMasters;
            }
            return summary;
        }

        #endregion

        /// <summary>
        /// MBA-974: resolves which settings family a LoggerID's config would apply to, without
        /// mutating anything - the exact same routing rule as <see cref="ApplyWebSocketConfig"/>
        /// (Masters match, else the single live family). Kept as a small, deliberately duplicated
        /// sibling rather than refactored out of that already-proven-correct method, so a live
        /// reconfiguration's hardware re-init target is resolved the same way the settings write was,
        /// without risking a change to the routing logic actually driving connected instruments today.
        /// </summary>
        public string ResolveLiveFamilyKey(string loggerId)
        {
            if (string.IsNullOrWhiteSpace(loggerId)) return null;
            var id = loggerId.Trim();

            foreach (var fam in Families())
            {
                if (fam.Value?.Masters != null &&
                    fam.Value.Masters.Any(m => string.Equals((m ?? "").Trim(), id, StringComparison.OrdinalIgnoreCase)))
                {
                    return fam.Key;
                }
            }

            var live = ActiveFamilies();
            return live.Count == 1 ? live[0] : null;
        }

        #endregion

        #region static

        [ExcludeFromCodeCoverage]
        public static string GetSettingFolder()
        {
            var folderName = Path.Combine(
                     Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location),
                  DEFAULT_SETTINGS_FOLDER);
            Directory.CreateDirectory(folderName);
            return folderName;
        }

        [ExcludeFromCodeCoverage]
        public static string GetSettingsFullPath()
        {
            return Path.Combine(GetSettingFolder(), DEFAULT_FILE_NAME);
        }

        public static HardwareBL_Settings Read(bool CreateWhenMissing = true)
        {
            if (_settings != null)
            {
                return _settings;
            }
            var filenamePath = GetSettingsFullPath();
            try
            {
                if (File.Exists(filenamePath))
                {
                    var Jset = new JsonSerializerSettings()
                    {
                        Formatting = Formatting.Indented
                    };


                    using (var st = new FileStream(filenamePath, FileMode.OpenOrCreate, FileAccess.Read))
                    {
                        using (var txtReader = new StreamReader(st))
                        {
                            using (var jReader = new JsonTextReader(txtReader))
                            {
                                var jSer = JsonSerializer.Create(Jset);
                                _settings = jSer.Deserialize(jReader, typeof(HardwareBL_Settings)) as HardwareBL_Settings;
                            }
                        }
                    }
                }
            }
            catch
            {
            }

            _settings = _settings ?? CreateDefaultSettings();
            _settings.Save();

            return _settings;
        }

        #endregion
    }
}
