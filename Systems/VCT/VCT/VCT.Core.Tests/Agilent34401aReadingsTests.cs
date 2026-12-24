using Microsoft.VisualStudio.TestTools.UnitTesting;
using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// Pure interpretation logic for 34401A READ? values (over-range detection and the
    /// temperature-conversion decision).
    /// </summary>
    [TestClass]
    public class Agilent34401aReadingsTests
    {
        #region IsOverload

        [TestMethod]
        public void IsOverload_NormalValues_False()
        {
            Assert.IsFalse(Agilent34401aReadings.IsOverload(-1.7214e-05)); // ~ open-lead noise
            Assert.IsFalse(Agilent34401aReadings.IsOverload(0.0));
            Assert.IsFalse(Agilent34401aReadings.IsOverload(12345.678));
            Assert.IsFalse(Agilent34401aReadings.IsOverload(4.356e-03));
        }

        [TestMethod]
        public void IsOverload_34401aOverrangeSentinel_True()
        {
            Assert.IsTrue(Agilent34401aReadings.IsOverload(9.9e37));
            Assert.IsTrue(Agilent34401aReadings.IsOverload(-9.9e37));
        }

        [TestMethod]
        public void IsOverload_NaNOrInfinity_True()
        {
            Assert.IsTrue(Agilent34401aReadings.IsOverload(double.NaN));
            Assert.IsTrue(Agilent34401aReadings.IsOverload(double.PositiveInfinity));
            Assert.IsTrue(Agilent34401aReadings.IsOverload(double.NegativeInfinity));
        }

        #endregion

        #region RequiresTemperatureConversion

        [TestMethod]
        public void RequiresTemperatureConversion_RtdAndFrtd_True()
        {
            Assert.IsTrue(Agilent34401aReadings.RequiresTemperatureConversion(
                new SensorType { SensType = SensorType.SensorTypes.RTD }));
            Assert.IsTrue(Agilent34401aReadings.RequiresTemperatureConversion(
                new SensorType { SensType = SensorType.SensorTypes.FRTD }));
        }

        [TestMethod]
        public void RequiresTemperatureConversion_VdcNoneOrNull_False()
        {
            Assert.IsFalse(Agilent34401aReadings.RequiresTemperatureConversion(
                new SensorType
                {
                    MeasureType = SensorType.MeasureTypes.VDC,
                    SensType = SensorType.SensorTypes.None
                }));
            Assert.IsFalse(Agilent34401aReadings.RequiresTemperatureConversion(null));
        }

        #endregion

        #region MBA-1127: DC-volts mode

        private static SensorType VoltsDc() => new SensorType
        {
            MeasureType = SensorType.MeasureTypes.VoltageDC,
            SensType = SensorType.SensorTypes.None
        };

        [TestMethod]
        public void RequiresTemperatureConversion_VoltageDc_False()
        {
            // The READ? value is broadcast as measured: no Ohm -> degC through the master's coefficients.
            Assert.IsFalse(Agilent34401aReadings.RequiresTemperatureConversion(VoltsDc()));
        }

        [TestMethod]
        public void UnitsForSensor_VoltageDc_IsVolt()
        {
            Assert.AreEqual(HardwareBL_Settings.Units_Voltage, HardwareBL_Settings.UnitsForSensor(VoltsDc()));
        }

        [TestMethod]
        public void DefaultUnits_AgilentFamilyInDcVoltsMode_IsVolt()
        {
            // What a station sends when the app has associated no sensor: the Agilent family's own Sensor.
            var s = HardwareBL_Settings.CreateDefaultSettings();
            s.Agilent.Sensor = VoltsDc();
            Assert.AreEqual(HardwareBL_Settings.Units_Voltage, s.DefaultUnitsForDeviceSN("34401A"));
        }

        [TestMethod]
        public void ResolveFamilyBySN_34401aSn_IsAgilent()
        {
            var s = HardwareBL_Settings.CreateDefaultSettings();
            Assert.AreSame(s.Agilent, s.ResolveFamilyBySN("34401A"));
        }

        [TestMethod]
        public void DefaultUnits_AgilentWithThermocouple_IsVoltBecauseNothingConvertsIt()
        {
            // PR #169 review: a TCouple on the 34401A is read as DC volts (no FRES/RES command, no conversion),
            // so labelling it Celsius would plot volts as degrees. Until MBA-1123 it is Volt, whatever MeasureType says.
            var s = HardwareBL_Settings.CreateDefaultSettings();
            foreach (var mt in new[] { SensorType.MeasureTypes.VoltageDC, SensorType.MeasureTypes.VDC })
            {
                var tc = new SensorType { MeasureType = mt, SensType = SensorType.SensorTypes.TCouple };
                s.Agilent.Sensor = tc;

                Assert.AreEqual("CONF:VOLT:DC", Maba.VCT.Common.HydraProtocolHelper.Build_Configuration(tc).Command, mt.ToString());
                Assert.IsFalse(Agilent34401aReadings.RequiresTemperatureConversion(tc), mt.ToString());
                Assert.AreEqual(HardwareBL_Settings.Units_Voltage, s.DefaultUnitsForDeviceSN("34401A"), mt.ToString());
            }
        }

        [TestMethod]
        public void DefaultUnits_ThermocoupleOnOtherFamilies_StillCelsius()
        {
            // Only the Agilent family changed: loggers convert thermocouples themselves.
            var s = HardwareBL_Settings.CreateDefaultSettings();
            Assert.AreEqual(HardwareBL_Settings.Units_Temperature, s.DefaultUnitsForDeviceSN("DAQ-9600_GEY150853"));
            Assert.AreEqual(HardwareBL_Settings.Units_Temperature, s.DefaultUnitsForDeviceSN("Instek"));
        }

        [TestMethod]
        public void ShippedPrtSettings_StillConvertedAndCelsius()
        {
            // VDC + FRTD, as installed: converted Ohm -> degC and labelled Celsius, unchanged by MBA-1127.
            var prt = new SensorType { MeasureType = SensorType.MeasureTypes.VDC, SensType = SensorType.SensorTypes.FRTD };
            Assert.IsTrue(Agilent34401aReadings.RequiresTemperatureConversion(prt));
            Assert.AreEqual(HardwareBL_Settings.Units_Temperature, HardwareBL_Settings.UnitsForSensor(prt));
        }

        #endregion
    }
}
