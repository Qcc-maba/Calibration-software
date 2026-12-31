using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Maba.VCT.CommServer.BL.HydraDevices.BLCore;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1129: a unit serial in the device SN, so two units of one model are two devices. Replies are the ones read
    /// on the bench on 2026-12-29 (21-337 and 21-357 before and after SERIAL was written) and on NOFAR (21-297).
    /// </summary>
    [TestClass]
    public class DeviceUnitSnTests
    {
        [TestInitialize]
        public void Setup()
        {
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
        }

        [TestCleanup]
        public void Cleanup()
        {
            HardwareBL_Settings._settings = null;
        }

        [TestMethod]
        public void FlukeSn_ASerialIsPartOfTheSn()
        {
            Assert.AreEqual("FLUKE,2625A_0021337", DeviceUnitSn.FlukeSn("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0\r\n"));
            Assert.AreEqual("FLUKE,2625A_5145612", DeviceUnitSn.FlukeSn("FLUKE,2625A,5145612,M5.5 A4.7 D3.0"));
            Assert.AreEqual("FLUKE,2638A_29730014", DeviceUnitSn.FlukeSn("FLUKE,2638A,29730014,1.2"));
        }

        [TestMethod]
        public void FlukeSn_NoSerialKeepsTheModelOnlySn()
        {
            Assert.AreEqual("FLUKE,2625A", DeviceUnitSn.FlukeSn("FLUKE,2625A,0,M5.5.1 A6.00 D1.0"), "serial never written");
            Assert.AreEqual("FLUKE,2625A", DeviceUnitSn.FlukeSn("FLUKE,2625A,0000000,M5.5"), "zeros only");
            Assert.AreEqual("FLUKE,2625A", DeviceUnitSn.FlukeSn("FLUKE,2625A\r\n"), "no serial field");
            Assert.IsNull(DeviceUnitSn.FlukeSn("FLUKE"), "no model field");
        }

        [TestMethod]
        public void FlukeSn_KeepsOnlyLettersAndDigitsOfTheSerial()
        {
            Assert.AreEqual("FLUKE,2625A_AB12", DeviceUnitSn.FlukeSn("FLUKE,2625A,A-B 1_2,M5"));
        }

        [TestMethod]
        public void ModelAndSerialOf()
        {
            Assert.AreEqual("FLUKE,2625A", DeviceUnitSn.ModelOf("FLUKE,2625A_0021337"));
            Assert.AreEqual("0021337", DeviceUnitSn.SerialOf("FLUKE,2625A_0021337"));
            Assert.AreEqual("DAQ-9600", DeviceUnitSn.ModelOf("DAQ-9600_GEY150853"));
            Assert.AreEqual("GEY150853", DeviceUnitSn.SerialOf("DAQ-9600_GEY150853"));

            Assert.AreEqual("FLUKE,2625A", DeviceUnitSn.ModelOf("FLUKE,2625A"));
            Assert.IsNull(DeviceUnitSn.SerialOf("FLUKE,2625A"));
            Assert.AreEqual("PRODIGIT_3111", DeviceUnitSn.ModelOf("PRODIGIT_3111"), "its underscore is part of the name");
            Assert.IsNull(DeviceUnitSn.SerialOf("PRODIGIT_3111"));
            Assert.AreEqual("34401A", DeviceUnitSn.ModelOf("34401A"));
            Assert.IsNull(DeviceUnitSn.SerialOf("34401A"));
            Assert.AreEqual("34401A", DeviceUnitSn.ModelOf("34401A_MY41052233"), "MBA-1149");
            Assert.AreEqual("MY41052233", DeviceUnitSn.SerialOf("34401A_MY41052233"));
            Assert.IsNull(DeviceUnitSn.ModelOf(null));
        }

        [TestMethod]
        public void SerialFromCalibrationMessage_OnlyASingleSerialLikeToken()
        {
            // MBA-1149: the reply to CAL:STR? is a quoted string; MABA writes the manufacturer serial there
            Assert.AreEqual("MY41052233", DeviceUnitSn.SerialFromCalibrationMessage("\"MY41052233\"\r\n"));
            Assert.AreEqual("36140200", DeviceUnitSn.SerialFromCalibrationMessage("\"36140200\""));
            Assert.AreEqual("US36115638", DeviceUnitSn.SerialFromCalibrationMessage("\" US36115638 \""), "padding is trimmed");

            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage("\" 9 JUN 2004 23.9C\""), "21-479's old lab note");
            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage("\"\""), "empty message");
            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage("\"CALIBRATED\""), "no digit");
            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage("\"1234\""), "too short");
            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage("\"MY-41052233\""), "not letters and digits only");
            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage("MY41052233"), "not a quoted string");
            Assert.IsNull(DeviceUnitSn.SerialFromCalibrationMessage(null));
        }

        [TestMethod]
        public void Hp34401aSn_SerialOrModelOnly()
        {
            Assert.AreEqual("34401A_MY41052233", DeviceUnitSn.Hp34401aSn("\"MY41052233\""));
            Assert.AreEqual("34401A", DeviceUnitSn.Hp34401aSn("\" 9 JUN 2004 23.9C\""));
            Assert.AreEqual("34401A", DeviceUnitSn.Hp34401aSn(null));
        }

        [TestMethod]
        public void Hp34401aUnitSn_IsStillTheAgilentFamilyAndCore()
        {
            // MBA-1149: the unit SN keeps the 34401A's family block (no per-unit settings, MBA-1152)
            var s = HardwareBL_Settings.Read();
            Assert.AreSame(s.Agilent, s.ResolveFamilyBySN("34401A_MY41052233"));
            Assert.AreEqual("Agilent", s.FamilyKeyBySN("34401A_MY41052233"));
            Assert.IsFalse(System.Linq.Enumerable.Contains(HardwareBL_Settings.UnitFamilies, "Agilent"));
        }

        [TestMethod]
        public void SameSerial_IgnoresSpacesCaseAndLeadingZeros()
        {
            Assert.IsTrue(DeviceUnitSn.SameSerial("GEY 150853", "GEY150853"), "the DB stores some with a space");
            Assert.IsTrue(DeviceUnitSn.SameSerial("0021337", "21337"));
            Assert.IsTrue(DeviceUnitSn.SameSerial("gey150853", "GEY150853"));
            Assert.IsFalse(DeviceUnitSn.SameSerial("0021337", "0021357"));
            Assert.IsFalse(DeviceUnitSn.SameSerial("0", "0"), "no serial never matches");
            Assert.IsFalse(DeviceUnitSn.SameSerial(null, null));
        }

        [TestMethod]
        public void ResolveFamilyBySN_LooksAtTheModelOnly()
        {
            var s = HardwareBL_Settings.Read();
            Assert.AreSame(s.Hydra2type, s.ResolveFamilyBySN("FLUKE,2625A_0021337"));
            Assert.AreSame(s.Hydra3type, s.ResolveFamilyBySN("FLUKE,2638A_29730014"));
            // a serial that happens to hold another family's token
            Assert.AreSame(s.Daq9600, s.ResolveFamilyBySN("DAQ-9600_GEY126250"), "'2625' inside the serial");
            Assert.AreSame(s.Hydra3type, s.ResolveFamilyBySN("FLUKE,2638A_26250001"));
        }

        [TestMethod]
        public void TwoUnitsOfOneModelGetTwoSns()
        {
            Assert.AreEqual("FLUKE,2625A_0021337", Identify("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0\r\n").SN);
            Assert.AreEqual("FLUKE,2625A_0021357", Identify("FLUKE,2625A,0021357,M5.5 A4.7 D1.0\r\n").SN);
            Assert.AreEqual("FLUKE,2625A", Identify("FLUKE,2625A,0,M5.5.1 A6.00 D1.0\r\n").SN, "no serial: as before");
        }

        [TestMethod]
        public void Hydra2ClaimsAUnitWithASerial()
        {
            var core = new Hydra2BLCore();
            core.Start(new ServerCore());
            Assert.IsTrue(core.OnDeviceConnetion(Identify("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0\r\n")));
        }

        [TestMethod]
        public void Hydra2DoesNotClaimA2638AWhoseSerialHolds2625()
        {
            var core = new Hydra2BLCore();
            core.Start(new ServerCore());
            Assert.IsFalse(core.OnDeviceConnetion(Identify("FLUKE,2638A,26250001,1.2\r\n")));
        }

        [TestMethod]
        public void Hydra2_EachUnitGetsItsOwnBlThatKnowsItsSn()
        {
            HardwareBL_Settings.UnregisterActiveFamily("Hydra2");
            try
            {
                var core = new Hydra2BLCore();
                core.Start(new ServerCore());
                var unit1 = Identify("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0\r\n");
                var unit2 = Identify("FLUKE,2625A,0021357,M5.5 A4.7 D1.0\r\n");

                Assert.IsTrue(core.OnDeviceConnetion(unit1));
                Assert.IsTrue(core.OnDeviceConnetion(unit2));

                Assert.AreNotSame(unit1.BL, unit2.BL);
                Assert.AreEqual("FLUKE,2625A_0021337", ((Maba.VCT.CommServer.CommonBL.BaseBLDevice)unit1.BL).UnitSn);
                Assert.AreEqual("FLUKE,2625A_0021357", ((Maba.VCT.CommServer.CommonBL.BaseBLDevice)unit2.BL).UnitSn);
                CollectionAssert.AreEqual(new[] { "FLUKE,2625A_0021337", "FLUKE,2625A_0021357" },
                                          HardwareBL_Settings.UnitsOf("Hydra2"), "each unit registers as it starts");
            }
            finally
            {
                HardwareBL_Settings.UnregisterActiveFamily("Hydra2");
            }
        }

        private static HardwareDeviceHost Identify(string idnReply)
        {
            var comLayer = new MockComLayer();
            var host = new HardwareDeviceHost(new EventsBus(), comLayer, new DeviceSettings());
            var bytes = Encoding.ASCII.GetBytes(idnReply);
            comLayer.SimulateDataReceived(bytes, 0, bytes.Length);
            return host;
        }
    }
}
