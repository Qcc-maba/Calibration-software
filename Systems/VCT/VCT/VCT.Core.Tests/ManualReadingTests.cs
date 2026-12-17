using System;
using System.IO;
using System.Linq;
using Maba.VCT.Accessories;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-634: manual chamber readings as browser events - validated, corrected with the Master Instrument's
    /// certificate (loaded once per session and journaled before the reading), answered with the corrected value,
    /// and kept as they stand (an edit replaces, a delete removes) in the session's state.
    /// </summary>
    [TestClass]
    public class ManualReadingTests
    {
        private string _root;
        private int _loads;

        /// <summary>Deviation 0.1 at 0 °C and 0.3 at 50 °C: 20.0 reads 20.0 - (0.1 + 0.2 * 20 / 50) = 19.82.</summary>
        private static readonly JArray Certificate = new JArray(new JArray(0.0, 0.1, 0.0), new JArray(50.0, 0.3, 0.0));

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba634-manual-" + Guid.NewGuid().ToString("N"));
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            _loads = 0;
            ServerCore.ResetManualCertificateMisses();
            ServerCore.ManualCertificateSource = master =>
            {
                _loads++;
                return master == "31-98" ? (JArray)Certificate.DeepClone() : master == "31-00" ? new JArray() : null;
            };
        }

        [TestCleanup]
        public void Cleanup()
        {
            ServerCore.ManualCertificateSource = null;
            ServerCore.ResetManualCertificateMisses();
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

            /// <summary>Sends one message and waits until the manual events it queued are journaled and answered.</summary>
            public void Send(string json)
            {
                Link.SimulateStringDataReceived(json);
                WaitForEvents();
            }

            /// <summary>Waits until every browser event this client queued is journaled and answered.</summary>
            public void WaitForEvents()
            {
                Assert.IsTrue(Server.EventQueueOf(Client).Wait(TimeSpan.FromSeconds(10)), "the client's events finished");
            }

            public JObject LastReply(string op) =>
                Link.SentStrings.Where(s => s.StartsWith("{", StringComparison.Ordinal)).Select(JObject.Parse)
                    .LastOrDefault(m => (string)m["op"] == op);

            public void Dispose() => Server.Stop();
        }

        private Station Start()
        {
            var server = new ServerCore { StationZone = TimeZoneInfo.Utc };
            var journal = server.StartJournal(_root);
            var link = new MockComLayer();
            var client = new WebSocketDeviceHost(new EventsBus(), link, "c");
            server.RegisterWebSocketClient("c", client);
            return new Station { Server = server, Journal = journal, Link = link, Client = client };
        }

        private static string Event(string id, string type, JObject data) =>
            new JObject { ["op"] = "Event", ["id"] = id, ["type"] = type, ["data"] = data }.ToString(Newtonsoft.Json.Formatting.None);

        private static JObject Reading(string readingId, JToken value, string master = "31-98", int channel = 1) => new JObject
        {
            ["readingId"] = readingId,
            ["orderDetailsItemId"] = 6231,
            ["master"] = master,
            ["channel"] = channel,
            ["point"] = "P1",
            ["time"] = "2026-12-17T08:30:00",
            ["value"] = value,
            ["units"] = "C",
            // what the browser may not decide: VCT replaces both
            ["corrected"] = 99,
            ["correction"] = "certificate",
        };

        private static JObject[] EventsOf(SessionJournal journal, string type) =>
            journal.ReadSince(0).Select(l => SessionJournal.ParseLine(JournalLine.Verify(l))).OfType<JObject>()
                .Where(e => (string)e["type"] == type).ToArray();

        [TestMethod]
        public void AReading_IsCorrectedWithTheMastersCertificate_JournaledBeforeIt_AndAnsweredWithTheValue()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));

                var saved = s.LastReply("EventSaved");
                Assert.AreEqual("e-1", (string)saved["id"]);
                Assert.AreEqual("r-1", (string)saved["readingId"]);
                Assert.AreEqual(19.82, (double)saved["corrected"], 1e-9);
                Assert.AreEqual("certificate", (string)saved["correction"]);

                var certificate = EventsOf(s.Journal, "CertificateLoaded").Single();
                Assert.AreEqual("31-98", (string)certificate["data"]["sensor"]);
                var reading = EventsOf(s.Journal, "ManualReading").Single();
                Assert.IsTrue((long)certificate["seq"] < (long)reading["seq"], "the certificate is in the journal before the reading it corrects");
                Assert.AreEqual(20.0, (double)reading["data"]["value"], "the raw value is kept as typed");
                Assert.AreEqual(19.82, (double)reading["data"]["corrected"], 1e-9);
                Assert.AreEqual("2026-12-17T08:30:00", (string)reading["data"]["time"]);
                Assert.AreEqual("2026-12-17T08:30:00Z", (string)reading["data"]["utc"]);
            }
        }

        [TestMethod]
        public void TheCertificate_IsLoadedOncePerSession_AndPinned()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                s.Send(Event("e-2", "ManualReading", Reading("r-2", 25.0, channel: 2)));

                Assert.AreEqual(1, _loads, "the second reading uses the certificate the session already holds");
                Assert.AreEqual(1, EventsOf(s.Journal, "CertificateLoaded").Length);
                Assert.AreEqual(25.0 - (0.1 + 0.2 * 25 / 50), (double)s.LastReply("EventSaved")["corrected"], 1e-9);
            }
        }

        [TestMethod]
        public void AMasterWithoutACertificate_IsJournaledUncorrected_AndSaysWhy()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0, master: "31-00")));
                Assert.AreEqual(JTokenType.Null, s.LastReply("EventSaved")["corrected"].Type);
                Assert.AreEqual("noCertificate", (string)s.LastReply("EventSaved")["correction"]);

                s.Send(Event("e-2", "ManualReading", Reading("r-2", 20.0, master: "99-99")));
                Assert.AreEqual("unavailable", (string)s.LastReply("EventSaved")["correction"], "a failed read is not 'none on file'");

                s.Send(Event("e-3", "ManualReading", Reading("r-3", 21.0, master: "99-99")));
                Assert.AreEqual(2, _loads, "a master that had none is not asked again at once");
                Assert.AreEqual(0, EventsOf(s.Journal, "CertificateLoaded").Length);
                Assert.AreEqual(3, EventsOf(s.Journal, "ManualReading").Length, "the readings are kept all the same");
            }
        }

        [TestMethod]
        public void AMasterWithNoCertificateOnFile_StaysNoCertificate_WhileItsAnswerIsCached()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0, master: "31-00")));
                s.Send(Event("e-2", "ManualReading", Reading("r-2", 21.0, master: "31-00")));
                Assert.AreEqual(1, _loads, "asked once");
                Assert.AreEqual("noCertificate", (string)s.LastReply("EventSaved")["correction"], "the cached answer is not taken for a failed read");
            }
        }

        [TestMethod]
        public void ARetryOfASavedReading_LoadsNoCertificate_AndIsAnsweredWithTheSavedOne()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0, master: "99-99")));
                ServerCore.ResetManualCertificateMisses();
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0, master: "99-99")));
                Assert.AreEqual(1, _loads, "the retry asked nothing of the database");
                Assert.AreEqual(1, EventsOf(s.Journal, "ManualReading").Length);
            }
        }

        [TestMethod]
        public void ASessionCertificateThatIsNotATable_IsNeverOverwritten()
        {
            using (var s = Start())
            {
                var its90 = new JObject { ["its90"] = new JObject { ["RTP"] = 100.0 } };
                s.Journal.EnsureSession("test");
                s.Journal.RecordCertificate("31-98", its90);
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                Assert.AreEqual(0, _loads, "no table is loaded over it");
                Assert.AreEqual("noCertificate", (string)s.LastReply("EventSaved")["correction"]);
                Assert.IsTrue(JToken.DeepEquals(its90, s.Journal.CertificateOf("31-98")), "the logger's certificate stays");
            }
        }

        [TestMethod]
        public void ATimeWithAnOffset_AndIdsOutOfRange_AreRefused()
        {
            using (var s = Start())
            {
                var utc = Reading("r-1", 20.0);
                utc["time"] = "2026-12-17T06:30:00Z";
                s.Send(Event("e-1", "ManualReading", utc));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "without an offset");

                var offset = Reading("r-2", 20.0);
                offset["time"] = "2026-12-17T08:30:00+02:00";
                s.Send(Event("e-2", "ManualReading", offset));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "without an offset");

                var big = Reading("r-3", 20.0);
                big["orderDetailsItemId"] = 2147483648L;
                s.Send(Event("e-3", "ManualReading", big));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "orderDetailsItemId");

                s.Send("{\"op\":\"Event\",\"id\":\"e-4\",\"type\":\"ManualReading\",\"data\":{\"readingId\":\"r-4\",\"orderDetailsItemId\":6231,"
                    + "\"master\":\"31-98\",\"channel\":99999999999999999999999,\"time\":\"2026-12-17T08:30:00\",\"value\":20}}");
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "channel");
                Assert.AreEqual(0, EventsOf(s.Journal, "ManualReading").Length);
            }
        }

        [TestMethod]
        public void AClosedSession_KeepsItsManualConfirmation_AndItsEventsCanBeRead()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                var closed = s.Journal.SessionId;
                var lastManual = (long)s.LastReply("EventSaved")["seq"];
                s.Journal.CloseSession("test");
                s.Journal.EnsureSession("test");

                var listed = s.Journal.ListClosedSessions().Single(x => (string)x["session"] == closed);
                Assert.AreEqual(lastManual, (long)listed["lastManualSeq"]);
                Assert.AreEqual(0, (long)listed["manualConfirmedUpTo"]);

                var read = s.Journal.ReadClosedEvents(closed, 0, new[] { "ManualReading" }, 100, 1 << 20, out var more, out _);
                Assert.AreEqual(1, read.Count);
                Assert.IsFalse(more);
                Assert.IsNull(s.Journal.ReadClosedEvents("no-such", 0, new[] { "ManualReading" }, 100, 1 << 20, out _, out _));

                s.Send(Event("e-2", "ManualReadingsConfirmed", new JObject { ["session"] = closed, ["upToSeq"] = lastManual }));
                listed = s.Journal.ListClosedSessions().Single(x => (string)x["session"] == closed);
                Assert.AreEqual(lastManual, (long)listed["manualConfirmedUpTo"], "kept in the closed session's confirmed.json");
                Assert.AreEqual(0, (long)listed["confirmedUpTo"], "the samples' own confirmation is left as it was");
            }
        }

        [TestMethod]
        public void AnEventSentAfterAReading_IsJournaledAfterIt_EvenWhileTheCertificateLoads()
        {
            ServerCore.ManualCertificateSource = master =>
            {
                System.Threading.Thread.Sleep(300);
                _loads++;
                return (JArray)Certificate.DeepClone();
            };
            using (var s = Start())
            {
                s.Link.SimulateStringDataReceived(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                s.Link.SimulateStringDataReceived(Event("e-2", "CycleAdded", new JObject { ["cycleId"] = "c-1" }));
                s.WaitForEvents();

                var reading = EventsOf(s.Journal, "ManualReading").Single();
                var cycle = EventsOf(s.Journal, "CycleAdded").Single();
                Assert.IsTrue((long)reading["seq"] < (long)cycle["seq"], "the tab's later event did not overtake the reading");
                Assert.AreEqual("certificate", (string)reading["data"]["correction"]);
            }
        }

        [TestMethod]
        public void ABurstOfReadingsForOneMaster_ShareOneCertificateLoad()
        {
            var loads = 0;
            ServerCore.ManualCertificateSource = master =>
            {
                System.Threading.Interlocked.Increment(ref loads);
                System.Threading.Thread.Sleep(300);
                return (JArray)Certificate.DeepClone();
            };
            using (var s = Start())
            {
                // a reconnect resending its unsaved readings: all arrive before the first load ends
                for (var i = 1; i <= 20; i++)
                {
                    s.Link.SimulateStringDataReceived(Event("e-" + i, "ManualReading", Reading("r-" + i, 20.0, channel: i)));
                }
                s.WaitForEvents();

                Assert.AreEqual(1, loads, "one database read for the whole burst");
                Assert.AreEqual(1, EventsOf(s.Journal, "CertificateLoaded").Length);
                var readings = EventsOf(s.Journal, "ManualReading");
                Assert.AreEqual(20, readings.Length);
                Assert.IsTrue(readings.All(r => (string)r["data"]["correction"] == "certificate"));
            }
        }

        [TestMethod]
        public void AClosedSessionsManualConfirmation_OpensNoSession()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                var closed = s.Journal.SessionId;
                var lastManual = (long)s.LastReply("EventSaved")["seq"];
                s.Journal.CloseSession("test");
                Assert.IsNull(s.Journal.SessionId);

                s.Send(Event("e-2", "ManualReadingsConfirmed", new JObject { ["session"] = closed, ["upToSeq"] = lastManual }));
                var saved = s.LastReply("EventSaved");
                Assert.AreEqual("e-2", (string)saved["id"]);
                Assert.AreEqual(closed, (string)saved["session"]);
                Assert.IsNull(s.Journal.SessionId, "no session was opened just to hold the confirmation");
                var listed = s.Journal.ListClosedSessions().Single(x => (string)x["session"] == closed);
                Assert.AreEqual(lastManual, (long)listed["manualConfirmedUpTo"]);
            }
        }

        [TestMethod]
        public void ARetryAnsweredFromTheSessionJustClosed_CarriesTheCorrection()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                s.Journal.CloseSession("reports sent", carryLoggers: true);

                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                var retry = s.LastReply("EventSaved");
                Assert.AreEqual("e-1", (string)retry["id"]);
                Assert.AreEqual(19.82, (double)retry["corrected"], 1e-9);
                Assert.AreEqual("certificate", (string)retry["correction"]);
            }
        }

        [TestMethod]
        public void ASessionClosedWhileTheCertificateLoads_GetsTheReadingAndItsCertificateTogether()
        {
            using (var s = Start())
            {
                var first = s.Journal.EnsureSession("test");
                var closedOnce = 0;
                ServerCore.ManualCertificateSource = master =>
                {
                    // a rule closes the session (and opens the next) while the certificate is read
                    if (System.Threading.Interlocked.Exchange(ref closedOnce, 1) == 0) s.Journal.CloseSession("reports sent", carryLoggers: true);
                    _loads++;
                    return (JArray)Certificate.DeepClone();
                };

                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));

                Assert.AreNotEqual(first, s.Journal.SessionId, "the session changed meanwhile");
                Assert.AreEqual(s.Journal.SessionId, (string)s.LastReply("EventSaved")["session"]);
                var certificate = EventsOf(s.Journal, "CertificateLoaded").Single();
                var reading = EventsOf(s.Journal, "ManualReading").Single();
                Assert.IsTrue((long)certificate["seq"] < (long)reading["seq"], "the open session holds the certificate before the reading");
                Assert.AreEqual("certificate", (string)reading["data"]["correction"]);
            }
        }

        [TestMethod]
        public void WorkThatThrows_IsAnsweredRejectedForARetry()
        {
            using (var s = Start())
            {
                ServerCore.RunGuarded(() => throw new InvalidOperationException("disk"), ServerCore.RejectOnError(s.Client, "e-9"));
                var rejected = s.LastReply("EventRejected");
                Assert.AreEqual("e-9", (string)rejected["id"]);
                Assert.AreEqual(true, (bool)rejected["retry"]);
                StringAssert.Contains((string)rejected["error"], "disk");
            }
        }

        [TestMethod]
        public void WithNoCertificateSource_AReadingIsKept_Unavailable()
        {
            ServerCore.ManualCertificateSource = null;
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.0)));
                Assert.AreEqual("unavailable", (string)s.LastReply("EventSaved")["correction"]);
            }
        }

        [TestMethod]
        public void EmptyOrNonNumericValues_AndMissingFields_AreRefused()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", "20.1")));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "value must be a number");
                s.Send(Event("e-2", "ManualReading", Reading("r-2", "")));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "value must be a number");
                s.Send(Event("e-3", "ManualReading", Reading("r-3", JValue.CreateNull())));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "value must be a number");
                s.Send(Event("e-4", "ManualReading", Reading("r-4", 20.0, master: " ")));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "needs master");
                s.Send(Event("e-5", "ManualReading", Reading("r-5", 20.0, channel: 0)));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "channel");

                var noTime = Reading("r-6", 20.0);
                noTime["time"] = "yesterday";
                s.Send(Event("e-6", "ManualReading", noTime));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "time");

                s.Send(Event("e-7", "ManualReadingDeleted", new JObject { ["readingId"] = "r-1" }));
                StringAssert.Contains((string)s.LastReply("EventRejected")["error"], "needs orderDetailsItemId");

                Assert.AreEqual(false, (bool)s.LastReply("EventRejected")["retry"]);
                Assert.IsNull(s.LastReply("EventSaved"));
                Assert.AreEqual(0, EventsOf(s.Journal, "ManualReading").Length);
                Assert.AreEqual(0, _loads, "a refused reading loads no certificate");
            }
        }

        [TestMethod]
        public void AnEditReplacesAReading_ADeleteRemovesIt_AndNothingLeavesTheJournal()
        {
            using (var s = Start())
            {
                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.1)));
                s.Send(Event("e-2", "ManualReading", Reading("r-2", 20.3, channel: 2)));
                s.Send(Event("e-3", "ManualReading", Reading("r-1", 20.2)));
                s.Send(Event("e-4", "ManualReadingDeleted", new JObject { ["readingId"] = "r-2", ["orderDetailsItemId"] = 6231 }));

                var snapshot = JObject.Parse(File.ReadAllText(Path.Combine(_root, s.Journal.SessionId, "session.json")));
                Assert.AreEqual(1, (int)snapshot["manualReadings"], "r-1 edited, r-2 deleted");
                Assert.AreEqual((long)s.LastReply("EventSaved")["seq"], (long)snapshot["lastManualSeq"]);

                Assert.IsTrue(s.Journal.TryGetManualReadingByEvent("e-3", out var edited));
                Assert.AreEqual(20.2, (double)edited["value"]);
                Assert.IsFalse(s.Journal.TryGetManualReadingByEvent("e-1", out _), "the edit replaced the first version");
                Assert.AreEqual(3, EventsOf(s.Journal, "ManualReading").Length, "every version stays in the journal");

                s.Send(Event("e-1", "ManualReading", Reading("r-1", 20.1)));
                var retry = s.LastReply("EventSaved");
                Assert.AreEqual("e-1", (string)retry["id"]);
                Assert.IsNull(retry["corrected"], "a retry of a version replaced since says nothing about the reading");
                Assert.AreEqual(3, EventsOf(s.Journal, "ManualReading").Length, "the retry is not written again");
            }
        }

        [TestMethod]
        public void ManualReadingsConfirmed_CountsForItsOwnSessionOnly_AndNeverGoesDown()
        {
            var state = new SessionState { SessionId = "s-1" };
            state.Apply(5, "ManualReading", Reading("r-1", 20.0));
            state.Apply(6, "ManualReadingsConfirmed", new JObject { ["session"] = "s-0", ["upToSeq"] = 5 });
            Assert.AreEqual(0, state.ManualConfirmedUpTo, "another session's confirmation is not this one's");
            state.Apply(7, "ManualReadingsConfirmed", new JObject { ["session"] = "s-1", ["upToSeq"] = 5 });
            state.Apply(8, "ManualReadingsConfirmed", new JObject { ["session"] = "s-1", ["upToSeq"] = 3 });
            Assert.AreEqual(5, state.ManualConfirmedUpTo);
            Assert.AreEqual(5, state.LastManualSeq);
            Assert.AreEqual(5, (long)state.ToSnapshot()["manualConfirmedUpTo"]);
        }

        [TestMethod]
        public void CorrectManualReading_SortsTheTable_AndIgnoresRowsThatAreNotNumbers()
        {
            var unsorted = new JArray(new JArray(50.0, 0.3), new JArray("x", 1.0), new JArray(0.0, 0.1));
            Assert.AreEqual(19.82, ServerCore.CorrectManualReading(unsorted, 20.0).Value, 1e-9);
            Assert.IsNull(ServerCore.CorrectManualReading(new JArray(new JArray("x", "y")), 20.0));
        }
    }
}
