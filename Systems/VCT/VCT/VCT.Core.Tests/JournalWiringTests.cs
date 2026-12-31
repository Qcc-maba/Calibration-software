using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using Maba.VCT.Accessories;
using Maba.VCT.Common;
using Maba.VCT.Common.Protocol_Parser.WebSocketMessage;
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
            LoggerUnitBindings.Clear();
        }

        [TestCleanup]
        public void Cleanup()
        {
            HardwareBL_Settings._settings = null;
            HardwareBL_Settings.UnregisterActiveFamily(Hydra2DeviceBL.SETTINGS_FAMILY);
            StartsBeforeIdentification.Clear();
            LoggerUnitBindings.Clear();
            try { Directory.Delete(_root, true); } catch { }
        }

        /// <summary>
        /// An init as far as the journal sees it: the BL builds its states, and the init's first command
        /// (*RST, after the read-back) starts the new epoch with the configuration it programs.
        /// </summary>
        private static void Init(PrivateObject bl)
        {
            bl.Invoke("OnCreateStates");
            bl.Invoke("StartJournalEpoch");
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
                Init(po);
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
                Assert.AreEqual("Hydra2", (string)bound["data"]["family"], "the same family name as the ScanConfig");
            }
        }

        [TestMethod]
        public void HydraReinit_StartsANewEpoch_EvenWhenTheClockReadFails()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                Init(po);
                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));
                int epochsBefore = Events(journal, "ClockOffset").Count(e => (bool)e["data"]["newEpoch"]);

                // Re-init: the logger clock is set back; no clock read follows (or it fails).
                Init(po);
                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,10,9,29,26,23.5,23.6,0,0,0\r\n"));

                Assert.AreEqual(2, Samples(journal).Count, "the first scan after the re-init is older on the logger clock, and still journaled");
                var epochs = Events(journal, "ClockOffset").Where(e => (bool)e["data"]["newEpoch"]).ToList();
                Assert.AreEqual(epochsBefore + 1, epochs.Count, "one epoch per init");
                Assert.AreEqual(JTokenType.Null, epochs.Last()["data"]["offsetSec"].Type, "offset not measured yet");
                Assert.AreNotEqual((long)Samples(journal)[0][2], (long)Samples(journal)[1][2], "the two scans are in different epochs");
            }
        }

        [TestMethod]
        public void HydraChannelListChangedBeforeTheReinit_ScanIsJournaledWithTheProgrammedList()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                Init(po);
                int programmedVer = (int)Events(journal, "ScanConfig").Last()["data"]["ver"];

                // A new channel list reaches the settings; the logger still scans 1, 2 until its re-init.
                HardwareBL_Settings._settings.Hydra2type.Channels = new List<int> { 3, 4, 5 };
                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));

                var sample = Samples(journal).Single();
                Assert.AreEqual(programmedVer, (int)sample[5]);
                Assert.AreEqual("[23.3,23.4]", sample[6].ToString(Newtonsoft.Json.Formatting.None));
                Assert.AreEqual(0, ((JObject)sample[7]).Count, "no channel reported missing");
            }
        }

        [TestMethod]
        public void HydraSensorAssociationChanged_LaterScansNameTheNewSensor()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                Init(po);
                int before = (int)Events(journal, "ScanConfig").Last()["data"]["ver"];

                // A SensorsAssociation with the same channels: no re-init. Set without the event,
                // which would also start a certificate load from the database.
                new PrivateObject(HardwareBL_Settings._settings.Hydra2type)
                    .SetField("_channelMasters", ChannelMasterMap.Empty.With(new[] { 1 }, "31-98", false));
                po.Invoke("JournalScanConfigNow");

                var config = Events(journal, "ScanConfig").Last();
                Assert.AreNotEqual(before, (int)config["data"]["ver"]);
                Assert.AreEqual("31-98", (string)config["data"]["config"]["channels"][0]["sensor"]);

                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));
                Assert.AreEqual((int)config["data"]["ver"], (int)Samples(journal).Single()[5]);
            }
        }

        private sealed class StepClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(2026, 12, 8, 9, 0, 0, TimeSpan.FromHours(2));
        }

        [TestMethod]
        public void UnfinishedSessionLockedAtStartup_ScansAreHeld_AndWrittenOnceItReopens()
        {
            string id;
            using (var before = new SessionJournal(_root))
            {
                id = before.EnsureSession("before restart");
            }

            var clock = new StepClock();
            using (var journal = new SessionJournal(_root, clock))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);

                // Antivirus (say) holds the session at start-up: the journal waits for it.
                using (new FileStream(Path.Combine(_root, id, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Assert.IsNull(journal.OpenLatest());
                    Init(po);
                    po.SetField("_pendingLogEntries", 1);
                    po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));
                    Assert.IsTrue(host.JournalBacklogCount > 0, "held, not lost");
                }

                clock.Now += TimeSpan.FromSeconds(31);
                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,53,14,9,29,26,23.5,23.6,0,0,0\r\n"));

                Assert.AreEqual(id, journal.SessionId, "the unfinished session continued");
                Assert.AreEqual(0, host.JournalBacklogCount);
                var samples = Samples(journal);
                Assert.AreEqual(2, samples.Count, "the held scan and the new one");
                Assert.AreEqual("2026-09-29T22:52:44", (string)samples[0][3], "in the order they were read");
                Assert.IsTrue(Events(journal, "ScanConfig").Count > 0, "the configuration was held too");
            }
        }

        [TestMethod]
        public void HeldRecords_AreWrittenByTheDeviceTimer_WithoutANewRecord()
        {
            string id;
            using (var before = new SessionJournal(_root))
            {
                id = before.EnsureSession("before restart");
            }

            var clock = new StepClock();
            using (var journal = new SessionJournal(_root, clock))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                using (new FileStream(Path.Combine(_root, id, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Assert.IsNull(journal.OpenLatest());
                    Init(po);
                    po.SetField("_pendingLogEntries", 1);
                    po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));
                }

                // The logger is unplugged right after: nothing more is journaled for it.
                clock.Now += TimeSpan.FromSeconds(31);
                host.JournalFlushHeld();

                Assert.AreEqual(0, host.JournalBacklogCount);
                Assert.AreEqual(1, Samples(journal).Count);
            }
        }

        [TestMethod]
        public void HeldScan_FlushedBeforeItsBroadcast_KeepsItsStamp_AndTheBroadcastCarriesTheSameOne()
        {
            string id;
            using (var before = new SessionJournal(_root))
            {
                id = before.EnsureSession("before restart");
            }

            var clock = new StepClock();
            using (var journal = new SessionJournal(_root, clock))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                using (new FileStream(Path.Combine(_root, id, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Assert.IsNull(journal.OpenLatest());
                    Init(new PrivateObject(bl));
                    host.JournalScan(new DateTime(2026, 12, 8, 10, 0, 0), null, new List<double?> { 20.0, 21.0 }, new Dictionary<int, string>());
                }

                // The device timer opens the session and writes the held scan before its broadcast has gone out.
                clock.Now += TimeSpan.FromSeconds(31);
                host.JournalFlushHeld();
                var sample = Samples(journal).Single();
                Assert.IsTrue(sample.Count > 8 && (long)sample[8] != 0, "stamped when held, so written with it");

                HardwarePacket sent = null;
                bus.DeviceOnIncomingEvent += (o, e) => sent = e.Packet as HardwarePacket;
                host.BroadcastAllMeasurements(new List<int> { 1, 2 }, new List<double> { 20.0, 21.0 });

                Assert.IsNotNull(sent);
                Assert.IsFalse(sent.InJournal, "a held scan goes out plain");
                Assert.AreEqual((long)sample[8], sent.HeldAt, "the plain copy carries the stamp the row keeps");

                sent = null;
                host.BroadcastAllMeasurements(new List<int> { 1, 2 }, new List<double> { 20.0, 21.0 });
                Assert.AreEqual(0, sent.HeldAt, "the stamp is consumed by one broadcast");
            }
        }

        // ------------------------------------------------------------ PR 4: stored scans read back

        private static int Generation(PrivateObject bl) => (int)bl.GetField("_pollGeneration");

        /// <summary>A stop's read-back runs in a generation of its own, after the init that programmed the logger.</summary>
        private static void StopRetiresTheLoop(PrivateObject bl) => bl.SetField("_pollGeneration", Generation(bl) + 1);

        /// <returns>
        /// What the read-back told its caller straight away: true when it settled the memory without
        /// clearing it; null when it sent LOG_CLR and waits for the reply (none comes in these tests).
        /// </returns>
        private static bool? ReadBack(PrivateObject bl, int stored, params string[] replies)
        {
            bool? settled = null;
            var entries = replies.Select(Entry).ToList();
            bl.Invoke("JournalStoredScans", entries, stored, "init", Generation(bl), (Action<bool>)(s => settled = s));
            return settled;
        }

        [TestMethod]
        public void StoredScans_AfterARestart_AreJournaledInTheConfigurationAndEpochTheyWereRecordedIn_OnlyTheNewOnes()
        {
            int ver;
            long epoch;
            using (var journal = new SessionJournal(_root))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                Init(po);
                po.SetField("_pendingLogEntries", 1);
                po.Invoke("HandleLogData", Entry("22,52,44,9,29,26,23.3,23.4,0,0,0\r\n"));
                ver = (int)Samples(journal)[0][5];
                epoch = (long)Samples(journal)[0][2];
            }

            // VCT restarts. The logger kept scanning channels 1, 2 into its memory; the settings file
            // now says otherwise, and the restarted BL has programmed nothing yet.
            using (var journal = new SessionJournal(_root))
            {
                Assert.IsNotNull(journal.OpenLatest());
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                HardwareBL_Settings._settings.Hydra2type.Channels = new List<int> { 5, 6, 7 };
                var broadcasts = 0;
                bus.DeviceOnIncomingEvent += (o, e) => broadcasts++;

                Assert.IsNull(ReadBack(po, 3,
                    "22,53,44,9,29,26,23.7,23.8,0,0,0\r\n",
                    "22,52,44,9,29,26,23.3,23.4,0,0,0\r\n", // already in the journal
                    "22,53,14,9,29,26,23.5,23.6,0,0,0\r\n"), "all read and in the journal: cleared");

                var samples = Samples(journal);
                CollectionAssert.AreEqual(new[] { "2026-09-29T22:52:44", "2026-09-29T22:53:14", "2026-09-29T22:53:44" },
                    samples.Select(s => (string)s[3]).ToArray(), "oldest first, the one it had not written twice");
                Assert.IsTrue(samples.All(s => (int)s[5] == ver), "the configuration they were recorded in");
                Assert.IsTrue(samples.All(s => (long)s[2] == epoch), "the clock they were recorded on");
                Assert.AreEqual("[23.5,23.6]", samples[1][6].ToString(Newtonsoft.Json.Formatting.None), "two channels, as programmed");
                Assert.AreEqual(0, broadcasts, "old scans go to the browsers through the journal feed only");
                Assert.IsFalse(Events(journal, "ClockOffset").Count(e => (bool)e["data"]["newEpoch"]) > 1, "no epoch before the init's *RST");

                var recovered = Events(journal, "StoredScansRecovered").Single()["data"];
                Assert.AreEqual(3, (int)recovered["stored"]);
                Assert.AreEqual(3, (int)recovered["read"]);
                Assert.AreEqual(2, (int)recovered["written"]);
                Assert.AreEqual("2026-09-29T22:53:44", (string)recovered["to"]);
            }
        }

        [TestMethod]
        public void StoredScansThatCouldNotBeRead_AreLeftInTheLogger_AndCounted()
        {
            using (var journal = new SessionJournal(_root))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                Init(po);
                StopRetiresTheLoop(po);

                // Three stored: one came back garbled twice, one without its scan time.
                var settled = ReadBack(po, 3,
                    "22,52,44,9,29,26,23.3,23.4,0,0,0\r\n",
                    "23.5,23.6\r\n");

                Assert.AreEqual(true, settled, "settled without LOG_CLR: the next read-back tries them again");
                Assert.AreEqual(1, Samples(journal).Count, "a scan with no time of its own is not journaled as 'now'");
                var recovered = Events(journal, "StoredScansRecovered").Single()["data"];
                Assert.AreEqual(2, (int)recovered["unreadable"]);
                Assert.AreEqual(2, (int)recovered["leftInLogger"]);
                Assert.AreEqual("2026-09-29T22:52:44", (string)recovered["from"]);
            }
        }

        [TestMethod]
        public void TheJournaledStop_IsAskedOncePerHost_AndAnInitThatScansAnywayRecordsScanStarted()
        {
            using (var journal = new SessionJournal(_root))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                Init(po);
                Assert.IsFalse(host.ResumeJournaledStop(), "the first init after the start: not stopped");

                // The session says stopped while this host scans it (a ScanStarted that was never written).
                journal.AppendEvent("ScanStopped", new JObject { ["logger"] = 0 });
                Assert.IsFalse(host.ResumeJournaledStop(), "asked once: a later init does not stop a logger the operator sees running");
                Assert.IsFalse(host.ScanStopped);

                po.Invoke("StartJournalEpoch");
                Assert.AreEqual("set up and scanning again", (string)Events(journal, "ScanStarted").Single()["data"]["reason"]);
                Assert.IsTrue(journal.TryGetLoggerState("FLUKE,2625A", out var stopped, out _));
                Assert.IsFalse(stopped, "the session matches what the logger does");
            }
        }

        [TestMethod]
        public void NoSessionOpenAtTheFirstInit_TheLoggerIsSetUp_AndTheReopenedSessionDoesNotStopItLater()
        {
            string id;
            using (var journal = new SessionJournal(_root))
            {
                ConnectedHydra(journal, out var host, out var bus);
                Init(new PrivateObject(host.BL));
                host.RequestStopScanning("stop scan from web app");
                id = journal.SessionId;
            }

            var clock = new StepClock();
            using (var journal = new SessionJournal(_root, clock))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                // VCT starts while the stopped session's files are locked: there is no session to ask.
                using (new FileStream(Path.Combine(_root, id, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Assert.IsNull(journal.OpenLatest());
                    Assert.IsFalse(host.ResumeJournaledStop(), "no answer: the logger is set up");
                    Init(po);
                }

                // The lock clears and the session reopens: the held records, ScanStarted among them, are written.
                clock.Now += TimeSpan.FromSeconds(31);
                host.JournalFlushHeld();
                Assert.AreEqual(id, journal.SessionId);
                Assert.IsTrue(journal.TryGetLoggerState("FLUKE,2625A", out var stopped, out _));
                Assert.IsFalse(stopped, "the session matches the logger, which is scanning");
                Assert.IsFalse(host.ResumeJournaledStop(), "asked at the first init only: a later init leaves it running");
                Assert.IsFalse(host.ScanStopped);
            }
        }

        /// <summary>
        /// MBA-1129 (bench, 2026-12-30): a session that ended with 21-337 stopped, and VCT restarted on a station that
        /// waits for the first Start before it identifies. The Start of the operator's Confirm reached no device.
        /// </summary>
        private string SessionThatEndedStopped(string loggerId = "21-337")
        {
            using (var journal = new SessionJournal(_root))
            {
                ConnectedHydra(journal, out var host, out _);
                Init(new PrivateObject(host.BL));
                journal.BindLogger(host.SN, "Hydra2", loggerId);
                host.RequestStopScanning("stop scan from web app");
                return journal.SessionId;
            }
        }

        [TestMethod]
        public void AStartBeforeTheLoggerWasIdentified_ResumesTheScanTheSessionStopped()
        {
            var id = SessionThatEndedStopped();
            StartsBeforeIdentification.Add("21-337", null);

            using (var journal = new SessionJournal(_root))
            {
                Assert.AreEqual(id, journal.OpenLatest());
                ConnectedHydra(journal, out var host, out _);

                Assert.IsFalse(host.ResumeJournaledStop(), "the operator's Start is newer than the session's stop");
                Assert.IsFalse(host.ScanStopped);
                Assert.AreEqual("confirmed again before the logger was identified",
                    (string)Events(journal, "ScanStarted").Last()["data"]["reason"]);
                Assert.IsTrue(journal.TryGetLoggerState("FLUKE,2625A", out var stopped, out _));
                Assert.IsFalse(stopped, "the session says it scans");
                Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"), "taken once");
            }
        }

        [TestMethod]
        public void AStopAfterThatStart_KeepsTheLoggerStopped()
        {
            SessionThatEndedStopped();
            StartsBeforeIdentification.Add("21-337", null);
            StartsBeforeIdentification.Forget("21-337", null);

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);

                Assert.IsTrue(host.ResumeJournaledStop());
                Assert.IsTrue(host.ScanStopped);
            }
        }

        [TestMethod]
        public void AStartForAnotherLogger_DoesNotResumeThisOne()
        {
            SessionThatEndedStopped();
            StartsBeforeIdentification.Add("21-357", "0021357");

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);

                Assert.IsTrue(host.ResumeJournaledStop());
                Assert.IsTrue(host.ScanStopped);
            }
        }

        // ------------------------------------------------------------------ review of #184: through ServerCore

        /// <summary>The app's Status message for 21-337, as the WebSocket host hands it to the server.</summary>
        private static void Status(ServerCore server, string value, string loggerId = "21-337")
        {
            var ws = new WebSocketDeviceHost(server.MainEventsBus, new MockComLayer(), "WS");
            server.MainEventsBus.Fire_OnIncomingEvent(ws, new DeviceEventArgs(ws, new StatusMessage { Value = value, DeviceID = loggerId }));
        }

        private static void AddToServer(ServerCore server, HardwareDeviceHost host)
        {
            var f = typeof(ServerCore).GetField("DeviceHost_Slim", BindingFlags.Instance | BindingFlags.NonPublic);
            ((MyReaderWriterLockSlim<ConcurrentDictionary<string, HardwareDeviceHost>>)f.GetValue(server))
                .MyWriteLock(d => d.TryAdd(host.SN, host));
        }

        [TestMethod]
        public void AStartThroughTheServer_BeforeAnyDevice_ResumesTheUnitTheSessionStopped()
        {
            SessionThatEndedStopped();
            Status(new ServerCore(), "Start");

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);

                Assert.IsFalse(host.ResumeJournaledStop());
                Assert.IsFalse(host.ScanStopped);
            }
        }

        [TestMethod]
        public void AStartThenAStopThroughTheServer_KeepsTheUnitStopped()
        {
            SessionThatEndedStopped();
            var server = new ServerCore();
            Status(server, "Start");
            Status(server, "Stop");

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);

                Assert.IsTrue(host.ResumeJournaledStop());
                Assert.IsTrue(host.ScanStopped);
            }
        }

        [TestMethod]
        public void AStartThatReachesTheUnitBeforeItAskedTheSession_Counts()
        {
            // The unit is identified and its BL created, but its first init has not asked the session yet (the
            // certificates load in between). The Start reaches it: it is not stopped yet, so nothing resumes.
            SessionThatEndedStopped();
            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);
                var server = new ServerCore();
                AddToServer(server, host);
                HardwareBL_Settings.RegisterActiveFamily(Hydra2DeviceBL.SETTINGS_FAMILY);

                Status(server, "Start");

                Assert.IsFalse(host.ResumeJournaledStop(), "the Start came before the check: the unit scans");
                Assert.IsFalse(host.ScanStopped);
            }
        }

        [TestMethod]
        public void AUnitWithoutSerial_TheSessionBoundToAnotherLogger_ScansForTheOnlyStartOfItsFamily()
        {
            SessionThatEndedStopped("21-297");
            // after a restart: no family is live before identification, so the Start is noted with none (round 2)
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            HardwareBL_Settings.UnregisterActiveFamily(Hydra2DeviceBL.SETTINGS_FAMILY);
            Status(new ServerCore(), "Start");

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);

                Assert.IsFalse(host.ResumeJournaledStop(), "21-337 confirmed on the one model-only unit");
                Assert.IsFalse(host.ScanStopped);
            }
        }

        [TestMethod]
        public void AStartWhileTheCheckReadsTheSession_IsStillKept_AndNotOnceItDecided()
        {
            // round 2: the check has begun (it is reading the session) but not decided - a Start then is still kept
            SessionThatEndedStopped();
            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);
                new PrivateObject(host).SetField("_journaledStopChecked", true);
                Assert.IsTrue(host.NoteStartBeforeJournalCheck(), "begun, not decided: kept for the decision");
            }

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);
                Assert.IsTrue(host.ResumeJournaledStop());
                Assert.IsFalse(host.NoteStartBeforeJournalCheck(), "decided: an ordinary resume");
            }
        }

        [TestMethod]
        public void AStopAfterAKeptStart_WinsAtTheCheck()
        {
            // round 3: the Start was kept for the check, then a Stop came before it decided - the Stop is newer
            SessionThatEndedStopped();
            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out _);
                Assert.IsTrue(host.NoteStartBeforeJournalCheck());
                host.RequestStopScanning("stop scan from web app");

                Assert.IsFalse(host.ResumeJournaledStop(), "already held stopped by the Stop");
                Assert.IsTrue(host.ScanStopped);
                Assert.IsTrue(journal.TryGetLoggerState("FLUKE,2625A", out var stopped, out _));
                Assert.IsTrue(stopped, "the session ends stopped");
            }
        }

        [TestMethod]
        public void TheNoteIsTakenAtTheFirstCheck_EvenWhenTheSessionDoesNotSayStopped()
        {
            StartsBeforeIdentification.Add("21-337", null);
            using (var journal = new SessionJournal(_root))
            {
                journal.EnsureSession("test");
                ConnectedHydra(journal, out var host, out _);
                journal.BindLogger(host.SN, "Hydra2", "21-337");

                Assert.IsFalse(host.ResumeJournaledStop());
                Assert.IsNull(StartsBeforeIdentification.Take("FLUKE,2625A", "21-337"), "taken, not left for a later host");
            }
        }

        [TestMethod]
        public void WhileReadingBack_TheWatchdogLeavesTheDeviceAlone_AndCountsFromTheEnd()
        {
            using (var journal = new SessionJournal(_root))
            {
                ConnectedHydra(journal, out var host, out var bus);
                var measured = DateTime.UtcNow.AddMinutes(-5);
                new PrivateObject(host).SetProperty("LastMeasurementUtc", (DateTime?)measured);

                host.BeginReadBack(DateTime.UtcNow.AddMinutes(15));
                Assert.IsTrue(host.IsReadingBack(DateTime.UtcNow));
                Assert.IsFalse(host.IsReadingBack(DateTime.UtcNow.AddMinutes(16)), "bounded by the read-back's own timeout");

                host.EndReadBack();
                Assert.IsFalse(host.IsReadingBack(DateTime.UtcNow));
                Assert.IsTrue(host.LastMeasurementUtc > measured, "the watchdog's 60 s count from the end of the read-back");
            }
        }

        [TestMethod]
        public void TheNewEpochStartsJustBeforeTheReset_SoAReadBackThatFinishesLaterWritesNothing()
        {
            using (var journal = new SessionJournal(_root))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                Init(po);
                int epochs = Events(journal, "ClockOffset").Count;

                po.Invoke("OnCreateStates");
                Assert.AreEqual(epochs, Events(journal, "ClockOffset").Count, "building the states journals nothing: the read-back comes first");

                po.Invoke("StartJournalEpoch");
                Assert.AreEqual(epochs + 1, Events(journal, "ClockOffset").Count);

                // The read-back state timed out and the init went on: what it reads now would land in the new epoch.
                ReadBack(po, 1, "22,52,44,9,29,26,23.3,23.4,0,0,0\r\n");
                Assert.AreEqual(0, Samples(journal).Count);
                Assert.AreEqual(0, Events(journal, "StoredScansRecovered").Count);
            }
        }

        [TestMethod]
        public void AStoredScan_DoesNotMarkTheNextLiveBroadcast()
        {
            using (var journal = new SessionJournal(_root))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                Init(po);
                StopRetiresTheLoop(po);
                ReadBack(po, 1, "22,52,44,9,29,26,23.3,23.4,0,0,0\r\n");
                Assert.AreEqual(1, Samples(journal).Count);

                HardwarePacket sent = null;
                bus.DeviceOnIncomingEvent += (o, e) => sent = e.Packet as HardwarePacket;
                host.BroadcastAllMeasurements(new List<int> { 1, 2 }, new List<double> { 20.0, 21.0 });
                Assert.IsFalse(sent.InJournal);
                Assert.AreEqual(0, sent.JournalSeq);
                Assert.AreEqual(0, sent.HeldAt);
            }
        }

        [TestMethod]
        public void AStoredScanReadWhileNoSessionCanOpen_IsHeldWithoutAHoldStamp()
        {
            string id;
            using (var before = new SessionJournal(_root))
            {
                id = before.EnsureSession("before restart");
            }
            var clock = new StepClock();
            using (var journal = new SessionJournal(_root, clock))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                using (new FileStream(Path.Combine(_root, id, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Assert.IsNull(journal.OpenLatest());
                    Init(po);
                    StopRetiresTheLoop(po);
                    ReadBack(po, 1, "22,52,44,9,29,26,23.3,23.4,0,0,0\r\n");
                }
                clock.Now += TimeSpan.FromSeconds(31);
                host.JournalFlushHeld();

                var sample = Samples(journal).Single();
                Assert.AreEqual(8, sample.Count, "never broadcast, so no hold stamp: the feed sends it to every browser");
            }
        }

        [TestMethod]
        public void ALoggerStoppedBeforeARestart_IsKeptStopped_AndOneResumedIsNot()
        {
            using (var journal = new SessionJournal(_root))
            {
                ConnectedHydra(journal, out var host, out var bus);
                Init(new PrivateObject(host.BL));
                host.RequestStopScanning("stop scan from web app");
            }

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out var bus);
                Assert.IsTrue(host.ResumeJournaledStop());
                Assert.IsTrue(host.ScanStopped);
                Assert.AreEqual("stopped by the operator before VCT restarted", host.TakePendingStopReason(), "the tick carries the stop out");
                Assert.IsFalse(host.ResumeJournaledStop(), "already held stopped");
                Assert.AreEqual(1, Events(journal, "ScanStopped").Count, "no second ScanStopped");

                Assert.IsTrue(host.RequestResumeScanning("scan resumed from web app"));
            }

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out var bus);
                Assert.IsFalse(host.ResumeJournaledStop(), "resumed before the restart: set up and started as usual");
                Assert.IsFalse(host.ScanStopped);
            }
        }

        [TestMethod]
        public void AfterARestart_TheSessionGivesTheProgrammedChannels_AndASessionThatDoesNotKnowTheLoggerGivesNone()
        {
            using (var journal = new SessionJournal(_root))
            {
                var po = new PrivateObject(ConnectedHydra(journal, out var host, out var bus));
                Init(po);
            }
            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                ConnectedHydra(journal, out var host, out var bus);
                CollectionAssert.AreEqual(new[] { 1, 2 }, host.JournalProgrammedChannels().ToArray());

                Assert.IsTrue(journal.TryGetLoggerState("FLUKE,2625A", out var stopped, out _));
                Assert.IsFalse(stopped);
                Assert.IsFalse(journal.TryGetLoggerState("DAQ-9600", out _, out var none));
                Assert.IsNull(none);
            }
        }

        [TestMethod]
        public void HeldRecordsOverflow_DropsTheOldestScans_KeepsTheConfiguration()
        {
            var clock = new StepClock();
            var blocked = Path.Combine(_root, "blocked");
            Directory.CreateDirectory(_root);
            File.WriteAllText(blocked, "");
            // A file where the root should be: no session can be opened at all.
            using (var journal = new SessionJournal(blocked, clock))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                Init(new PrivateObject(bl));
                int configAndClock = host.JournalBacklogCount;
                Assert.IsTrue(configAndClock > 0);

                var t0 = new DateTime(2026, 12, 8, 10, 0, 0);
                for (int i = 0; i < HardwareDeviceHost.JournalBacklogLimit + 10; i++)
                {
                    host.JournalScan(t0.AddSeconds(i), null, new List<double?> { 20.0, 21.0 }, new Dictionary<int, string>());
                }
                Assert.AreEqual(HardwareDeviceHost.JournalBacklogLimit, host.JournalBacklogCount);

                var held = (System.Collections.IEnumerable)new PrivateObject(host).GetField("_journalBacklog");
                var kinds = held.Cast<object>().Select(h => (bool)new PrivateObject(h).GetField("IsScan")).ToList();
                Assert.AreEqual(configAndClock, kinds.TakeWhile(isScan => !isScan).Count(), "config, clock and certificates are still first");
            }
        }

        [TestMethod]
        public void ServerCoreStop_ReleasesTheSessionFiles_SoAStartCanReopenThem()
        {
            string id;
            using (var first = new SessionJournal(_root) { DatabaseTarget = new ServerCore().CurrentDatabaseTarget() }) // 6c-2: the database the core will run on
            {
                id = first.EnsureSession("before restart");
            }

            var core = new ServerCore();
            core.StartJournal(_root);
            core.Stop();
            Assert.IsNull(core.MainEventsBus.Journal);

            var again = core.StartJournal(_root);
            try
            {
                Assert.IsNotNull(again);
                Assert.AreEqual(id, again.SessionId);
                Assert.IsTrue(again.AppendEvent("Marker", new JObject()) > 0, "the reopened session is writable");
            }
            finally
            {
                again?.Dispose();
            }
        }

        [TestMethod]
        public void HydraScan_DisconnectedChannel_IsNullWithFlagD()
        {
            using (var journal = new SessionJournal(_root))
            {
                var bl = ConnectedHydra(journal, out var host, out var bus);
                var po = new PrivateObject(bl);
                Init(po);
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
                Init(po);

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
                Init(new PrivateObject(bl));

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
            using (var first = new SessionJournal(_root) { DatabaseTarget = new ServerCore().CurrentDatabaseTarget() }) // 6c-2: the database the core will run on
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
