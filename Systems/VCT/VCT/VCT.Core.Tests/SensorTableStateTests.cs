using System;
using System.IO;
using System.Linq;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1094: the sensors table's rows typed on a station are journaled as SensorTableState (one device's rows as
    /// they stand). They exist only in the journal until the browsers deliver them to the database and journal
    /// SensorTablesConfirmed, so a closed session is not deleted before that.
    /// </summary>
    [TestClass]
    public class SensorTableStateTests
    {
        private sealed class TestClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(2026, 12, 17, 9, 0, 0, TimeSpan.FromHours(2));
        }

        private string _root;
        private TestClock _clock;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1094-sensors-" + Guid.NewGuid().ToString("N"));
            _clock = new TestClock();
        }

        [TestCleanup]
        public void Cleanup()
        {
            try { Directory.Delete(_root, true); } catch { }
        }

        private SessionJournal NewJournal() => new SessionJournal(_root, _clock, _ => 100L * 1024 * 1024 * 1024);

        private static JObject State(long device) => new JObject
        {
            ["orderDetailsItemId"] = device,
            ["rows"] = new JArray(new JObject { ["clientRowId"] = "a", ["measuredValue"] = 20.1 }),
        };

        private static long Browser(SessionJournal j, string id, string type, JObject data)
        {
            var result = j.RecordBrowserEvent(id, type, data, out var seq, out _);
            Assert.AreEqual(SessionJournal.BrowserEventResult.Saved, result, type + " " + id);
            return seq;
        }

        [TestMethod]
        public void SensorTablesConfirmed_CountsForItsOwnSessionOnly_AndNeverGoesDown()
        {
            var state = new SessionState { SessionId = "s-1" };
            state.Apply(5, "SensorTableState", State(6231));
            state.Apply(6, "SensorTablesConfirmed", new JObject { ["session"] = "s-0", ["upToSeq"] = 5 });
            Assert.AreEqual(0, state.SensorTablesConfirmedUpTo, "another session's confirmation is not this one's");
            state.Apply(7, "SensorTablesConfirmed", new JObject { ["session"] = "s-1", ["upToSeq"] = 5 });
            state.Apply(8, "SensorTablesConfirmed", new JObject { ["session"] = "s-1", ["upToSeq"] = 3 });
            Assert.AreEqual(5, state.SensorTablesConfirmedUpTo);
            Assert.AreEqual(5, state.LastSensorTableSeq);
            var snapshot = state.ToSnapshot();
            Assert.AreEqual(5, (long)snapshot["lastSensorTableSeq"]);
            Assert.AreEqual(5, (long)snapshot["sensorTablesConfirmedUpTo"]);
        }

        [TestMethod]
        public void AClosedSession_IsKeptUntilItsSensorTableStatesAreDelivered()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                var session = j.SessionId;
                var last = Browser(j, "e-1", "SensorTableState", State(6231));
                j.CloseSession("test");

                var listed = j.ListClosedSessions().Single(x => (string)x["session"] == session);
                Assert.AreEqual(last, (long)listed["lastSensorTableSeq"]);
                Assert.AreEqual(0, (long)listed["sensorTablesConfirmedUpTo"]);

                _clock.Now = _clock.Now.AddDays(8);
                Assert.AreEqual(0, j.DeleteRetiredSessions().Count, "its typed rows are not in the database yet");

                Assert.AreEqual(SessionJournal.ClosedConfirmResult.Written, j.ConfirmClosedSensorTables(session, last));
                listed = j.ListClosedSessions().Single(x => (string)x["session"] == session);
                Assert.AreEqual(last, (long)listed["sensorTablesConfirmedUpTo"], "kept in the closed session's confirmed.json");
                Assert.AreEqual(0, (long)listed["manualConfirmedUpTo"], "the manual readings' own confirmation is left as it was");

                CollectionAssert.AreEqual(new[] { session }, j.DeleteRetiredSessions().ToArray());
            }
        }

        [TestMethod]
        public void AClosedSessionsConfirmation_ThroughAnEvent_IsWrittenToItsFolder()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                var closed = j.SessionId;
                var last = Browser(j, "e-1", "SensorTableState", State(6231));
                j.CloseSession("test");
                j.EnsureSession("test");

                Browser(j, "e-2", "SensorTablesConfirmed", new JObject { ["session"] = closed, ["upToSeq"] = last });
                var listed = j.ListClosedSessions().Single(x => (string)x["session"] == closed);
                Assert.AreEqual(last, (long)listed["sensorTablesConfirmedUpTo"]);
            }
        }

        [TestMethod]
        public void TheOpenSession_IsNotAClosedOne_ForTheConfirmation()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                Assert.AreEqual(SessionJournal.ClosedConfirmResult.NotClosed, j.ConfirmClosedSensorTables(j.SessionId, 1));
                Assert.AreEqual(SessionJournal.ClosedConfirmResult.NotClosed, j.ConfirmClosedSensorTables("no-such", 1));
            }
        }

        [TestMethod]
        public void ASessionFromBeforeThis_HasNothingToDeliver()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                var session = j.SessionId;
                j.CloseSession("test");
                var listed = j.ListClosedSessions().Single(x => (string)x["session"] == session);
                Assert.AreEqual(0, (long)listed["lastSensorTableSeq"]);
                Assert.AreEqual(0, (long)listed["sensorTablesConfirmedUpTo"]);
            }
        }
    }
}
