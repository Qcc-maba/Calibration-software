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
    }
}
