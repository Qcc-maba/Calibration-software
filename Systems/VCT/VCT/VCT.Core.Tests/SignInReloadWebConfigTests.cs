using System.Collections.Generic;
using System.Linq;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.CommServer.Core;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1113 (review of app #314): the sign-in reload runs in the background, so the web app's
    /// LoggerConfiguration can be applied while its SQL queries run. The page does not send it again, so a
    /// reload that then wrote the database's rate, interval and channels would leave the logger on a setup the
    /// operator did not choose, with nothing to show for it. A family the page configured after the sign-in
    /// keeps the page's setup; one it did not configure still takes the database's.
    /// </summary>
    [TestClass]
    public class SignInReloadWebConfigTests
    {
        private const string Master = "21-337";

        private static HardwareBL_Settings SettingsWithMaster()
        {
            var s = new HardwareBL_Settings();
            s.Hydra2type.Masters = new List<string> { Master };
            return s;
        }

        [TestMethod]
        public void AWebConfiguration_StampsItsFamily_AboveEveryEarlierStamp()
        {
            var s = SettingsWithMaster();
            var before = HardwareBL_Settings.CurrentWebConfigStamp;

            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");

            Assert.IsTrue(s.Hydra2type.WebConfigStamp > before);
            Assert.AreEqual(HardwareBL_Settings.CurrentWebConfigStamp, s.Hydra2type.WebConfigStamp);
        }

        [TestMethod]
        public void ASensorAssociation_StampsItsFamily_EvenWhenItsChannelsAreThereAlready()
        {
            var s = SettingsWithMaster();
            s.ApplyWebSocketConfig(Master, null, null, "1,2");
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;

            // nothing changes, but the page has said what it wants: the database must not undo it
            Assert.IsNull(s.AddWebSocketSensorChannels(Master, "1"));

            Assert.IsTrue(s.Hydra2type.WebConfigStamp > signedInAt);
        }

        [TestMethod]
        public void TheReload_KeepsTheSetupThePageSentAfterTheSignIn()
        {
            var s = SettingsWithMaster();
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;
            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");

            var applied = CalibratorDeviceConfigFromDb.ApplyMeasurementConfig(
                "Hydra2", s.Hydra2type, HardwareBL_DeviceType.MeasurementRates.SLOW, 60, new List<int> { 5, 6, 7 },
                signedInAt);

            Assert.IsFalse(applied);
            Assert.AreEqual(HardwareBL_DeviceType.MeasurementRates.FAST, s.Hydra2type.MeasurementRate);
            Assert.AreEqual(10, s.Hydra2type.Interval);
            CollectionAssert.AreEqual(new[] { 1, 2 }, s.Hydra2type.Channels.ToArray());
        }

        [TestMethod]
        public void TheReload_AppliesTheDatabase_OverASetupSentBeforeTheSignIn()
        {
            var s = SettingsWithMaster();
            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;

            var applied = CalibratorDeviceConfigFromDb.ApplyMeasurementConfig(
                "Hydra2", s.Hydra2type, HardwareBL_DeviceType.MeasurementRates.SLOW, 60, new List<int> { 5, 6, 7 },
                signedInAt);

            Assert.IsTrue(applied);
            Assert.AreEqual(HardwareBL_DeviceType.MeasurementRates.SLOW, s.Hydra2type.MeasurementRate);
            Assert.AreEqual(60, s.Hydra2type.Interval);
            CollectionAssert.AreEqual(new[] { 5, 6, 7 }, s.Hydra2type.Channels.ToArray());
        }

        [TestMethod]
        public void AtStartup_TheDatabaseIsAppliedWhateverTheStamp()
        {
            var s = SettingsWithMaster();
            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");

            var applied = CalibratorDeviceConfigFromDb.ApplyMeasurementConfig(
                "Hydra2", s.Hydra2type, HardwareBL_DeviceType.MeasurementRates.SLOW, 60, new List<int> { 5, 6, 7 },
                null);

            Assert.IsTrue(applied);
            CollectionAssert.AreEqual(new[] { 5, 6, 7 }, s.Hydra2type.Channels.ToArray());
        }
    }
}
