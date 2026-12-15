using System;
using System.Collections.Concurrent;
using System.IO;
using System.Linq;
using System.Reflection;
using Maba.VCT.Accessories;
using Maba.VCT.Common;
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
    /// MBA-1012 PR 5a: the browser's changes as journal events - {"op":"Event"}, answered EventSaved /
    /// EventRejected, sent back through the feed, and the logger setup rebuilt from them (GetSetup and the
    /// restore after a restart).
    /// </summary>
    [TestClass]
    public class BrowserEventTests
    {
        private string _root;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1012-events-" + Guid.NewGuid().ToString("N"));
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            HardwareBL_Settings.ClearPendingWebSocketConfig();
        }

        [TestCleanup]
        public void Cleanup()
        {
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            HardwareBL_Settings._settings = null;
            try { Directory.Delete(_root, true); } catch { }
        }

        private sealed class Station : IDisposable
        {
            public ServerCore Server;
            public SessionJournal Journal;
            public MockComLayer Link;
            public WebSocketDeviceHost Client;

            public void Send(string json) => Link.SimulateStringDataReceived(json);

            public JObject LastReply(string op) =>
                Link.SentStrings.Where(s => s.StartsWith("{", StringComparison.Ordinal)).Select(JObject.Parse)
                    .LastOrDefault(m => (string)m["op"] == op);

            /// <summary>A reply the feed's own thread sends, which may still be on its way when the feed is idle.</summary>
            public JObject WaitForReply(string op)
            {
                var until = DateTime.UtcNow.AddSeconds(10);
                JObject reply;
                while ((reply = LastReply(op)) == null && DateTime.UtcNow < until) System.Threading.Thread.Sleep(10);
                return reply;
            }

            public void Dispose() => Server.Stop();
        }

        private Station Start()
        {
            var server = new ServerCore();
            var journal = server.StartJournal(_root);
            var link = new MockComLayer();
            var client = new WebSocketDeviceHost(new EventsBus(), link, "c");
            server.RegisterWebSocketClient("c", client);
            return new Station { Server = server, Journal = journal, Link = link, Client = client };
        }

        private static string Event(string id, string type, JObject data) =>
            new JObject { ["op"] = "Event", ["id"] = id, ["type"] = type, ["data"] = data }.ToString(Newtonsoft.Json.Formatting.None);

        private static JObject Setup(string loggerId, string channels, params (string Sensor, string Channels)[] sensors) => new JObject
        {
            ["loggerId"] = loggerId,
            ["rate"] = "slow",
            ["interval"] = "30",
            ["channels"] = channels,
            ["sensors"] = new JArray(sensors.Select(s => new JObject
            {
                ["sensorId"] = s.Sensor,
                ["channels"] = s.Channels,
                ["units"] = "Celsius",
                ["resolution"] = "2",
            })),
        };

        private static JObject[] EventsOf(SessionJournal journal, string type) =>
            journal.ReadSince(0).Select(l => SessionJournal.ParseLine(JournalLine.Verify(l))).OfType<JObject>()
                .Where(e => (string)e["type"] == type).ToArray();

        [TestMethod]
        public void AnEvent_IsJournaledAndAnswered_AndARetryOfItIsNotWrittenTwice()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "CycleAdded", new JObject { ["cycleId"] = "c-1", ["name"] = "Cycle 1" }));
                var saved = s.LastReply("EventSaved");
                Assert.AreEqual("e-1", (string)saved["id"]);
                Assert.AreEqual(s.Journal.SessionId, (string)saved["session"]);
                long seq = (long)saved["seq"];

                s.Send(Event("e-1", "CycleAdded", new JObject { ["cycleId"] = "c-1", ["name"] = "Cycle 1" }));
                Assert.AreEqual(seq, (long)s.LastReply("EventSaved")["seq"], "the retry is answered with the first seq");

                var written = EventsOf(s.Journal, "CycleAdded").Single();
                Assert.AreEqual("e-1", (string)written["data"]["eventId"]);
                Assert.AreEqual("Cycle 1", (string)written["data"]["name"]);
            }
        }

        [TestMethod]
        public void AnEventVctCannotTake_IsRejected_AndSaysWhetherToSendItAgain()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ScanStopped", new JObject { ["logger"] = 0 }));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "written by VCT only");
                Assert.AreEqual(false, (bool)s.LastReply("EventRejected")["retry"]);

                s.Send(Event("e-2", "not a name", new JObject()));
                s.Send(Event("", "CycleAdded", new JObject()));
                s.Send(Event("e-3", "LoggerSetup", new JObject { ["sensors"] = new JArray() }));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "LoggerSetup needs loggerId");

                Assert.AreEqual(4, s.Link.SentStrings.Count(l => l.Contains("\"EventRejected\"")));
                Assert.IsNull(s.LastReply("EventSaved"));
                Assert.AreEqual(0, EventsOf(s.Journal, "ScanStopped").Length, "a browser cannot stop a logger by writing its event");
            }
        }

        [TestMethod]
        public void TheFieldsVctLabelsReplayedReadingsWith_AreChecked_BeforeTheyAreJournaled()
        {
            using (var s = Start())
            {
                JObject WithAssociations(JToken associations)
                {
                    var setup = Setup("21-337", "1", ("31-98", "1"));
                    setup["associations"] = associations;
                    return setup;
                }

                s.Send(Event("a-1", "LoggerSetup", WithAssociations(new JObject())));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "associations must be a list");
                s.Send(Event("a-2", "LoggerSetup", WithAssociations(new JArray(new JObject { ["batchChannels"] = "1" }))));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "needs deviceId");
                s.Send(Event("a-3", "LoggerSetup", WithAssociations(new JArray(new JObject { ["deviceId"] = "31-98", ["batchChannels"] = new JArray() }))));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "must be text");
                s.Send(Event("r-1", "SensorRemoved", new JObject { ["sensorId"] = "31-98", ["loggerId"] = new JObject() }));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "SensorRemoved loggerId must be text");

                s.Send(Event("a-4", "LoggerSetup", WithAssociations(new JArray(new JObject
                {
                    ["deviceId"] = "31-98", ["loggerId"] = "21-337", ["batchId"] = "31-98", ["batchChannels"] = "1", ["units"] = "°C", ["resolution"] = 2,
                }))));
                Assert.AreEqual("a-4", (string)s.LastReply("EventSaved")["id"]);
                s.Send(Event("a-5", "LoggerSetup", WithAssociations(JValue.CreateNull())));
                Assert.AreEqual("a-5", (string)s.LastReply("EventSaved")["id"], "none: labelled from its sensors");
                s.Send(Event("r-2", "SensorRemoved", new JObject { ["sensorId"] = "31-98", ["loggerId"] = "21-337" }));
                Assert.AreEqual("r-2", (string)s.LastReply("EventSaved")["id"]);
            }
        }

        [TestMethod]
        public void ASubscribedTab_GetsTheEventBackFromTheFeed_ButNotVctsOwnEvents()
        {
            using (var s = Start())
            {
                s.Journal.EnsureSession("test");
                s.Send("{\"op\":\"Subscribe\",\"session\":null,\"fromSeq\":0}");
                s.Send(Event("e-7", "MarkerAdded", new JObject { ["markerId"] = "m-1", ["type"] = "DoorOpening" }));
                Assert.IsTrue(s.Server.JournalFeed.WaitIdle(TimeSpan.FromSeconds(10)));

                var fed = s.Link.SentStrings.Where(l => l.StartsWith("{", StringComparison.Ordinal)).Select(JObject.Parse)
                    .Where(m => (string)m["op"] == "Event").ToList();
                Assert.AreEqual(1, fed.Count, "SessionStarted is VCT's own and stays in the journal");
                Assert.AreEqual("e-7", (string)fed[0]["id"]);
                Assert.AreEqual("MarkerAdded", (string)fed[0]["type"]);
                Assert.AreEqual("DoorOpening", (string)fed[0]["data"]["type"]);
                Assert.IsNull(fed[0]["data"]["eventId"], "the id is on the envelope, not in the data");
                Assert.AreEqual((long)s.LastReply("EventSaved")["seq"], (long)fed[0]["seq"]);
            }
        }

        [TestMethod]
        public void TheSetup_IsTheLastLoggerSetupMinusTheRemovals_AndSurvivesARestart()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "LoggerSetup", Setup("21-337", "1,2,3,4", ("31-98", "1,2"), ("31-99", "3,4"))));
                s.Send(Event("e-2", "LoggerSetup", Setup("21-400", "1", ("31-50", "1"))));
                s.Send(Event("e-3", "SensorRemoved", new JObject { ["loggerId"] = "21-337", ["sensorId"] = "31-99" }));
                s.Send(Event("e-4", "LoggerRemoved", new JObject { ["loggerId"] = "21-400" }));

                s.Send("{\"op\":\"GetSetup\"}");
                var loggers = (JArray)s.LastReply("Setup")["loggers"];
                Assert.AreEqual(1, loggers.Count, "the removed logger is gone");
                Assert.AreEqual("21-337", (string)loggers[0]["loggerId"]);
                CollectionAssert.AreEqual(new[] { "31-98" }, loggers[0]["sensors"].Select(x => (string)x["sensorId"]).ToArray());
                Assert.IsNull(loggers[0]["eventId"]);
                Assert.AreEqual(1, EventsOf(s.Journal, "LoggerSetup").Count(e => (string)e["data"]["loggerId"] == "21-400"), "nothing is deleted from the journal");
            }

            using (var journal = new SessionJournal(_root))
            {
                Assert.IsNotNull(journal.OpenLatest());
                var setup = journal.GetSetup(out _);
                Assert.AreEqual("21-337", (string)setup.Single()["loggerId"]);
                Assert.AreEqual(1, ((JArray)setup.Single()["sensors"]).Count);
            }
        }

        [TestMethod]
        public void GetSetup_SaysWhetherTheSessionWasEverSetUp_SoAnEmptyListAfterRemovalsIsNotNeverSetUp()
        {
            using (var s = Start())
            {
                s.Journal.EnsureSession("test");
                s.Send("{\"op\":\"GetSetup\"}");
                Assert.AreEqual(false, (bool)s.LastReply("Setup")["hasSetup"], "never set up: the page re-sends its own copy");

                s.Send(Event("e-1", "LoggerSetup", Setup("21-337", "1", ("31-98", "1"))));
                s.Send(Event("e-2", "LoggerRemoved", new JObject { ["loggerId"] = "21-337" }));
                s.Send("{\"op\":\"GetSetup\"}");
                var reply = s.LastReply("Setup");
                Assert.AreEqual(0, ((JArray)reply["loggers"]).Count);
                Assert.AreEqual(true, (bool)reply["hasSetup"], "every logger removed: the page re-sends nothing");

                var snapshot = JObject.Parse(File.ReadAllText(Path.Combine(_root, s.Journal.SessionId, "session.json")));
                Assert.AreEqual(0, ((JArray)snapshot["setup"]).Count);
                Assert.AreEqual(true, (bool)snapshot["hasSetup"], "session.json tells the two apart too");
            }

            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                journal.GetSetup(out _, out var hasSetup);
                Assert.IsTrue(hasSetup, "rebuilt from the files");
            }
        }

        [TestMethod]
        public void GetSetup_WithoutAJournal_SaysSo()
        {
            var server = new ServerCore();
            var link = new MockComLayer();
            server.RegisterWebSocketClient("c", new WebSocketDeviceHost(new EventsBus(), link, "c"));
            link.SimulateStringDataReceived("{\"op\":\"GetSetup\"}");
            link.SimulateStringDataReceived(Event("e-1", "CycleAdded", new JObject()));
            var replies = link.SentStrings.Select(JObject.Parse).ToList();
            Assert.AreEqual(false, (bool)replies[0]["journal"]);
            Assert.AreEqual("EventRejected", (string)replies[1]["op"]);
            Assert.AreEqual(false, (bool)replies[1]["retry"]);
        }

        [TestMethod]
        public void GetEvents_ReturnsTheTypesAsked_InPages_WithTheIdOnTheEvent()
        {
            using (var s = Start())
            {
                for (int i = 0; i < 3; i++) s.Send(Event("c-" + i, "CycleState", new JObject { ["cycleUid"] = "u", ["n"] = i }));
                s.Send(Event("w-1", "WizardContext", new JObject { ["url"] = "/x" }));
                s.Send(Event("d-1", "CycleDeleted", new JObject { ["cycleUid"] = "u" }));

                s.Send("{\"op\":\"GetEvents\",\"types\":[\"CycleState\",\"CycleDeleted\"],\"limit\":2}");
                var first = s.LastReply("Events");
                Assert.AreEqual(true, (bool)first["journal"]);
                Assert.AreEqual(s.Journal.SessionId, (string)first["session"]);
                var events = (JArray)first["events"];
                CollectionAssert.AreEqual(new[] { "c-0", "c-1" }, events.Select(e => (string)e["id"]).ToArray());
                Assert.IsNull(events[0]["data"]["eventId"], "the id is on the event, not in its data");
                Assert.AreEqual(0, (int)events[0]["data"]["n"]);
                Assert.IsNotNull(events[0]["pc"]);
                Assert.AreEqual(true, (bool)first["more"]);

                s.Send("{\"op\":\"GetEvents\",\"types\":[\"CycleState\",\"CycleDeleted\"],\"fromSeq\":" + (long)first["lastSeq"] + "}");
                var rest = s.LastReply("Events");
                CollectionAssert.AreEqual(new[] { "CycleState", "CycleDeleted" }, ((JArray)rest["events"]).Select(e => (string)e["type"]).ToArray());
                Assert.AreEqual(false, (bool)rest["more"]);

                s.Send("{\"op\":\"GetEvents\",\"types\":[\"SessionStarted\"]}");
                Assert.AreEqual("SessionStarted", (string)s.LastReply("Events")["events"][0]["type"], "VCT's own types can be read too");
                Assert.IsNull(s.LastReply("Events")["events"][0]["id"]);

                s.Send("{\"op\":\"GetEvents\"}");
                StringAssert.Contains((string)s.LastReply("Error")["error"], "types");
            }
        }

        [TestMethod]
        public void GetEvents_NamingASessionNoLongerOpen_StartsTheOpenOneOver()
        {
            using (var s = Start())
            {
                s.Send(Event("a-1", "CycleState", new JObject { ["n"] = 1 }));
                s.Send(Event("a-2", "CycleState", new JObject { ["n"] = 2 }));
                s.Send("{\"op\":\"GetEvents\",\"types\":[\"CycleState\"],\"limit\":1}");
                var first = s.LastReply("Events");
                string sessionA = (string)first["session"];
                Assert.AreEqual(false, (bool)first["restarted"]);

                s.Journal.CloseSession("test");
                s.Send(Event("b-1", "CycleState", new JObject { ["n"] = 3 }));
                Assert.AreNotEqual(sessionA, s.Journal.SessionId);

                s.Send("{\"op\":\"GetEvents\",\"types\":[\"CycleState\"],\"fromSeq\":" + (long)first["lastSeq"] + ",\"session\":\"" + sessionA + "\"}");
                var next = s.LastReply("Events");
                Assert.AreEqual(true, (bool)next["restarted"], "review of #122: never A's seqs applied to B");
                Assert.AreEqual(s.Journal.SessionId, (string)next["session"]);
                CollectionAssert.AreEqual(new[] { "b-1" }, ((JArray)next["events"]).Select(e => (string)e["id"]).ToArray(), "B from its start");
            }
        }

        [TestMethod]
        public void Subscribe_FromTime_IsEchoed_LeavesOutWhatCameBefore_AndSaysCaughtUp()
        {
            using (var s = Start())
            {
                s.Send(Event("c-1", "CycleState", new JObject { ["cycleUid"] = "u" }));
                var later = DateTime.Now.AddHours(1).ToString("yyyy-MM-dd'T'HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture);
                s.Send("{\"op\":\"Subscribe\",\"session\":null,\"fromSeq\":-1,\"fromTime\":\"" + later + "\"}");
                Assert.IsTrue(s.Server.JournalFeed.WaitIdle(TimeSpan.FromSeconds(10)));

                var subscribed = s.WaitForReply("Subscribed");
                StringAssert.Contains(s.Link.SentStrings.Single(l => l.Contains("\"Subscribed\"")), "\"fromTime\":\"" + later + "\"",
                    "this VCT honoured fromTime (a time with no offset and no milliseconds comes back as written)");
                Assert.AreEqual(0L, (long)subscribed["afterSeq"]);
                Assert.AreEqual(s.Journal.LastSeq, (long)s.WaitForReply("CaughtUp")["seq"]);
                Assert.IsNull(s.LastReply("Event"), "stamped before the time");

                s.Send(Event("c-2", "CycleState", new JObject { ["cycleUid"] = "u" }));
                Assert.IsTrue(s.Server.JournalFeed.WaitIdle(TimeSpan.FromSeconds(10)));
                Assert.AreEqual("c-2", (string)s.LastReply("Event")["id"], "after the catch-up everything is live");

                s.Send("{\"op\":\"Subscribe\",\"fromSeq\":-1,\"fromTime\":\"soon\"}");
                StringAssert.Contains((string)s.LastReply("Error")["error"], "fromTime");
            }
        }

        [TestMethod]
        public void GetEvents_WithoutAJournal_SaysSo()
        {
            var server = new ServerCore();
            var link = new MockComLayer();
            server.RegisterWebSocketClient("c", new WebSocketDeviceHost(new EventsBus(), link, "c"));
            link.SimulateStringDataReceived("{\"op\":\"GetEvents\",\"types\":[\"CycleState\"]}");
            var reply = JObject.Parse(link.SentStrings.Single());
            Assert.AreEqual("Events", (string)reply["op"]);
            Assert.AreEqual(false, (bool)reply["journal"]);
        }

        [TestMethod]
        public void ALoggerRemovedWhileConnected_IsStopped_SoNothingIsRecordedAfterTheRemoval()
        {
            using (var s = Start())
            {
                var host = new HardwareDeviceHost(s.Server.MainEventsBus, new MockComLayer(), new DeviceSettings());
                var idn = System.Text.Encoding.ASCII.GetBytes("FLUKE,2625A\r\n");
                ((MockComLayer)host.InternalComLayer).SimulateDataReceived(idn, 0, idn.Length);
                host.InitSessions();
                host.BL = new MockDeviceBL { SettingsFamily = Hydra2DeviceBL.SETTINGS_FAMILY, CanStopScanning = true };
                host.LastKnownLoggerId = "21-337";
                var f = typeof(ServerCore).GetField("DeviceHost_Slim", BindingFlags.Instance | BindingFlags.NonPublic);
                ((MyReaderWriterLockSlim<ConcurrentDictionary<string, HardwareDeviceHost>>)f.GetValue(s.Server)).MyWriteLock(d => d.TryAdd(host.SN, host));

                s.Send(Event("e-1", "LoggerRemoved", new JObject { ["loggerId"] = "21-337" }));

                Assert.IsTrue(host.ScanStopped, "held stopped; the tick reads it back and stops it");
                Assert.AreEqual("removed from the session", host.TakePendingStopReason());
                Assert.AreEqual("removed from the session", (string)EventsOf(s.Journal, "ScanStopped").Single()["data"]["reason"]);

                s.Send(Event("e-1", "LoggerRemoved", new JObject { ["loggerId"] = "21-337" }));
                Assert.IsNull(host.TakePendingStopReason(), "a retry of the removal does not stop it again");
            }
        }

        private sealed class StepClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(2026, 12, 9, 9, 0, 0, TimeSpan.FromHours(2));
        }

        /// <summary>A logger host with this identification serial, on <paramref name="bus"/>.</summary>
        private static HardwareDeviceHost Logger(EventsBus bus, string serial)
        {
            var link = new MockComLayer();
            var host = new HardwareDeviceHost(bus, link, new DeviceSettings());
            var idn = System.Text.Encoding.ASCII.GetBytes(serial + "\r\n");
            link.SimulateDataReceived(idn, 0, idn.Length);
            host.InitSessions();
            return host;
        }

        /// <summary>A session that knows a 2625A and a DAQ-9600 by serial and family, with a confirmed setup for each.</summary>
        private void SessionWithTwoLoggers()
        {
            using (var journal = new SessionJournal(_root) { DatabaseTarget = new ServerCore().CurrentDatabaseTarget() }) // 6c-2: as the restarted core
            {
                journal.EnsureSession("test");
                journal.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
                // The serial only has to be this logger's; the session says its family.
                journal.BindLogger("FLUKE,2625B", "Daq9600", "31-83");
                journal.RecordBrowserEvent("e-1", "LoggerSetup", Setup("21-337", "11,12", ("31-98", "11,12")), out _, out _);
                journal.RecordBrowserEvent("e-2", "LoggerSetup", Setup("31-83", "1,2", ("31-50", "1,2")), out _, out _);
            }
        }

        private static int[] Channels(HardwareBL_DeviceType family) => (family.Channels ?? new System.Collections.Generic.List<int>()).ToArray();

        [TestMethod]
        public void AfterARestart_EachLoggerGetsItsOwnSetupBack_InItsOwnFamily_AsItIsIdentified()
        {
            SessionWithTwoLoggers();
            var settings = HardwareBL_Settings.Read();
            using (var journal = new SessionJournal(_root))
            {
                Assert.IsNotNull(journal.OpenLatest());
                var bus = new EventsBus { Journal = journal };

                var fluke = Logger(bus, "FLUKE,2625A");
                fluke.ApplyJournalOnIdentification();
                CollectionAssert.AreEqual(new[] { 11, 12 }, Channels(settings.Hydra2type));
                Assert.AreEqual("31-98", settings.Hydra2type.ChannelMasters.MasterFor(11));
                Assert.AreEqual("21-337", fluke.LastKnownLoggerId, "named by the session before any browser does");
                var daqBefore = Channels(settings.Daq9600);

                // The 2625A's BL is live now, so routing by MABA id would send the DAQ's setup to Hydra2.
                HardwareBL_Settings.RegisterActiveFamily(Hydra2DeviceBL.SETTINGS_FAMILY);
                Logger(bus, "FLUKE,2625B").ApplyJournalOnIdentification();
                CollectionAssert.AreEqual(new[] { 1, 2 }, Channels(settings.Daq9600));
                Assert.AreEqual("31-50", settings.Daq9600.ChannelMasters.MasterFor(1));
                CollectionAssert.AreEqual(new[] { 11, 12 }, Channels(settings.Hydra2type), "the 2625A keeps its own channels");
                Assert.AreEqual("31-98", settings.Hydra2type.ChannelMasters.MasterFor(11), "and its own sensors");
                CollectionAssert.AreNotEqual(daqBefore, Channels(settings.Daq9600));
                Assert.IsFalse(HardwareBL_Settings.IsWebSocketConfigHeld("31-83"), "applied, not held");

                // A browser confirms other channels; a replug of the 2625A keeps them.
                settings.Hydra2type.Channels = new System.Collections.Generic.List<int> { 3 };
                fluke.ApplyJournalOnIdentification();
                CollectionAssert.AreEqual(new[] { 3 }, Channels(settings.Hydra2type), "restored once per run, not on every identification");
                HardwareBL_Settings.UnregisterActiveFamily(Hydra2DeviceBL.SETTINGS_FAMILY);
            }
        }

        [TestMethod]
        public void ASessionLockedAtStartUp_RestoresTheSetupWhenTheLoggerFirstReachesIt_AndReinitsIt()
        {
            string id;
            SessionWithTwoLoggers();
            using (var before = new SessionJournal(_root)) { id = before.OpenLatest(); }

            var clock = new StepClock();
            using (var journal = new SessionJournal(_root, clock))
            {
                var bus = new EventsBus { Journal = journal };
                HardwareDeviceHost host;
                using (new FileStream(Path.Combine(_root, id, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    Assert.IsNull(journal.OpenLatest());
                    host = Logger(bus, "FLUKE,2625A");
                    host.ApplyJournalOnIdentification();
                    CollectionAssert.AreNotEqual(new[] { 11, 12 }, Channels(HardwareBL_Settings.Read().Hydra2type), "no session to read yet");
                }

                clock.Now += TimeSpan.FromSeconds(31);
                host.JournalEvent("Marker");
                Assert.AreEqual(id, journal.SessionId, "the unfinished session resumed");
                CollectionAssert.AreEqual(new[] { 11, 12 }, Channels(HardwareBL_Settings.Read().Hydra2type), "set up again from it");
                Assert.AreEqual("setup restored from the session journal", host.TakePendingReconfigureReason(),
                    "it was already set up from the settings file, so it is set up again");
            }
        }

        [TestMethod]
        public void ALoggerRemovedWhileItWasNotConnected_IsHeldStoppedWhenItIsIdentified_AndAConfirmBringsItBack()
        {
            SessionWithTwoLoggers();
            using (var journal = new SessionJournal(_root))
            {
                journal.OpenLatest();
                journal.RecordBrowserEvent("e-3", "LoggerRemoved", new JObject { ["loggerId"] = "21-337" }, out _, out _);
                var host = Logger(new EventsBus { Journal = journal }, "FLUKE,2625A");

                var before = Channels(HardwareBL_Settings.Read().Hydra2type);
                host.ApplyJournalOnIdentification();
                Assert.IsTrue(host.ScanStopped);
                Assert.AreEqual("removed from the session", host.TakePendingStopReason());
                CollectionAssert.AreEqual(before, Channels(HardwareBL_Settings.Read().Hydra2type), "a removed logger is not set up again");

                journal.RecordBrowserEvent("e-4", "LoggerSetup", Setup("21-337", "11"), out _, out _);
                Assert.IsTrue(journal.TryGetLoggerSetup("FLUKE,2625A", out _, out var setup, out var removed));
                Assert.IsFalse(removed, "set up again: no longer removed");
                Assert.AreEqual("11", (string)setup["channels"]);
            }
        }

        [TestMethod]
        public void ARemovalAfterARestart_FindsTheLoggerByTheSessionsSerial_BeforeAnyBrowserNamedIt()
        {
            SessionWithTwoLoggers();
            using (var s = Start())
            {
                var host = Logger(s.Server.MainEventsBus, "FLUKE,2625A");
                host.BL = new MockDeviceBL { SettingsFamily = Hydra2DeviceBL.SETTINGS_FAMILY, CanStopScanning = true };
                var f = typeof(ServerCore).GetField("DeviceHost_Slim", BindingFlags.Instance | BindingFlags.NonPublic);
                ((MyReaderWriterLockSlim<ConcurrentDictionary<string, HardwareDeviceHost>>)f.GetValue(s.Server)).MyWriteLock(d => d.TryAdd(host.SN, host));
                Assert.IsNull(host.LastKnownLoggerId);

                s.Send(Event("e-9", "LoggerRemoved", new JObject { ["loggerId"] = "21-337" }));
                Assert.IsTrue(host.ScanStopped);
            }
        }

        [TestMethod]
        public void ASensorRemoved_TakesItsChannelsOffTheLogger_AndIsFoundWhateverTheSpaces()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "LoggerSetup", Setup("21-337", "01,02,03,04", ("31-98", "1,2"), ("31-99 ", "03,04"))));
                s.Send(Event("e-2", "SensorRemoved", new JObject { ["sensorId"] = "31-99" }));
                s.Send("{\"op\":\"GetSetup\"}");
                var logger = ((JArray)s.LastReply("Setup")["loggers"]).Single();
                Assert.AreEqual("1,2", (string)logger["channels"], "after a restart they would be scanned with no sensor of their own");
                CollectionAssert.AreEqual(new[] { "31-98" }, logger["sensors"].Select(x => (string)x["sensorId"]).ToArray());
            }
        }

        [TestMethod]
        public void ALoggerSetupWhoseFieldsAreNotText_IsRejectedAtOnce()
        {
            using (var s = Start())
            {
                var bad = Setup("21-337", "1");
                bad["channels"] = new JArray(1, 2, 3);
                s.Send(Event("e-1", "LoggerSetup", bad));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "channels must be text");

                var badSensor = Setup("21-337", "1", ("31-98", "1"));
                badSensor["sensors"][0]["channels"] = new JObject();
                s.Send(Event("e-2", "LoggerSetup", badSensor));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "must be text");
                Assert.IsNull(s.LastReply("EventSaved"));
            }
        }

        [TestMethod]
        public void TheRestore_ClearsTheSensorsTheLoggersChannelsHadBefore_AsAConfirmDoes()
        {
            // A channel the restored setup no longer has must not keep its old sensor.
            var settings = HardwareBL_Settings.Read();
            settings.Hydra2type.ChannelMasters = ChannelMasterMap.Empty.With(new[] { 5 }, "31-OLD", replace: true);

            HardwareDeviceHost.RestoreSetupToSettings(Setup("21-337", "11,12", ("31-98", "11,12")), "Hydra2");

            var masters = settings.Hydra2type.ChannelMasters;
            Assert.AreEqual("31-98", masters.MasterFor(11));
            Assert.AreNotEqual("31-OLD", masters.MasterFor(5));
            StringAssert.Contains(HardwareDeviceHost.RestoreSetupToSettings(Setup("21-337", "1"), null), "does not say which family");
        }
    }
}
