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

        [TestMethod]
        public void AfterARestart_TheSessionsSetupGoesBackIntoTheSettings_BeforeAnyBrowserConnects()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "LoggerSetup", Setup("21-337", "11,12", ("31-98", "11,12"))));
            }
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            Assert.IsFalse(HardwareBL_Settings.IsWebSocketConfigHeld("21-337"));

            var server = new ServerCore();
            try
            {
                server.StartJournal(_root);
                Assert.IsTrue(HardwareBL_Settings.IsWebSocketConfigHeld("21-337"),
                    "no logger identified yet: held, and applied when it is, as an early Confirm is");
            }
            finally
            {
                server.Stop();
            }
        }
    }
}
