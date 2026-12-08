using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Maba.VCT.Common;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.CommServer.BL.HydraDevices.BLCore;
using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1012 PR 2: a logger's scans reach the session journal through the real BL, raw and
    /// before they are broadcast, with the configuration the BL programmed.
    /// </summary>
    [TestClass]
    public class JournalWiringTests
    {
        private string _root;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1012-wiring-" + Guid.NewGuid().ToString("N"));
        }

        [TestCleanup]
        public void Cleanup()
        {
            HardwareBL_Settings._settings = null;
            try { Directory.Delete(_root, true); } catch { }
        }

        private static LogsResponse Entry(string reply)
        {
            var entry = new LogsResponse(true, LogsRequest.LogCommands.GetLogs);
            entry.ParseLogResponse(new HardwarePacket("LOGGED? 1\r\n", true), new HardwarePacket(reply), LogsRequest.LogCommands.GetLogs);
            return entry;
        }

        private Hydra2DeviceBL ConnectedHydra(SessionJournal journal, out HardwareDeviceHost host, out EventsBus bus)
        {
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            HardwareBL_Settings._settings.Hydra2type.Channels = new List<int> { 1, 2 };

            var blCore = new Hydra2BLCore();
            blCore.Start(new ServerCore());

            bus = new EventsBus { Journal = journal };
            var com = new MockComLayer();
            host = new HardwareDeviceHost(bus, com, new DeviceSettings());
            var sn = System.Text.Encoding.ASCII.GetBytes("FLUKE,2625A\r\n");
            com.SimulateDataReceived(sn, 0, sn.Length);

            blCore.OnDeviceConnetion(host);
            host.InitSessions();
            return (Hydra2DeviceBL)host.BL;
        }

        private static List<JToken> Lines(SessionJournal journal)
        {
            return journal.ReadSince(0).Select(l => SessionJournal.ParseLine(JournalLine.Verify(l))).ToList();
        }

        private static List<JObject> Events(SessionJournal journal, string type)
        {
            return Lines(journal).OfType<JObject>().Where(e => (string)e["type"] == type).ToList();
        }

        private static List<JArray> Samples(SessionJournal journal)
        {
            return Lines(journal).OfType<JArray>().ToList();
        }

        [TestMethod]
        public void HydraScan_IsJournaledRaw_BeforeItIsBroadcast()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                po.Invoke("OnCreateStates");
                po.SetField("_pendingLogEntries", 1);

                int samplesWhenBroadcast = -1;
                bus.DeviceOnIncomingEvent += (o, e) => samplesWhenBroadcast = Samples(journal).Count;

                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));

                var samples = Samples(journal);
                Assert.AreEqual(1, samples.Count);
                Assert.AreEqual(1, samplesWhenBroadcast, "the scan was on disk when the broadcast went out");
                Assert.AreEqual("2026-09-29T22:52:44", (string)samples[0][3], "the logger's own time, as read");
                Assert.AreEqual("[23.3,23.4]", samples[0][6].ToString(Newtonsoft.Json.Formatting.None), "raw values, not corrected");

                var config = Events(journal, "ScanConfig").Last();
                CollectionAssert.AreEqual(new[] { 1, 2 }, config["data"]["config"]["channels"].Select(c => (int)c["ch"]).ToArray());
                Assert.AreEqual("Hydra2", (string)config["data"]["config"]["family"]);
                Assert.AreEqual((int)config["data"]["ver"], (int)samples[0][5]);

                var bound = Events(journal, "LoggerBound").Single();
                Assert.AreEqual("FLUKE,2625A", (string)bound["data"]["serial"]);
            }
        }

        [TestMethod]
        public void HydraScan_DisconnectedChannel_IsNullWithFlagD()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                po.Invoke("OnCreateStates");
                po.SetField("_pendingLogEntries", 1);

                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,9.00E+9,0,0,0\r\n"));

                var sample = Samples(journal).Single();
                Assert.AreEqual("[23.3,null]", sample[6].ToString(Newtonsoft.Json.Formatting.None));
                Assert.AreEqual("D", (string)sample[7]["2"]);
            }
        }

        [TestMethod]
        public void HydraScan_AlreadyJournaled_IsNotWrittenTwice()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                po.Invoke("OnCreateStates");

                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));
                // A re-init forgets what was broadcast; the journal still knows the scan.
                po.SetField("_lastBroadcastScanTime", (DateTime?)null);
                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));

                Assert.AreEqual(1, Samples(journal).Count);
            }
        }

        [TestMethod]
        public void LoggerMabaId_StopAndStart_AreJournaled()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                new PrivateObject(bl).Invoke("OnCreateStates");

                host.LastKnownLoggerId = "21-337";
                host.RequestStopScanning("stop scan from web app");
                host.RequestResumeScanning("Confirm");

                Assert.AreEqual("21-337", (string)Events(journal, "LoggerBound").Last()["data"]["mabaId"]);
                Assert.AreEqual(1, Events(journal, "ScanStopped").Count);
                Assert.AreEqual(1, Events(journal, "ScanStarted").Count);
            }
        }

        [TestMethod]
        public void NoJournalOnTheBus_TheScanIsStillBroadcast()
        {
            var bl = ConnectedHydra(null, out var host, out var bus);
            var po = new PrivateObject(bl);
            po.SetField("_pendingLogEntries", 1);
            int sent = 0;
            bus.DeviceOnIncomingEvent += (o, e) => sent++;

            po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));

            Assert.AreEqual(1, sent);
        }

        [TestMethod]
        public void StartJournal_ReopensTheOpenSession_AndPutsItOnTheBus()
        {
            string id;
            using (var first = new SessionJournal(_root))
            {
                id = first.EnsureSession("before restart");
            }

            var core = new ServerCore();
            var journal = core.StartJournal(_root);
            try
            {
                Assert.AreSame(journal, core.MainEventsBus.Journal);
                Assert.AreEqual(id, journal.SessionId);
            }
            finally
            {
                journal.Dispose();
            }
        }
    }
}
