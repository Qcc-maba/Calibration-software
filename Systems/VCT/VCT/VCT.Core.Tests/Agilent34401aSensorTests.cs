using System;
using System.Collections.Generic;
using System.Linq;
using ComServerBL.Hydra2.DAL.Calibration;
using Maba.DAL.BaseDAL.Records;
using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.BL.HydraDevices.Device.Calculations;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1127: in PRT mode the 34401A converts ohms to degC with the ITS-90 coefficients of the sensor the operator
    /// associated in the app, as the Hydra 2625A and the DAQ-9600 do (Nofar, Jira 39477). Before, it always used
    /// Masters[0] from the settings file, shipped as 21-114 - a 34401A meter with no coefficients, so every reading
    /// was dropped (Jira 39421).
    /// </summary>
    [TestClass]
    public class Agilent34401aSensorTests
    {
        private const string Meter = "21-479";
        private const string Prt = "21-214";

        /// <summary>21-214's coefficients, as in Its90PerSensorCoefficientsTests.</summary>
        private static readonly SensorCoefficients Coefficients21_214 =
            new SensorCoefficients(100.0018614, -0.0188349, 0.00064590173677, -0.01943119, -0.00032928408, 0.00022327774);

        [TestInitialize]
        public void Setup()
        {
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            foreach (var family in HardwareBL_Settings.ActiveFamilies())
            {
                HardwareBL_Settings.UnregisterActiveFamily(family);
            }
            HardwareBL_Settings.ClearPendingWebSocketConfig();
        }

        [TestCleanup]
        public void Cleanup()
        {
            foreach (var family in HardwareBL_Settings.ActiveFamilies())
            {
                HardwareBL_Settings.UnregisterActiveFamily(family);
            }
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            HardwareBL_Settings._settings = null;
        }

        #region where the PRT comes from

        [TestMethod]
        public void TheAgilentFamilyTakesTheAppsSensor()
        {
            Assert.IsTrue(HardwareBL_Settings.ChannelMasterFamilies.Contains(Agilent34401aBL.SETTINGS_FAMILY));
        }

        [TestMethod]
        public void TheDefaultSettingsNameNoFixedMaster()
        {
            var agilent = HardwareBL_Settings.Read().Agilent;

            CollectionAssert.DoesNotContain(agilent.Masters, "21-114", "21-114 is a 34401A meter, not a PRT");
            Assert.AreEqual(0, agilent.Masters.Count);
            Assert.IsNull(ChannelCertificates.SensorFor(Agilent34401aBL.Channel, agilent.ChannelMasters, agilent.Masters),
                "no association and no file master: no PRT, so the reading is held back");
        }

        [TestMethod]
        public void AnAssociationWhileTheMeterIsLive_IsThePrt()
        {
            var s = HardwareBL_Settings.Read();
            HardwareBL_Settings.RegisterActiveFamily(Agilent34401aBL.SETTINGS_FAMILY);

            Assert.IsNotNull(s.SetWebSocketChannelMasters(Meter, "1", Prt, replace: true));

            Assert.AreEqual(Prt, ChannelCertificates.SensorFor(Agilent34401aBL.Channel, s.Agilent.ChannelMasters, s.Agilent.Masters));
        }

        [TestMethod]
        public void TheAppsSensorWinsOverAFileMaster()
        {
            var s = HardwareBL_Settings.Read();
            s.Agilent.Masters = new List<string> { "21-290" }; // a station's hand-edited file
            HardwareBL_Settings.RegisterActiveFamily(Agilent34401aBL.SETTINGS_FAMILY);
            Assert.AreEqual("21-290", ChannelCertificates.SensorFor(Agilent34401aBL.Channel, s.Agilent.ChannelMasters, s.Agilent.Masters),
                "an app that never associated a sensor still gets the file's PRT");

            s.SetWebSocketChannelMasters(Meter, "1", Prt, replace: true);

            Assert.AreEqual(Prt, ChannelCertificates.SensorFor(Agilent34401aBL.Channel, s.Agilent.ChannelMasters, s.Agilent.Masters));
        }

        [TestMethod]
        public void AnAssociationBeforeTheMeterIsIdentified_IsHeldAndAppliedAtInit()
        {
            var s = HardwareBL_Settings.Read();

            Assert.IsNull(s.SetWebSocketChannelMasters(Meter, "1", Prt, replace: true), "no live family yet");
            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld(Meter));

            // what Agilent34401aBL.OnCreateStates does before it loads the coefficients
            HardwareBL_Settings.RegisterActiveFamily(Agilent34401aBL.SETTINGS_FAMILY);
            StringAssert.Contains(s.ApplyPendingWebSocketConfig(Agilent34401aBL.SETTINGS_FAMILY, DateTime.UtcNow), Prt);

            Assert.AreEqual(Prt, ChannelCertificates.SensorFor(Agilent34401aBL.Channel, s.Agilent.ChannelMasters, s.Agilent.Masters));
        }

        #endregion

        #region the conversion

        private static HydraCalculations WithCoefficients(string mabaID, SensorCoefficients coefficients)
        {
            var repository = new CalibrationRepository();
            if (coefficients != null)
                repository.SetSensorCoefficients(mabaID, coefficients);
            return new HydraCalculations(repository);
        }

        [TestMethod]
        public void ThePrtsOwnCoefficientsConvertTheReading()
        {
            var hc = WithCoefficients(Prt, Coefficients21_214);

            Assert.IsNull(Agilent34401aBL.ConvertPrt(hc, 119.3, Prt, out var celsius));
            Assert.AreEqual(49.71180283965036, celsius, 1e-9); // Its90PerSensorCoefficientsTests
        }

        [TestMethod]
        public void NoPrt_IsHeldBackAsNoSensor()
        {
            var hc = WithCoefficients(Prt, Coefficients21_214);

            Assert.AreEqual(ChannelCertificates.HoldReason.NoSensor, Agilent34401aBL.ConvertPrt(hc, 119.3, null, out var celsius));
            Assert.IsTrue(double.IsNaN(celsius));
            Assert.AreEqual(ChannelCertificates.HoldReason.NoSensor, Agilent34401aBL.ConvertPrt(hc, 119.3, " ", out _));
        }

        [TestMethod]
        public void APrtWithoutCoefficients_IsHeldBackAsNoCoefficients()
        {
            // 21-114, the old default: a meter, nothing on file
            var hc = WithCoefficients(Prt, Coefficients21_214);

            Assert.AreEqual(ChannelCertificates.HoldReason.NoCoefficients, Agilent34401aBL.ConvertPrt(hc, 119.3, "21-114", out _));
        }

        [TestMethod]
        public void CoefficientsThatCannotConvert_AreHeldBackAsConversionFailed()
        {
            var hc = WithCoefficients(Prt, new SensorCoefficients(0, 0, 0, 0, 0, 0)); // RTP 0: every value is WrongValue

            Assert.AreEqual(ChannelCertificates.HoldReason.ConversionFailed, Agilent34401aBL.ConvertPrt(hc, 119.3, Prt, out _));
        }

        #endregion
    }
}
