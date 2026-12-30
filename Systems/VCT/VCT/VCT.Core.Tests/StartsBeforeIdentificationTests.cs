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

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"));
            Assert.AreEqual("21-297", StartsBeforeIdentification.Take("FLUKE,2625A", "21-297"));
        }

        [TestMethod]
        public void NotTakenByMabaId_WhenTheStartNamedAnotherUnitsSerial()
        {
            StartsBeforeIdentification.Add("21-337", "0021337");

            Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A_0021357", "21-337"));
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
