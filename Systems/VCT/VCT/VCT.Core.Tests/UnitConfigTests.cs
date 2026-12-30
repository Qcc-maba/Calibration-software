using System;
using System.Collections.Generic;
using System.Linq;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1129: two units of one model on one station keep their own setup once one of them is configured by
    /// serial; a lone unit keeps using its family block, exactly as before.
    /// </summary>
    [TestClass]
    public class UnitConfigTests
    {
        private const string Family = "Hydra2";
        private const string Unit1 = "FLUKE,2625A_0021337";
        private const string Unit2 = "FLUKE,2625A_0021357";

        private HardwareBL_Settings _s;

        [TestInitialize]
        public void Setup()
        {
            Reset();
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            _s = HardwareBL_Settings.Read();
            _s.Hydra2type.Channels = new List<int> { 1, 2, 3 };
            _s.Hydra2type.Interval = 10;
            _s.Hydra2type.MeasurementRate = HardwareBL_DeviceType.MeasurementRates.SLOW;
        }

        [TestCleanup]
        public void Cleanup()
        {
            Reset();
            HardwareBL_Settings._settings = null;
        }

        private static void Reset()
        {
            HardwareBL_Settings.UnregisterActiveFamily(Family);
            HardwareBL_Settings.UnregisterActiveFamily("Daq9600");
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            LoggerUnitBindings.Clear();
        }

        #region the unit layer

        [TestMethod]
        public void ConfigFor_WithoutACopyIsTheFamilyBlock()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);

            Assert.AreSame(_s.Hydra2type, _s.ConfigFor(Family, Unit1));
            Assert.AreSame(_s.Hydra2type, _s.ConfigFor(Family, null));
            Assert.IsFalse(_s.HasUnitConfig(Family, Unit1));
        }

        [TestMethod]
        public void EnsureUnitConfig_CopiesTheFamilyBlockOnce()
        {
            _s.Hydra2type.RateStamp = 7;
            var created = new List<string>();
            _s.UnitConfigCreated += (f, sn, cfg) => created.Add(f + "|" + sn);

            var copy = _s.EnsureUnitConfig(Family, Unit1);
            var again = _s.EnsureUnitConfig(Family, Unit1);

            Assert.AreSame(copy, again);
            Assert.AreNotSame(_s.Hydra2type, copy);
            Assert.AreSame(copy, _s.ConfigFor(Family, Unit1));
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, copy.Channels);
            Assert.AreNotSame(_s.Hydra2type.Channels, copy.Channels, "its own list");
            Assert.AreEqual(10, copy.Interval);
            Assert.AreEqual(7, copy.RateStamp, "stamps are copied");
            CollectionAssert.AreEqual(new[] { Family + "|" + Unit1 }, created, "raised once");
        }

        [TestMethod]
        public void EnsureUnitConfig_CopyHasNoChannelMastersListeners()
        {
            var familyCalls = 0;
            _s.Hydra2type.ChannelMastersChanged += m => familyCalls++;
            var copy = _s.EnsureUnitConfig(Family, Unit1);

            copy.ChannelMasters = ChannelMasterMap.Empty.With(new[] { 1 }, "31-98", replace: false);

            Assert.AreEqual(0, familyCalls);
            Assert.IsTrue(_s.Hydra2type.ChannelMasters.IsEmpty, "the family block keeps its own map");
        }

        [TestMethod]
        public void EnsureUnitConfig_UnknownFamilyOrBlankSn()
        {
            Assert.IsNull(_s.EnsureUnitConfig("NoSuchFamily", Unit1));
            Assert.IsNull(_s.EnsureUnitConfig(Family, " "));
        }

        [TestMethod]
        public void RegisterActiveUnit_RegistersTheFamilyAndListsItsUnits()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);

            CollectionAssert.Contains(HardwareBL_Settings.ActiveFamilies(), Family);
            CollectionAssert.AreEqual(new[] { Unit1, Unit2 }, HardwareBL_Settings.UnitsOf(Family));

            HardwareBL_Settings.UnregisterActiveFamily(Family);
            Assert.AreEqual(0, HardwareBL_Settings.UnitsOf(Family).Count, "unregistering the family drops its units");
        }

        [TestMethod]
        public void TryFindUnitBySerial_AnySpelling()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");

            Assert.IsTrue(HardwareBL_Settings.TryFindUnitBySerial("21337", out var family, out var sn));
            Assert.AreEqual(Family, family);
            Assert.AreEqual(Unit1, sn);
            Assert.IsFalse(HardwareBL_Settings.TryFindUnitBySerial("0021357", out _, out _));
            Assert.IsFalse(HardwareBL_Settings.TryFindUnitBySerial("0", out _, out _), "no serial finds nothing");
        }

        #endregion

        #region routing by serial

        [TestMethod]
        public void OneUnit_ASerialMessageWritesTheFamilyBlockAsBefore()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);

            var summary = _s.ApplyWebSocketConfig("21-337", "0021337", "fast", "20", "4 5", out var routed);

            Assert.IsNotNull(summary);
            Assert.AreEqual(Family, routed.Family);
            Assert.IsNull(routed.UnitSn, "the family block");
            Assert.IsFalse(_s.HasUnitConfig(Family, Unit1));
            CollectionAssert.AreEqual(new[] { 4, 5 }, _s.Hydra2type.Channels);
            Assert.AreEqual("21337", LoggerUnitBindings.SerialOf("21-337"), "the message binds the logger");
        }

        [TestMethod]
        public void TwoUnits_AMessageForOneSplitsTheFamilyAndChangesOnlyIt()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);

            _s.ApplyWebSocketConfig("21-357", "0021357", "fast", "20", "7 8", out var routed);

            Assert.AreEqual(Unit2, routed.UnitSn);
            CollectionAssert.AreEqual(new[] { 7, 8 }, _s.ConfigFor(Family, Unit2).Channels);
            Assert.AreEqual(20, _s.ConfigFor(Family, Unit2).Interval);
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.ConfigFor(Family, Unit1).Channels, "unit 1 frozen at what it ran");
            Assert.AreEqual(10, _s.ConfigFor(Family, Unit1).Interval);
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.Hydra2type.Channels, "the family block is unchanged");
        }

        [TestMethod]
        public void TwoUnits_TheBindingRoutesALaterMessageWithoutSerial()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            _s.ApplyWebSocketConfig("21-357", "0021357", "fast", "20", "7 8", out _);

            _s.AddWebSocketSensorChannels("21-357", "9");

            CollectionAssert.AreEqual(new[] { 7, 8, 9 }, _s.ConfigFor(Family, Unit2).Channels);
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void TwoUnits_ChannelMastersPerUnit()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            _s.ApplyWebSocketConfig("21-337", "0021337", "slow", "10", "1 2", out _);
            _s.ApplyWebSocketConfig("21-357", "0021357", "slow", "10", "1 2", out _);

            _s.SetWebSocketChannelMasters("21-337", "0021337", "1", "31-98", replace: false);
            _s.SetWebSocketChannelMasters("21-357", "0021357", "1", "21-675", replace: false);

            Assert.AreEqual("31-98", _s.ConfigFor(Family, Unit1).ChannelMasters.MasterFor(1));
            Assert.AreEqual("21-675", _s.ConfigFor(Family, Unit2).ChannelMasters.MasterFor(1));

            _s.ClearWebSocketChannelMasters("21-357", "0021357");
            Assert.AreEqual(0, _s.ConfigFor(Family, Unit2).ChannelMasters.ByChannel.Count);
            Assert.AreEqual("31-98", _s.ConfigFor(Family, Unit1).ChannelMasters.MasterFor(1), "the other unit keeps its sensors");
        }

        [TestMethod]
        public void TwoUnits_ASerialNoLiveUnitReportsIsHeld()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);

            var summary = _s.ApplyWebSocketConfig("21-999", "0021999", "fast", "20", "7", out var routed);

            Assert.IsNull(summary);
            Assert.IsNull(routed);
            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-999"));
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.Hydra2type.Channels);
        }

        [TestMethod]
        public void TwoUnits_OneWithoutSerialTakesTheSetupOfALoggerNoUnitMatches()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");

            _s.ApplyWebSocketConfig("21-297", "5145612", "fast", "20", "6", out var routed);

            Assert.AreEqual("FLUKE,2625A", routed.UnitSn);
            CollectionAssert.AreEqual(new[] { 6 }, _s.ConfigFor(Family, "FLUKE,2625A").Channels);
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void OneUnit_ADifferentSerialIsAnotherDevice_TheSetupWaitsForItsUnit()
        {
            // decision 2026-12-30: the connected unit is not the selected logger - the dialog blocks, the station waits
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);

            Assert.IsNull(_s.ApplyWebSocketConfig("21-357", "0021357", "fast", "20", "6", out var routed));

            Assert.IsNull(routed);
            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-357"));
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.Hydra2type.Channels, "21-337's unit is not set up with it");
        }

        [TestMethod]
        public void OneUnit_WithoutSerialCannotBeToldApart_TakesTheSetup()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");

            _s.ApplyWebSocketConfig("21-297", "5145612", "fast", "20", "6", out var routed);

            Assert.AreEqual(Family, routed.Family);
            CollectionAssert.AreEqual(new[] { 6 }, _s.Hydra2type.Channels);
        }

        [TestMethod]
        public void NoSerialAndNoBinding_TheFamilyBlockAsBefore()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);

            var summary = _s.ApplyWebSocketConfig("21-337", "fast", "20", "6");

            Assert.IsNotNull(summary);
            Assert.IsFalse(_s.HasUnitConfig(Family, Unit1));
            CollectionAssert.AreEqual(new[] { 6 }, _s.Hydra2type.Channels);
        }

        #endregion

        [TestMethod]
        public void TwoDaq9600Units_ASerialWithASpaceStillFindsItsUnit()
        {
            // the DB stores some DAQ serials as "GEY 150853"; the unit reports GEY150853
            HardwareBL_Settings.RegisterActiveUnit("Daq9600", "DAQ-9600_GEY150853");
            HardwareBL_Settings.RegisterActiveUnit("Daq9600", "DAQ-9600_GEY140706");

            _s.ApplyWebSocketConfig("31-80", "GEY 150853", "slow", "60", "1 2 3", out var routed);

            Assert.AreEqual("Daq9600", routed.Family);
            Assert.AreEqual("DAQ-9600_GEY150853", routed.UnitSn);
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.ConfigFor("Daq9600", "DAQ-9600_GEY150853").Channels);
            Assert.IsTrue(_s.HasUnitConfig("Daq9600", "DAQ-9600_GEY140706"), "the other unit is frozen in its own copy");
        }

        #region review of #181

        [TestMethod]
        public void NoSerial_WithAUnitWithoutSerialStillWritesTheFamilyBlock()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");

            _s.ApplyWebSocketConfig("21-337", "fast", "20", "6");

            Assert.IsFalse(_s.HasUnitConfig(Family, "FLUKE,2625A"), "not routed to the serial-less unit");
            CollectionAssert.AreEqual(new[] { 6 }, _s.Hydra2type.Channels);
        }

        [TestMethod]
        public void NoSerial_AfterASplitGoesToTheOneUnitNotBoundToAnotherLogger()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            _s.ApplyWebSocketConfig("21-337", "0021337", "slow", "10", "1 2", out _);

            var summary = _s.ApplyWebSocketConfig("21-357", null, "fast", "20", "7", out var routed);

            Assert.IsNotNull(summary);
            Assert.AreEqual(Unit2, routed.UnitSn);
            CollectionAssert.AreEqual(new[] { 7 }, _s.ConfigFor(Family, Unit2).Channels);
            CollectionAssert.AreEqual(new[] { 1, 2 }, _s.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void NoSerial_AfterASplitWithNoFreeUnitIsNeitherAppliedNorHeld()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            _s.ApplyWebSocketConfig("21-337", "0021337", "slow", "10", "1 2", out _);
            _s.ApplyWebSocketConfig("21-357", "0021357", "slow", "10", "3", out _);

            Assert.IsNull(_s.ApplyWebSocketConfig("21-999", null, "fast", "20", "7", out var routed));
            Assert.IsNull(routed);
            Assert.IsFalse(HardwareBL_Settings.IsWebSocketConfigHeld("21-999"));
        }

        [TestMethod]
        public void ASerialWhoseUnitDiscoveryHeardWaitsForItInsteadOfTheOtherUnit()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            _s.ApplyWebSocketConfig("21-337", "0021337", "slow", "10", "1 2", out _);
            HardwareBL_Settings.NoteUnitSeenBeforeIdentification(Unit2);

            Assert.IsNull(_s.ApplyWebSocketConfig("21-357", "0021357", "fast", "20", "7", out _));

            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-357"));
            CollectionAssert.AreEqual(new[] { 1, 2 }, _s.Hydra2type.Channels, "21-337's unit keeps its setup");

            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            _s.ApplyPendingWebSocketConfig(Family, Unit2, DateTime.UtcNow, out _);
            CollectionAssert.AreEqual(new[] { 7 }, _s.ConfigFor(Family, Unit2).Channels);
            CollectionAssert.AreEqual(new[] { 1, 2 }, _s.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void Held_ASecondUnitWithoutSerialGetsItsOwnCopy()
        {
            _s.ApplyWebSocketConfig("21-297", "5145612", "fast", "20", "9", out _);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");

            _s.ApplyPendingWebSocketConfig(Family, "FLUKE,2625A", DateTime.UtcNow, out _);

            CollectionAssert.AreEqual(new[] { 9 }, _s.ConfigFor(Family, "FLUKE,2625A").Channels);
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.ConfigFor(Family, Unit1).Channels, "the scanning unit's list is unchanged");
        }

        [TestMethod]
        public void Held_AmbiguousKeepsTheSetupsThatNameASerial()
        {
            _s.ApplyWebSocketConfig("21-337", "0021337", "fast", "20", "4", out _);
            _s.ApplyWebSocketConfig("21-297", "5145612", "fast", "20", "9", out _);

            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");
            Assert.IsNull(_s.ApplyPendingWebSocketConfig(Family, "FLUKE,2625A", DateTime.UtcNow, out var ambiguous));
            Assert.IsNotNull(ambiguous);
            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-337"), "kept for its unit");

            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            Assert.IsNotNull(_s.ApplyPendingWebSocketConfig(Family, Unit1, DateTime.UtcNow, out _));
            CollectionAssert.AreEqual(new[] { 4 }, _s.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void AnUnpluggedUnitIsNotLiveUntilItIsBack()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);

            HardwareBL_Settings.UnregisterActiveUnit(Family, Unit2);
            CollectionAssert.AreEqual(new[] { Unit1 }, HardwareBL_Settings.UnitsOf(Family));

            HardwareBL_Settings.ReactivateUnit(Family, Unit2);
            CollectionAssert.AreEqual(new[] { Unit1, Unit2 }, HardwareBL_Settings.UnitsOf(Family));

            HardwareBL_Settings.ReactivateUnit(Family, "FLUKE,2625A_0099999");
            Assert.AreEqual(2, HardwareBL_Settings.UnitsOf(Family).Count, "only a unit that was dropped comes back");
        }

        [TestMethod]
        public void NoUnitConnected_ASerialSetupWaitsInsteadOfTheFamilyBlock()
        {
            // review round 3: 21-337 ran alone (no copy) and is unplugged; the page re-sends 21-357's setup
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.UnregisterActiveUnit(Family, Unit1);
            LoggerUnitBindings.Clear();

            Assert.IsNull(_s.ApplyWebSocketConfig("21-357", "0021357", "fast", "20", "7", out _));

            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-357"));
            CollectionAssert.AreEqual(new[] { 1, 2, 3 }, _s.Hydra2type.Channels, "21-337 comes back to its own setup");
        }

        [TestMethod]
        public void AFamilyThatKeepsNoUnitsIsRoutedAsBeforeWithASerial()
        {
            // the 34401A and the rest never register a unit; a Confirm with a serial must not wait forever
            HardwareBL_Settings.RegisterActiveFamily("Agilent");
            try
            {
                var summary = _s.ApplyWebSocketConfig("21-500", "MY12345", "fast", "20", "1", out var routed);

                Assert.IsNotNull(routed);
                Assert.AreEqual("Agilent", routed.Family);
                Assert.IsFalse(HardwareBL_Settings.IsWebSocketConfigHeld("21-500"));
            }
            finally
            {
                HardwareBL_Settings.UnregisterActiveFamily("Agilent");
            }
        }

        [TestMethod]
        public void AnUnpluggedUnitsSetupGoesToItsOwnCopy_NotTheOtherUnit()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            _s.ApplyWebSocketConfig("21-337", "0021337", "slow", "10", "1 2", out _);
            _s.ApplyWebSocketConfig("21-357", "0021357", "slow", "10", "3", out _);
            HardwareBL_Settings.UnregisterActiveUnit(Family, Unit2);

            // the graph re-sends every saved setup after a reload
            _s.ApplyWebSocketConfig("21-357", "0021357", "fast", "20", "4 5", out var routed);

            Assert.AreEqual(Unit2, routed.UnitSn);
            CollectionAssert.AreEqual(new[] { 4, 5 }, _s.ConfigFor(Family, Unit2).Channels);
            CollectionAssert.AreEqual(new[] { 1, 2 }, _s.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void AnUnpluggedUnitWithoutACopyWaits()
        {
            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");
            HardwareBL_Settings.UnregisterActiveUnit(Family, Unit1);

            Assert.IsNull(_s.ApplyWebSocketConfig("21-337", "0021337", "fast", "20", "4", out _));
            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-337"), "not given to the serial-less unit");
        }

        #endregion

        #region held until the unit is identified

        [TestMethod]
        public void Held_TheUnitWithThatSerialTakesItsOwnSetup()
        {
            _s.ApplyWebSocketConfig("21-337", "0021337", "fast", "20", "4", out _);
            _s.ApplyWebSocketConfig("21-357", "0021357", "fast", "30", "5", out _);

            HardwareBL_Settings.RegisterActiveUnit(Family, Unit2);
            var summary = _s.ApplyPendingWebSocketConfig(Family, Unit2, DateTime.UtcNow, out var ambiguous);

            Assert.IsNotNull(summary);
            Assert.IsNull(ambiguous);
            CollectionAssert.AreEqual(new[] { 5 }, _s.ConfigFor(Family, Unit2).Channels, "alone: the family block");
            Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-337"), "the other unit's setup waits for it");

            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            _s.ApplyPendingWebSocketConfig(Family, Unit1, DateTime.UtcNow, out ambiguous);

            Assert.IsNull(ambiguous);
            CollectionAssert.AreEqual(new[] { 4 }, _s.ConfigFor(Family, Unit1).Channels);
            CollectionAssert.AreEqual(new[] { 5 }, _s.ConfigFor(Family, Unit2).Channels, "split: unit 2 keeps its setup");
            Assert.AreEqual(30, _s.ConfigFor(Family, Unit2).Interval);
        }

        [TestMethod]
        public void Held_AUnitWithoutSerialTakesTheOnlyHeldSetup()
        {
            _s.ApplyWebSocketConfig("21-297", "5145612", "fast", "20", "4", out _);

            HardwareBL_Settings.RegisterActiveUnit(Family, "FLUKE,2625A");
            var summary = _s.ApplyPendingWebSocketConfig(Family, "FLUKE,2625A", DateTime.UtcNow, out _);

            Assert.IsNotNull(summary);
            CollectionAssert.AreEqual(new[] { 4 }, _s.Hydra2type.Channels);
        }

        [TestMethod]
        public void Held_ExpiredIsDropped()
        {
            _s.ApplyWebSocketConfig("21-337", "0021337", "fast", "20", "4", out _);

            HardwareBL_Settings.RegisterActiveUnit(Family, Unit1);
            var later = DateTime.UtcNow + HardwareBL_Settings.PendingConfigLifetime + TimeSpan.FromMinutes(1);

            Assert.IsNull(_s.ApplyPendingWebSocketConfig(Family, Unit1, later, out _));
            Assert.IsFalse(HardwareBL_Settings.IsWebSocketConfigHeld("21-337"));
        }

        #endregion
    }
}
