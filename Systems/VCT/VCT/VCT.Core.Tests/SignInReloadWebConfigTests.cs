using System;
using System.Collections.Generic;
using System.Linq;
using Maba.VCT.Common;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.CommServer.Core;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1113 (reviews of app #314 and CS #150): the sign-in reload runs in the background, so the web app's
    /// LoggerConfiguration can be applied while its SQL queries run. The page does not send it again, so a
    /// reload that then wrote the database's rate, interval and channels would leave the logger on a setup the
    /// operator did not choose, with nothing to show for it. Each field the page set after the sign-in keeps the
    /// page's value; a field it did not set still takes the database's.
    /// </summary>
    [TestClass]
    public class SignInReloadWebConfigTests
    {
        private const string Master = "21-337";

        private static readonly List<int> DbChannels = new List<int> { 5, 6, 7 };

        private static HardwareBL_Settings SettingsWithMaster()
        {
            var s = new HardwareBL_Settings();
            s.Hydra2type.Masters = new List<string> { Master };
            return s;
        }

        private static string ApplyDb(HardwareBL_Settings s, long? signedInAt, Func<bool> isCancelled = null)
        {
            return CalibratorDeviceConfigFromDb.ApplyMeasurementConfig(
                "Hydra2", s.Hydra2type, HardwareBL_DeviceType.MeasurementRates.SLOW, 60, new List<int>(DbChannels), signedInAt, isCancelled);
        }

        [TestMethod]
        public void ALoggerConfiguration_StampsEachFieldItCarries_AboveEveryEarlierStamp()
        {
            var s = SettingsWithMaster();
            var before = HardwareBL_Settings.CurrentWebConfigStamp;

            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");

            Assert.IsTrue(s.Hydra2type.RateStamp > before);
            Assert.IsTrue(s.Hydra2type.IntervalStamp > before);
            Assert.IsTrue(s.Hydra2type.ChannelsStamp > before);
            Assert.AreEqual(HardwareBL_Settings.CurrentWebConfigStamp, s.Hydra2type.ChannelsStamp);
        }

        [TestMethod]
        public void ASensorAssociation_StampsOnlyTheChannels_EvenWhenTheyAreThereAlready()
        {
            var s = SettingsWithMaster();
            s.ApplyWebSocketConfig(Master, null, null, "1,2");
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;

            // nothing changes, but the page has said which channels it wants: the database must not undo it
            Assert.IsNull(s.AddWebSocketSensorChannels(Master, "1"));

            Assert.IsTrue(s.Hydra2type.ChannelsStamp > signedInAt);
            Assert.AreEqual(0, s.Hydra2type.RateStamp, "an association carries no rate");
            Assert.AreEqual(0, s.Hydra2type.IntervalStamp, "an association carries no interval");
        }

        [TestMethod]
        public void TheReload_KeepsEveryFieldThePageSetAfterTheSignIn()
        {
            var s = SettingsWithMaster();
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;
            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");

            Assert.IsNull(ApplyDb(s, signedInAt));

            Assert.AreEqual(HardwareBL_DeviceType.MeasurementRates.FAST, s.Hydra2type.MeasurementRate);
            Assert.AreEqual(10, s.Hydra2type.Interval);
            CollectionAssert.AreEqual(new[] { 1, 2 }, s.Hydra2type.Channels.ToArray());
        }

        [TestMethod]
        public void AnAssociationAfterTheSignIn_KeepsItsChannels_ButTheDatabaseSetsRateAndInterval()
        {
            var s = SettingsWithMaster();
            s.Hydra2type.MeasurementRate = HardwareBL_DeviceType.MeasurementRates.FAST;
            s.Hydra2type.Interval = 10;
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;
            s.ApplyWebSocketConfig(Master, null, null, "1,2");

            var fromDb = ApplyDb(s, signedInAt);

            Assert.AreEqual("rate=SLOW, interval=60", fromDb);
            Assert.AreEqual(HardwareBL_DeviceType.MeasurementRates.SLOW, s.Hydra2type.MeasurementRate);
            Assert.AreEqual(60, s.Hydra2type.Interval);
            CollectionAssert.AreEqual(new[] { 1, 2 }, s.Hydra2type.Channels.ToArray());
        }

        [TestMethod]
        public void TheReload_AppliesTheDatabase_OverASetupSentBeforeTheSignIn()
        {
            var s = SettingsWithMaster();
            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");
            var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;

            Assert.AreEqual("rate=SLOW, interval=60, channels=[5,6,7]", ApplyDb(s, signedInAt));

            CollectionAssert.AreEqual(DbChannels, s.Hydra2type.Channels);
        }

        [TestMethod]
        public void TheReload_ReportsNothingChanged_WhenTheDatabaseMatchesWhatIsInEffect()
        {
            var s = SettingsWithMaster();
            s.Hydra2type.MeasurementRate = HardwareBL_DeviceType.MeasurementRates.SLOW;
            s.Hydra2type.Interval = 60;
            s.Hydra2type.Channels = new List<int> { 5, 6, 7 };

            // nothing to re-initialise a live logger for
            Assert.IsNull(ApplyDb(s, HardwareBL_Settings.CurrentWebConfigStamp));
        }

        [TestMethod]
        public void AReloadForAStoppedServer_WritesNothing()
        {
            var s = SettingsWithMaster();
            s.Hydra2type.Channels = new List<int> { 1, 2 };

            Assert.IsNull(ApplyDb(s, HardwareBL_Settings.CurrentWebConfigStamp, () => true));

            CollectionAssert.AreEqual(new[] { 1, 2 }, s.Hydra2type.Channels.ToArray());
        }

        [TestMethod]
        public void AChangedFamily_IsReportedToTheCaller_WhoseFailureIsSwallowed()
        {
            string reported = null;
            CalibratorDeviceConfigFromDb.NotifyFamilyChanged(family => reported = family, "Hydra2");
            Assert.AreEqual("Hydra2", reported);

            // a failing re-init request must not stop the other families from loading
            CalibratorDeviceConfigFromDb.NotifyFamilyChanged(family => throw new InvalidOperationException("bus gone"), "Hydra3");
            CalibratorDeviceConfigFromDb.NotifyFamilyChanged(null, "Agilent");
        }

        [TestMethod]
        public void AtStartup_TheDatabaseIsAppliedWhateverTheStamps()
        {
            var s = SettingsWithMaster();
            s.ApplyWebSocketConfig(Master, "fast", "10", "1,2");

            Assert.IsNotNull(ApplyDb(s, null));

            CollectionAssert.AreEqual(DbChannels, s.Hydra2type.Channels);
        }
    }

    /// <summary>
    /// MBA-1113 (review of CS #150): when a configuration message itself carries a new calibrator's address, the
    /// address is recorded before the configuration is applied, so the sign-in reload's stamp comes first and the
    /// message's own setup is kept.
    /// </summary>
    [TestClass]
    public class AddressBeforeConfigurationTests
    {
        private MockComLayer _comLayer;
        private long? _stampAtSignIn;
        private EventHandler<string> _onSignIn;

        [TestInitialize]
        public void Setup()
        {
            HardwareBL_Settings._settings = null;
            CalibratorSession.Clear();
            _comLayer = new MockComLayer();
            new WebSocketDeviceHost(new EventsBus(), _comLayer, "TestSN");
            _stampAtSignIn = null;
            _onSignIn = (sender, email) => _stampAtSignIn = HardwareBL_Settings.CurrentWebConfigStamp;
            CalibratorSession.EmailChanged += _onSignIn;
        }

        [TestCleanup]
        public void Cleanup()
        {
            CalibratorSession.EmailChanged -= _onSignIn;
            CalibratorSession.Clear();
            HardwareBL_Settings._settings = null;
        }

        [TestMethod]
        public void ALoggerConfigurationCarryingANewAddress_IsStampedAfterItsSignIn()
        {
            var settings = HardwareBL_Settings.Read();
            settings.Hydra2type.Masters = new List<string> { "L1" };

            _comLayer.SimulateStringDataReceived(
                "CMD:LoggerConfiguration,LoggerID:L1,IP:1.2.3.4,Rate:fast,Interval:10,BatchID:B1,BatchChannels:1 3 5,Email:tech@mba.co.il");

            Assert.AreEqual("tech@mba.co.il", CalibratorSession.Email);
            Assert.IsTrue(_stampAtSignIn.HasValue, "the address changed, so the reload was started");
            Assert.IsTrue(settings.Hydra2type.ChannelsStamp > _stampAtSignIn.Value,
                "the message's channels are stamped after the sign-in, so the reload keeps them");
        }
    }
}
