using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1012 6c (Jira 38973): a session ends when every device with a cycle had its report sent, or after 24 h with no
    /// scan; the loggers go on in the next session; a closed session is served and confirmed until its samples are copied,
    /// and deleted 7 days after it closed once they all are.
    /// </summary>
    [TestClass]
    public class SessionRetentionTests
    {
        private sealed class TestClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(2026, 12, 15, 9, 0, 0, TimeSpan.FromHours(2));
        }

        private string _root;
        private TestClock _clock;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1012-retention-" + Guid.NewGuid().ToString("N"));
            _clock = new TestClock();
        }

        [TestCleanup]
        public void Cleanup()
        {
            try { Directory.Delete(_root, true); } catch { }
        }

        private SessionJournal NewJournal() => new SessionJournal(_root, _clock, _ => 100L * 1024 * 1024 * 1024);

        private static readonly DateTime T0 = new DateTime(2026, 12, 15, 9, 0, 0);

        private static int StartWithLogger(SessionJournal j)
        {
            j.EnsureSession("test");
            int r = j.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
            j.RecordScanConfig(r, new JObject { ["channels"] = new JArray(1, 2), ["interval"] = 30 });
            j.RecordClockOffset(r, -4, T0);
            j.RecordCertificate("31-98", new JArray(new JObject { ["nominal"] = 20, ["correction"] = 0.1 }));
            return r;
        }

        private static void Browser(SessionJournal j, string id, string type, JObject data)
        {
            var result = j.RecordBrowserEvent(id, type, data, out _, out _);
            Assert.AreEqual(SessionJournal.BrowserEventResult.Saved, result, type + " " + id);
        }

        private static JObject Cycle(string uid, long device) =>
            new JObject { ["cycleUid"] = uid, ["orderDetailsItemId"] = device, ["deviceId"] = device.ToString() };

        private static JObject Sent(long device) => new JObject { ["orderDetailsItemId"] = device, ["reportNumber"] = "2603086/" + device };

        /// <summary>A session's events, read while VCT may still have the file open.</summary>
        private List<JObject> EventsOf(string session)
        {
            using (var fs = new FileStream(Path.Combine(_root, session, SessionJournal.EventsFile), FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var reader = new StreamReader(fs))
            {
                return reader.ReadToEnd().Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries)
                    .Select(l => (JObject)SessionJournal.ParseLine(JournalLine.Verify(l))).ToList();
            }
        }

        [TestMethod]
        public void ReportSent_ForEveryDeviceWithACycle_ClosesTheSession_ADeviceWithoutACycleDoesNotCount()
        {
            using (var j = NewJournal())
            {
                StartWithLogger(j);
                var first = j.SessionId;
                Browser(j, "c1", "CycleState", Cycle("u1", 101));
                Browser(j, "c2", "CycleState", Cycle("u2", 101));
                Browser(j, "c3", "CycleState", Cycle("u3", 102));
                Browser(j, "w", "WizardContext", new JObject { ["orderDetailsItemId"] = 103 });

                Browser(j, "s1", "ReportSent", Sent(101));
                Assert.AreEqual(first, j.SessionId, "device 102 has a cycle and no report yet");

                Browser(j, "s2", "ReportSent", Sent(102));
                Assert.IsNotNull(j.SessionId, "the next session opens at once, with the loggers (review of #133)");
                Assert.AreNotEqual(first, j.SessionId, "every device with a cycle was sent; 103 was only opened");

                var closed = EventsOf(first).Last();
                Assert.AreEqual("SessionClosed", (string)closed["type"]);
                Assert.AreEqual("reports sent", (string)closed["data"]["reason"]);
                var snapshot = JObject.Parse(File.ReadAllText(Path.Combine(_root, first, SessionJournal.SnapshotFile)));
                Assert.AreEqual("closed", (string)snapshot["state"]);
                Assert.IsNotNull((string)snapshot["closedAt"]);
            }
        }

        [TestMethod]
        public void ADeletedCycle_NoLongerKeepsItsDevice_AndASessionWithNoCycleIsNotEndedByAReport()
        {
            using (var j = NewJournal())
            {
                StartWithLogger(j);
                var session = j.SessionId;
                Browser(j, "s0", "ReportSent", Sent(101));
                Assert.AreEqual(session, j.SessionId, "no cycle in the session: it ends by the idle rule only");

                Browser(j, "c1", "CycleState", Cycle("u1", 101));
                Browser(j, "c2", "CycleState", Cycle("u2", 102));
                Browser(j, "s1", "ReportSent", Sent(101));
                Assert.AreEqual(session, j.SessionId, "102 still has a cycle");
                Browser(j, "d2", "CycleDeleted", new JObject { ["cycleUid"] = "u2", ["orderDetailsItemId"] = 102 });
                Assert.AreNotEqual(session, j.SessionId, "102's only cycle was deleted: nothing is left to send (review of #133)");
            }
        }

        [TestMethod]
        public void TheNextSession_StartsWithTheLoggersOfTheClosedOne_SoTheirScansGoOn()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Browser(j, "setup", "LoggerSetup", new JObject { ["loggerId"] = "21-337", ["channels"] = "1,2", ["sensors"] = new JArray() });
                j.AppendEvent("ScanStopped", new JObject { ["logger"] = r });
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 20.1, 20.2 }, null));
                Browser(j, "c1", "CycleState", Cycle("u1", 101));
                var first = j.SessionId;
                Browser(j, "s1", "ReportSent", Sent(101));

                var next = j.SessionId;
                Assert.AreNotEqual(first, next, "opened at once with the loggers");
                Assert.AreEqual(r, j.BindLogger("FLUKE,2625A", "Hydra2", "21-337"), "the same logger keeps its number");
                Assert.IsTrue(j.IsJournaled(r, T0.AddSeconds(30)), "a scan of the closed session read back again is still known (review of #133)");
                Assert.IsFalse(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 20.1, 20.2 }, null));
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(60), null, new double?[] { 20.3, 20.4 }, null),
                    "the configuration came with it: the scan is written without a logger init");

                var types = EventsOf(next).Select(e => (string)e["type"]).ToList();
                CollectionAssert.AreEqual(new[] { "SessionStarted", "LoggerBound", "ScanConfig", "ClockOffset", "CertificateLoaded", "LoggerSetup", "ScanStopped" },
                    types.ToArray());
                var config = EventsOf(next).Single(e => (string)e["type"] == "ScanConfig");
                Assert.AreEqual(1, (int)config["data"]["ver"], "renumbered from 1, so the next config cannot take a number already used");
                Assert.IsTrue((bool)config["data"]["carried"]);
                var clock = EventsOf(next).Single(e => (string)e["type"] == "ClockOffset");
                Assert.AreEqual(-4.0, (double)clock["data"]["offsetSec"]);
                Assert.IsTrue((bool)clock["data"]["newEpoch"]);

                Assert.IsTrue(j.TryGetLoggerSetup("FLUKE,2625A", out var mabaId, out var setup, out var removed));
                Assert.AreEqual("21-337", mabaId);
                Assert.IsNotNull(setup, "the setup a restart restores came along");
                Assert.IsFalse(removed);
            }
        }

        [TestMethod]
        public void CloseIfIdle_ClosesAfter24HoursWithoutAScan_AScanStartsTheClockAgain()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                _clock.Now = _clock.Now.AddHours(23);
                Assert.IsTrue(j.RecordScan(r, T0.AddHours(23), null, new double?[] { 1, 2 }, null));
                _clock.Now = _clock.Now.AddHours(23);
                Assert.IsFalse(j.CloseIfIdle(), "23 h since the last scan");
                Assert.IsNotNull(j.SessionId);

                _clock.Now = _clock.Now.AddHours(1);
                var session = j.SessionId;
                Assert.IsTrue(j.CloseIfIdle());
                Assert.AreNotEqual(session, j.SessionId);
                Assert.AreEqual("idle", (string)EventsOf(session).Last()["data"]["reason"]);
                _clock.Now = _clock.Now.AddDays(3);
                Assert.IsFalse(j.CloseIfIdle(), "the new session has no scan: closing it would only open another empty one");
            }
        }

        [TestMethod]
        public void ANewCycleAfterTheReport_MeansTheDeviceIsNotSent_AndARetriedReportSentIsAnsweredFromTheClosedSession()
        {
            using (var j = NewJournal())
            {
                StartWithLogger(j);
                var first = j.SessionId;
                Browser(j, "c1", "CycleState", Cycle("u1", 101));
                Browser(j, "c2", "CycleState", Cycle("u2", 102));
                Browser(j, "s1", "ReportSent", Sent(101));
                Browser(j, "c1b", "CycleState", Cycle("u1", 101)); // the same cycle again: still sent
                Browser(j, "c3", "CycleState", Cycle("u3", 101));  // calibrated again
                Browser(j, "s2", "ReportSent", Sent(102));
                Assert.AreEqual(first, j.SessionId, "101 has a cycle after its report");

                Browser(j, "s3", "ReportSent", Sent(101));
                Assert.AreNotEqual(first, j.SessionId);

                var result = j.RecordBrowserEvent("s3", "ReportSent", Sent(101), out var seq, out var session);
                Assert.AreEqual(SessionJournal.BrowserEventResult.AlreadySaved, result, "the answer was lost; the retry is not saved again");
                Assert.AreEqual(first, session);
                Assert.IsTrue(seq > 0);
            }
        }

        [TestMethod]
        public void EveryLoggerRemoved_IsCarriedAsSetUp_NotAsNeverSetUp()
        {
            using (var j = NewJournal())
            {
                StartWithLogger(j);
                Browser(j, "setup", "LoggerSetup", new JObject { ["loggerId"] = "21-337", ["channels"] = "1,2", ["sensors"] = new JArray() });
                Browser(j, "gone", "LoggerRemoved", new JObject { ["loggerId"] = "21-337" });
                Browser(j, "c1", "CycleState", Cycle("u1", 101));
                Browser(j, "s1", "ReportSent", Sent(101));

                var setup = j.GetSetup(out _, out var hasSetup);
                Assert.AreEqual(0, setup.Count);
                Assert.IsTrue(hasSetup, "the page must not fall back to its own copy and bring the removed logger back");
            }
        }

        [TestMethod]
        public void AClosedSession_WhoseSnapshotWasNotWritten_IsRebuiltFromItsEvents()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2 }, null));
                var session = j.SessionId;
                j.CloseSession("test");
                File.WriteAllText(Path.Combine(_root, session, SessionJournal.SnapshotFile), "{\"state\":\"open\"}");

                var listed = j.ListClosedSessions().Single();
                Assert.AreEqual(session, (string)listed["session"]);
                Assert.IsNotNull((string)listed["closedAt"], "taken from the SessionClosed event");
                Assert.IsTrue((long)listed["lastSampleSeq"] > 0);
            }
        }

        [TestMethod]
        public void ASession_RecordsItsDatabase_AndOneResumedOnTheOtherDatabaseIsClosed()
        {
            // MBA-1012 6c-2: a session's samples are copied only to the database it began on
            string first;
            using (var j = NewJournal())
            {
                j.DatabaseTarget = StationDatabase.Prod;
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2 }, null));
                first = j.SessionId;
                Assert.AreEqual(StationDatabase.Prod, j.DatabaseOf(first));
            }

            // the station is switched to STAGE and restarts
            using (var j = NewJournal())
            {
                j.DatabaseTarget = StationDatabase.Stage;
                Assert.IsNull(j.OpenLatest(), "the PROD session is not continued on STAGE");
                var listed = j.ListClosedSessions().Single();
                Assert.AreEqual(first, (string)listed["session"]);
                Assert.AreEqual(StationDatabase.Prod, (string)listed["db"]);
                Assert.AreEqual("database changed to STAGE", (string)listed["closeReason"]);
                Assert.AreEqual(StationDatabase.Prod, j.DatabaseOf(first));

                _clock.Now = _clock.Now.AddSeconds(5);
                var next = j.EnsureSession("scan");
                Assert.AreEqual(StationDatabase.Stage, j.DatabaseOf(next));
            }

            // the same database again: the open session goes on
            using (var j = NewJournal())
            {
                j.DatabaseTarget = StationDatabase.Stage;
                Assert.IsNotNull(j.OpenLatest());
            }
        }

        [TestMethod]
        public void ASessionBegunBefore6c2_IsNotContinuedOnceTheDatabaseIsKnown()
        {
            // review of #135: a session with no database recorded would mix the scans of two databases
            string old;
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j); // no DatabaseTarget: as before 6c-2
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2 }, null));
                old = j.SessionId;
                Assert.IsNull(j.DatabaseOf(old));
            }
            using (var j = NewJournal())
            {
                j.DatabaseTarget = StationDatabase.Stage;
                Assert.IsNull(j.OpenLatest());
                var listed = j.ListClosedSessions().Single();
                Assert.AreEqual(old, (string)listed["session"]);
                StringAssert.StartsWith((string)listed["closeReason"], "database not recorded");
            }
            using (var j = NewJournal())
            {
                // and a station whose database is not known goes on as before
                Assert.IsNull(j.OpenLatest(), "already closed");
            }
        }

        [TestMethod]
        public void StationDatabase_NamesTheTarget_AndSwitchesOnlyATestBuildToStage()
        {
            Assert.AreEqual(StationDatabase.Prod, StationDatabase.TargetOf("Server=x;Database=CalibratorProd;User Id=u;Password=p;"));
            Assert.AreEqual(StationDatabase.Stage, StationDatabase.TargetOf("Server=x;Initial Catalog=Calibrator;User Id=u;Password=p;"));
            Assert.IsNull(StationDatabase.TargetOf(null));
            Assert.IsNull(StationDatabase.TargetOf("Server=x;"));

            const string prod = "Server=x;Database=CalibratorProd;";
            const string stage = "Server=x;Database=Calibrator;";
            Func<string, string> asksStage = name => name == StationDatabase.TargetVariable ? "stage" : null;

            var production = new System.Configuration.ConnectionStringSettingsCollection
            {
                new System.Configuration.ConnectionStringSettings(StationDatabase.MainName, prod),
            };
            StringAssert.Contains(StationDatabase.Apply(production, asksStage), "ERROR");
            Assert.AreEqual(prod, production[StationDatabase.MainName].ConnectionString, "a production build stays on PROD");

            var test = new System.Configuration.ConnectionStringSettingsCollection
            {
                new System.Configuration.ConnectionStringSettings(StationDatabase.MainName, prod),
                new System.Configuration.ConnectionStringSettings(StationDatabase.StageName, stage),
            };
            StringAssert.Contains(StationDatabase.Apply(test, _ => null), "PROD (as built)");
            Assert.AreEqual(prod, test[StationDatabase.MainName].ConnectionString, "no target asked: as built");
            StringAssert.Contains(StationDatabase.Apply(test, asksStage), "STAGE");
            Assert.AreEqual(stage, test[StationDatabase.MainName].ConnectionString);
            Assert.IsFalse(StationDatabase.Apply(test, asksStage).Contains("Server="), "never logs a connection string");
        }

        [TestMethod]
        public void AClosedSession_IsListed_ServedAndConfirmed_NeverLowered()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                for (int i = 1; i <= 3; i++) Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30 * i), null, new double?[] { i, i }, null));
                var session = j.SessionId;
                Browser(j, "conf", "SamplesConfirmed", new JObject { ["session"] = session, ["upToSeq"] = 7 });
                j.CloseSession("test");

                var listed = j.ListClosedSessions().Single();
                Assert.AreEqual(session, (string)listed["session"]);
                long last = (long)listed["lastSampleSeq"];
                Assert.IsTrue(last > 7);
                Assert.AreEqual(7, (long)listed["confirmedUpTo"], "what the open session confirmed went into its snapshot");

                var rows = j.ReadClosedSessionSamples(session, 0, 100, 1 << 20, out var more, out var lastSeq, out var damaged);
                Assert.AreEqual(3, rows.Count);
                Assert.IsFalse(more);
                Assert.AreEqual(last, lastSeq);
                Assert.AreEqual(0, damaged);
                Assert.IsNotNull(j.ReadClosedSessionEvents(session));

                Assert.IsTrue(j.ConfirmSamples(session, last));
                Assert.IsTrue(j.ConfirmSamples(session, 2), "an older confirmation is answered");
                Assert.AreEqual(last, (long)j.ListClosedSessions().Single()["confirmedUpTo"], "and never lowers it");
                Assert.IsFalse(j.ConfirmSamples("2020-01-01T00-00-00", 5), "no such session");
                Assert.AreEqual(0, j.ReadClosedSessionSamples("..\\x", 0, 10, 1000, out _, out _, out _).Count);
            }
        }

        [TestMethod]
        public void AConfirmationEvent_NamingASessionClosedSince_IsKeptInThatSession()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2 }, null));
                var old = j.SessionId;
                j.CloseSession("test", carryLoggers: true);
                j.EnsureSession("scan");

                Browser(j, "late", "SamplesConfirmed", new JObject { ["session"] = old, ["upToSeq"] = 99 });
                Assert.AreEqual(99, (long)j.ListClosedSessions().Single(s => (string)s["session"] == old)["confirmedUpTo"]);
            }
        }

        [TestMethod]
        public void DeleteRetiredSessions_OnlyOnceEverySampleIsConfirmed_And7DaysAfterItClosed()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2 }, null));
                var session = j.SessionId;
                long last = j.LastSeq;
                j.CloseSession("test");

                _clock.Now = _clock.Now.AddDays(8);
                Assert.AreEqual(0, j.DeleteRetiredSessions().Count, "not every sample is confirmed");

                Assert.IsTrue(j.ConfirmSamples(session, last));
                _clock.Now = _clock.Now.AddDays(-2);
                Assert.AreEqual(0, j.DeleteRetiredSessions().Count, "closed only 6 days ago");

                _clock.Now = _clock.Now.AddDays(2);
                CollectionAssert.AreEqual(new[] { session }, j.DeleteRetiredSessions().ToArray());
                Assert.IsFalse(Directory.Exists(Path.Combine(_root, session)));
            }
        }

        [TestMethod]
        public void TheOpenSession_IsNeverListedServedOrDeletedAsClosed()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2 }, null));
                Assert.AreEqual(0, j.ListClosedSessions().Count);
                Assert.IsNull(j.ReadClosedSessionEvents(j.SessionId));
                _clock.Now = _clock.Now.AddDays(30);
                Assert.AreEqual(0, j.DeleteRetiredSessions().Count);
            }
        }
    }
}
