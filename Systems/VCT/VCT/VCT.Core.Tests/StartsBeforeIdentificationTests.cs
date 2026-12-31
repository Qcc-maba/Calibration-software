using Maba.VCT.Core.Device;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>MBA-1129 (bench, 2026-12-30): the Start noted for a logger the station had not identified yet.</summary>
    [TestClass]
    public class StartsBeforeIdentificationTests
    {
        [TestCleanup]
        public void Cleanup()
        {
            StartsBeforeIdentification.Clear();
        }

        [TestMethod]
        public void TakenByTheUnitWithItsSerial_InAnySpelling()
        {
            StartsBeforeIdentification.Add("21-337", "0021337");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A_0021357", null), "another unit");
            Assert.AreEqual("21-337", StartsBeforeIdentification.Take("FLUKE,2625A_21337", null));
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A_0021337", null), "taken once");
        }

        [TestMethod]
        public void TakenByTheMabaIdTheSessionHas_ForAUnitWithoutSerial()
        {
            StartsBeforeIdentification.Add("21-297", null);

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"), "no family known: by MABA id only");
            Assert.AreEqual("21-297", StartsBeforeIdentification.Take("FLUKE,2625A", "21-297"));
        }

        [TestMethod]
        public void NotTakenByMabaId_WhenTheStartNamedAnotherUnitsSerial()
        {
            StartsBeforeIdentification.Add("21-337", "0021337");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A_0021357", "21-337"));
        }

        // review of #184: a unit that reports no serial, which the session bound to another logger or to none
        [TestMethod]
        public void AUnitWithoutSerial_TakesTheOnlyNoteOfItsFamilyThatCouldBeItsLogger()
        {
            StartsBeforeIdentification.Add("21-337", null, "Hydra2");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-297", "Daq9600", id => true), "another family");
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-297", "Hydra2", id => false), "bound to another unit");
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A_0021357", null, "Hydra2", id => true), "a unit with a serial");
            Assert.AreEqual("21-337", StartsBeforeIdentification.Take("FLUKE,2625A", "21-297", "Hydra2", id => true));
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", null, "Hydra2", id => true), "taken once");
        }

        [TestMethod]
        public void AUnitWithoutSerial_TakesTheOnlyNoteWithNoKnownFamily()
        {
            StartsBeforeIdentification.Add("21-337", null);

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-297", "Hydra2", id => false), "bound to another unit");
            Assert.AreEqual("21-337", StartsBeforeIdentification.Take("FLUKE,2625A", "21-297", "Hydra2", id => true));
        }

        [TestMethod]
        public void AUnitWithoutSerial_NeverTakesANetworkLoggersStart()
        {
            // round 3: after a restart only the DAQ-9600 31-83 is confirmed; a stopped Hydra with no serial stays stopped
            StartsBeforeIdentification.Add("31-83", null, null, isNetworkLogger: true);

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-297", "Hydra2", id => true));
            Assert.AreEqual("31-83", StartsBeforeIdentification.Take("DAQ-9600_GEY150853", "31-83"), "its own unit still takes it");
        }

        [TestMethod]
        public void AUnitWithoutSerial_NeverTakesAStartThatCarriesASerial()
        {
            // decision 2026-12-31: 21-357's unit reports 0021357, so a unit that reports no serial is not it
            StartsBeforeIdentification.Add("21-357", "0021357");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337", "Hydra2", id => true));
            Assert.AreEqual("21-357", StartsBeforeIdentification.Take("FLUKE,2625A_0021357", null), "its own unit still takes it");
        }

        [TestMethod]
        public void AUnitWithoutSerial_TakesNoneWhenTwoCouldBeItsLogger()
        {
            StartsBeforeIdentification.Add("21-337", null, "Hydra2");
            StartsBeforeIdentification.Add("21-297", null, "Hydra2");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", null, "Hydra2", id => true));
        }

        [TestMethod]
        public void AStopThatNamesNoLogger_ForgetsThemAll()
        {
            StartsBeforeIdentification.Add("21-337", "0021337");
            StartsBeforeIdentification.Add("21-297", null);
            StartsBeforeIdentification.Forget(null, " ");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A_0021337", "21-337"));
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-297"));
        }

        [TestMethod]
        public void AStopForgetsIt_AndASecondStartReplacesTheFirst()
        {
            StartsBeforeIdentification.Add("21-337", null);
            StartsBeforeIdentification.Forget("21-337", null);
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"));

            StartsBeforeIdentification.Add("21-337", null);
            StartsBeforeIdentification.Add("21-337", null);
            Assert.AreEqual("21-337", StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"));
            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"));
        }
    }
}
