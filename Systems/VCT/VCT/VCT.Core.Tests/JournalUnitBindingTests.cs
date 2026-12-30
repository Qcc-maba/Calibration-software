using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1129: the session journal says when a logger was tied to its unit by serial ("by":"serial"), and after a
    /// restart a session that ran two units of one model sets each up again with its own setup.
    /// </summary>
    [TestClass]
    public class JournalUnitBindingTests
    {
        private const string Unit1 = "FLUKE,2625A_0021337";
        private const string Unit2 = "FLUKE,2625A_0021357";

        private string _root;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1129-journal-" + Guid.NewGuid().ToString("N"));
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            HardwareBL_Settings._settings.Hydra2type.Channels = new List<int> { 1, 2 };
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            LoggerUnitBindings.Clear();
        }

        [TestCleanup]
        public void Cleanup()
        {
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            HardwareBL_Settings.UnregisterActiveFamily("Hydra2");
            HardwareBL_Settings._settings = null;
            LoggerUnitBindings.Clear();
            try { Directory.Delete(_root, true); } catch { }
        }

        private static JObject Setup(string loggerId, string channels, string sensor) => new JObject
        {
            ["loggerId"] = loggerId,
            ["rate"] = "slow",
            ["interval"] = "30",
            ["channels"] = channels,
            ["sensors"] = new JArray(new JObject { ["sensorId"] = sensor, ["channels"] = channels }),
        };

        [TestMethod]
        public void LoggerInfo_WritesByOnlyWhenBoundBySerial()
        {
            Assert.IsNull(new LoggerInfo { Ref = 0, Serial = Unit1, MabaId = "21-337" }.ToJson()["by"]);
            Assert.AreEqual("serial", (string)new LoggerInfo { Ref = 0, Serial = Unit1, MabaId = "21-337", BySerial = true }.ToJson()["by"]);
        }

        [TestMethod]
        public void BindLogger_BySerialIsJournaledAndSurvivesAReopen()
        {
            using (var journal = new SessionJournal(_root))
            {
                journal.EnsureSession("test");
                journal.BindLogger(Unit1, "Hydra2", "21-337");
                journal.BindLogger(Unit1, "Hydra2", "21-337", bySerial: true);
                journal.BindLogger(Unit2, "Hydra2", "21-357", bySerial: true);

                Assert.IsTrue(journal.TryGetLoggerSetup(Unit1, out var mabaId, out _, out _, out var family, out var bySerial, out var familyLoggers));
                Assert.AreEqual("21-337", mabaId);
                Assert.AreEqual("Hydra2", family);
                Assert.IsTrue(bySerial, "named by a browser first, then bound by serial");
                Assert.AreEqual(2, familyLoggers);
            }

            using (var journal = new SessionJournal(_root))
            {
                Assert.IsNotNull(journal.OpenLatest());
                Assert.IsTrue(journal.TryGetLoggerSetup(Unit2, out _, out _, out _, out _, out var bySerial, out var familyLoggers));
                Assert.IsTrue(bySerial, "rebuilt from LoggerBound");
                Assert.AreEqual(2, familyLoggers);
            }
        }

        [TestMethod]
        public void BindLogger_ABrowserNamedLoggerIsNotBySerial()
        {
            using (var journal = new SessionJournal(_root))
            {
                journal.EnsureSession("test");
                journal.BindLogger(Unit1, "Hydra2", "21-337");

                journal.TryGetLoggerSetup(Unit1, out _, out _, out _, out _, out var bySerial, out var familyLoggers);
                Assert.IsFalse(bySerial);
                Assert.AreEqual(1, familyLoggers);
            }
        }

        [TestMethod]
        public void ASessionFromBeforeTheUpgradeKnowsTheUnitByItsModel()
        {
            using (var journal = new SessionJournal(_root))
            {
                journal.EnsureSession("test");
                var oldRef = journal.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
                MarkLegacy(journal);

                Assert.IsTrue(journal.TryGetLoggerSetup(Unit1, out var mabaId, out _, out _, out _));
                Assert.AreEqual("21-337", mabaId);
                Assert.AreEqual(oldRef, journal.BindLogger(Unit1, "Hydra2", "21-337"), "the same logger, now under its full SN");
            }
        }

        [TestMethod]
        public void InANewSessionAModelOnlyUnitIsAnotherDevice()
        {
            using (var journal = new SessionJournal(_root))
            {
                journal.EnsureSession("test");
                var serialLess = journal.BindLogger("FLUKE,2625A", "Hydra2", "21-297");

                Assert.IsTrue(journal.TryGetLoggerSetup(Unit1, out var mabaId, out _, out _, out _));
                Assert.IsNull(mabaId);
                Assert.AreNotEqual(serialLess, journal.BindLogger(Unit1, "Hydra2", "21-337"));
            }
        }

        /// <summary>As if the open session was written by the version before MBA-1129.</summary>
        private static void MarkLegacy(SessionJournal journal)
        {
            var state = (SessionState)typeof(SessionJournal)
                .GetField("_state", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic).GetValue(journal);
            foreach (var logger in state.Loggers) logger.LegacySn = true;
        }

        [TestMethod]
        public void Restore_IntoTheUnitsOwnCopy()
        {
            HardwareDeviceHost.RestoreSetupToSettings(Setup("21-337", "11,12", "31-98"), "Hydra2", Unit1);
            HardwareDeviceHost.RestoreSetupToSettings(Setup("21-357", "13", "21-675"), "Hydra2", Unit2);

            var s = HardwareBL_Settings.Read();
            CollectionAssert.AreEqual(new[] { 11, 12 }, s.ConfigFor("Hydra2", Unit1).Channels);
            Assert.AreEqual("31-98", s.ConfigFor("Hydra2", Unit1).ChannelMasters.MasterFor(11));
            CollectionAssert.AreEqual(new[] { 13 }, s.ConfigFor("Hydra2", Unit2).Channels);
            Assert.AreEqual("21-675", s.ConfigFor("Hydra2", Unit2).ChannelMasters.MasterFor(13));
            CollectionAssert.AreEqual(new[] { 1, 2 }, s.Hydra2type.Channels, "the family block is untouched");
        }

        [TestMethod]
        public void Restore_WithoutAUnitWritesTheFamilyBlockAsBefore()
        {
            HardwareDeviceHost.RestoreSetupToSettings(Setup("21-337", "11,12", "31-98"), "Hydra2");

            var s = HardwareBL_Settings.Read();
            CollectionAssert.AreEqual(new[] { 11, 12 }, s.Hydra2type.Channels);
            Assert.IsFalse(s.HasUnitConfig("Hydra2", Unit1));
        }
    }
}
