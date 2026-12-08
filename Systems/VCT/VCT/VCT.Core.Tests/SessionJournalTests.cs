using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>MBA-1012 PR 2: the station session journal - format, durability, recovery, duplicates.</summary>
    [TestClass]
    public class SessionJournalTests
    {
        private sealed class TestClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(2026, 12, 8, 9, 14, 3, TimeSpan.FromHours(2));
        }

        private string _root;
        private TestClock _clock;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1012-journal-" + Guid.NewGuid().ToString("N"));
            _clock = new TestClock();
        }

        [TestCleanup]
        public void Cleanup()
        {
            try { Directory.Delete(_root, true); } catch { }
        }

        private SessionJournal NewJournal(Func<string, long?> freeBytes = null)
        {
            return new SessionJournal(_root, _clock, freeBytes ?? (_ => 100L * 1024 * 1024 * 1024));
        }

        private static readonly DateTime T0 = new DateTime(2026, 12, 8, 9, 14, 0);

        /// <summary>A session with one logger, one config of three channels, and a clock offset.</summary>
        private static int StartWithLogger(SessionJournal j)
        {
            j.EnsureSession("test");
            int r = j.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
            j.RecordScanConfig(r, new JObject { ["channels"] = new JArray(1, 2, 3), ["interval"] = 30 });
            j.RecordClockOffset(r, -4, T0);
            return r;
        }

        private string SessionDir(SessionJournal j) => Path.Combine(_root, j.SessionId);

        /// <summary>Reads a journal file while VCT still has it open for writing, as the web app will.</summary>
        private static string[] ReadShared(string path)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var reader = new StreamReader(fs, Encoding.UTF8))
            {
                return reader.ReadToEnd().Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries).ToArray();
            }
        }

        private static long SeqOf(string line)
        {
            var token = SessionJournal.ParseLine(JournalLine.Verify(line));
            return token is JArray array ? (long)array[0] : (long)token["seq"];
        }

        [TestMethod]
        public void Lines_AreChecksummed_AndShareOneSeq()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0, null, new double?[] { 21.5, null, 22.25 }, new Dictionary<int, string> { [2] = "D" }));
                j.AppendEvent("ScanStarted", new JObject { ["logger"] = r });

                var dir = SessionDir(j);
                var samples = ReadShared(Path.Combine(dir, "samples.jsonl"));
                var events = ReadShared(Path.Combine(dir, "events.jsonl"));

                Assert.AreEqual(1, samples.Length);
                Assert.AreEqual(5, events.Length, "SessionStarted, LoggerBound, ScanConfig, ClockOffset, ScanStarted");
                Assert.IsTrue(samples.Concat(events).All(l => JournalLine.Verify(l) != null));

                var sample = (JArray)SessionJournal.ParseLine(JournalLine.Verify(samples[0]));
                Assert.AreEqual(5L, (long)sample[0], "seq 5: after four events");
                Assert.AreEqual(4L, (long)sample[2], "epoch = the ClockOffset's seq");
                Assert.AreEqual("2026-12-08T09:14:00", (string)sample[3]);
                Assert.AreEqual(JTokenType.Null, sample[4].Type, "no pcTime when the logger has its own clock");
                Assert.AreEqual(1, (int)sample[5]);
                Assert.AreEqual("[21.5,null,22.25]", sample[6].ToString(Newtonsoft.Json.Formatting.None));
                Assert.AreEqual("D", (string)sample[7]["2"]);

                Assert.AreEqual(6L, j.LastSeq);
                CollectionAssert.AreEqual(new long[] { 1, 2, 3, 4, 5, 6 },
                    j.ReadSince(0).Select(SeqOf).ToArray());
            }
        }

        [TestMethod]
        public void Scan_WithoutLoggerClock_WritesPcTime()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                int r = j.BindLogger("GWInstek,DAQ-9600,GEY150853", "Daq9600", null);
                j.RecordScanConfig(r, new JObject { ["channels"] = new JArray(101) });
                Assert.IsTrue(j.RecordScan(r, null, T0, new double?[] { 20.1 }, null));
                Assert.IsTrue(j.RecordScan(r, null, T0, new double?[] { 20.1 }, null), "no logger time: never treated as a duplicate");

                var line = (JArray)SessionJournal.ParseLine(JournalLine.Verify(ReadShared(Path.Combine(SessionDir(j), "samples.jsonl"))[0]));
                Assert.AreEqual(JTokenType.Null, line[3].Type);
                Assert.AreEqual("2026-12-08T09:14:00", (string)line[4]);
                Assert.AreEqual(0L, (long)line[2], "no ClockOffset yet: epoch 0");
            }
        }

        [TestMethod]
        public void Scan_NotNewerInTheSameEpoch_IsADuplicate_ButANewEpochStartsOver()
        {
            using (var j = NewJournal())
            {
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null));
                Assert.IsFalse(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null), "same scan twice");
                Assert.IsFalse(j.RecordScan(r, T0, null, new double?[] { 1, 2, 3 }, null), "older scan");

                // The next init re-set the logger clock 40 s back: its new scans are older in logger time.
                j.RecordClockOffset(r, 0, T0.AddMinutes(1));
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(5), null, new double?[] { 1, 2, 3 }, null));
            }
        }

        [TestMethod]
        public void Scan_WithoutAConfig_IsNotWritten()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                int r = j.BindLogger("FLUKE,2625A", "Hydra2", null);
                Assert.IsFalse(j.RecordScan(r, T0, null, new double?[] { 1 }, null));
                Assert.IsFalse(j.RecordScan(-1, T0, null, new double?[] { 1 }, null));
            }
        }

        [TestMethod]
        public void ScanConfig_SameConfigKeepsItsVersion_AChangeAddsOne()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                int r = j.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
                var a = new JObject { ["channels"] = new JArray(1, 2) };
                Assert.AreEqual(1, j.RecordScanConfig(r, a));
                Assert.AreEqual(1, j.RecordScanConfig(r, (JObject)a.DeepClone()));
                Assert.AreEqual(2, j.RecordScanConfig(r, new JObject { ["channels"] = new JArray(1, 2, 14) }));
            }
        }

        [TestMethod]
        public void BindLogger_SameSerialSameRef_MabaIdLearntLater_IsWritten()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                Assert.AreEqual(0, j.BindLogger("FLUKE,2625A", "Hydra2", null));
                Assert.AreEqual(1, j.BindLogger("GWInstek,DAQ-9600,X", "Daq9600", null));
                long before = j.LastSeq;
                Assert.AreEqual(0, j.BindLogger("FLUKE,2625A", "Hydra2", null));
                Assert.AreEqual(before, j.LastSeq, "nothing new to say");
                Assert.AreEqual(0, j.BindLogger("FLUKE,2625A", "Hydra2", "21-337"));
                Assert.AreEqual(before + 1, j.LastSeq);

                var snapshot = JObject.Parse(File.ReadAllText(Path.Combine(SessionDir(j), "session.json")));
                Assert.AreEqual("21-337", (string)snapshot["loggers"][0]["mabaId"]);
            }
        }

        [TestMethod]
        public void Certificate_RecordedOnlyWhenItChanges()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("test");
                var cert = JArray.Parse("[[0,0.1,100],[100,0.2,200]]");
                j.RecordCertificate("31-98", cert);
                long after = j.LastSeq;
                j.RecordCertificate("31-98", cert.DeepClone());
                Assert.AreEqual(after, j.LastSeq);
                j.RecordCertificate("31-98", JArray.Parse("[[0,0.15,100]]"));
                Assert.AreEqual(after + 1, j.LastSeq);
            }
        }

        [TestMethod]
        public void Reopen_ContinuesTheSameSession_AndItsSeq_AndItsDuplicateCheck()
        {
            string id;
            int r;
            using (var j = NewJournal())
            {
                r = StartWithLogger(j);
                j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null);
                id = j.SessionId;
            }

            using (var j = NewJournal())
            {
                Assert.AreEqual(id, j.OpenLatest());
                Assert.AreEqual(5L, j.LastSeq);
                Assert.IsFalse(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null), "the scan before the restart is still known");
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(60), null, new double?[] { 1, 2, 3 }, null));
                Assert.AreEqual(6L, j.LastSeq);
                Assert.AreEqual(1, j.RecordScanConfig(r, new JObject { ["channels"] = new JArray(1, 2, 3), ["interval"] = 30 }), "config rebuilt from events");
            }
        }

        [TestMethod]
        public void TornLastLine_IsCutOff_AndTheNextLineStartsClean()
        {
            int r;
            string samplesPath;
            using (var j = NewJournal())
            {
                r = StartWithLogger(j);
                j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null);
                samplesPath = Path.Combine(SessionDir(j), "samples.jsonl");
            }

            // What a power cut in the middle of a write leaves.
            File.AppendAllText(samplesPath, "[6,0,4,\"2026-12-08T09:15:00\",nu");
            long tornLength = new FileInfo(samplesPath).Length;

            using (var j = NewJournal())
            {
                j.OpenLatest();
                Assert.IsTrue(new FileInfo(samplesPath).Length < tornLength, "torn tail removed");
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(60), null, new double?[] { 1, 2, 3 }, null));
            }

            var lines = ReadShared(samplesPath);
            Assert.AreEqual(2, lines.Length);
            Assert.IsTrue(lines.All(l => JournalLine.Verify(l) != null));
        }

        [TestMethod]
        public void DamagedLineInTheMiddle_IsSkipped_TheRestIsKept()
        {
            string dir;
            int r;
            using (var j = NewJournal())
            {
                r = StartWithLogger(j);
                for (int i = 1; i <= 3; i++)
                {
                    j.RecordScan(r, T0.AddSeconds(30 * i), null, new double?[] { i, i, i }, null);
                }
                dir = SessionDir(j);
            }

            var path = Path.Combine(dir, "samples.jsonl");
            var lines = ReadShared(path);
            lines[1] = lines[1].Replace("[2.0,2.0,2.0]", "[9.0,9.0,9.0]");
            File.WriteAllText(path, string.Join("\n", lines) + "\n");

            using (var j = NewJournal())
            {
                j.OpenLatest();
                var read = j.ReadSince(0).Where(l => l.StartsWith("[")).ToList();
                Assert.AreEqual(2, read.Count, "the altered line fails its checksum");
                Assert.IsFalse(read.Any(l => l.Contains("[9.0,9.0,9.0]")));
            }
        }

        [TestMethod]
        public void Snapshot_IsRebuiltFromEvents_WhenItIsMissing()
        {
            string dir;
            using (var j = NewJournal())
            {
                StartWithLogger(j);
                dir = SessionDir(j);
            }
            File.Delete(Path.Combine(dir, "session.json"));

            using (var j = NewJournal())
            {
                j.OpenLatest();
            }

            var snapshot = JObject.Parse(File.ReadAllText(Path.Combine(dir, "session.json")));
            Assert.AreEqual("open", (string)snapshot["state"]);
            Assert.AreEqual(1, (int)snapshot["loggers"][0]["configVer"]);
            Assert.AreEqual(4L, (long)snapshot["loggers"][0]["epoch"]);
            Assert.AreEqual(-4.0, (double)snapshot["loggers"][0]["offsetSec"]);
        }

        [TestMethod]
        public void ClosedSession_IsNotReopened_ANewOneStarts()
        {
            string first;
            using (var j = NewJournal())
            {
                first = j.EnsureSession("test");
                j.CloseSession("report sent");
                Assert.IsNull(j.SessionId);
            }

            using (var j = NewJournal())
            {
                Assert.IsNull(j.OpenLatest());
                _clock.Now = _clock.Now.AddMinutes(1);
                var second = j.EnsureSession("next");
                Assert.AreNotEqual(first, second);
                Assert.AreEqual(1L, j.LastSeq, "a new session starts its own seq");
            }

            var closed = JObject.Parse(File.ReadAllText(Path.Combine(_root, first, "session.json")));
            Assert.AreEqual("closed", (string)closed["state"]);
        }

        [TestMethod]
        public void TwoSessionsInTheSameSecond_GetDifferentFolders()
        {
            using (var j = NewJournal())
            {
                var a = j.EnsureSession("a");
                j.CloseSession("x");
                var b = j.EnsureSession("b");
                Assert.AreNotEqual(a, b);
                Assert.IsTrue(b.EndsWith("-2"));
            }
        }

        [TestMethod]
        public void Appended_IsRaisedAfterTheLineIsWritten()
        {
            using (var j = NewJournal())
            {
                var seen = new List<JournalAppendedEventArgs>();
                j.Appended += (s, e) =>
                {
                    CollectionAssert.Contains(ReadShared(Path.Combine(_root, e.SessionId, e.IsSample ? "samples.jsonl" : "events.jsonl")), e.Line);
                    seen.Add(e);
                };
                int r = StartWithLogger(j);
                j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null);

                Assert.AreEqual(5, seen.Count);
                Assert.IsTrue(seen.Last().IsSample);
                Assert.AreEqual(5L, seen.Last().Seq);
            }
        }

        [TestMethod]
        public void AThrowingListener_DoesNotStopTheJournal()
        {
            using (var j = NewJournal())
            {
                j.Appended += (s, e) => throw new InvalidOperationException("listener");
                int r = StartWithLogger(j);
                Assert.IsTrue(j.RecordScan(r, T0.AddSeconds(30), null, new double?[] { 1, 2, 3 }, null));
            }
        }

        [TestMethod]
        public void LowDiskSpace_IsReported_NotMoreThanEvery30Minutes()
        {
            var problems = new List<string>();
            using (var j = NewJournal(_ => 200L * 1024 * 1024))
            {
                j.StorageProblem += (kind, message) => problems.Add(kind + ": " + message);
                int r = StartWithLogger(j);
                for (int i = 1; i <= 5; i++)
                {
                    _clock.Now = _clock.Now.AddMinutes(2);
                    j.RecordScan(r, T0.AddSeconds(30 * i), null, new double?[] { 1, 2, 3 }, null);
                }
                Assert.AreEqual(1, problems.Count);
                StringAssert.StartsWith(problems[0], "space: The station disk is nearly full (0.2 GB free)");

                _clock.Now = _clock.Now.AddMinutes(31);
                j.RecordScan(r, T0.AddSeconds(600), null, new double?[] { 1, 2, 3 }, null);
                Assert.AreEqual(2, problems.Count);
            }
        }

        [TestMethod]
        public void RootThatIsALink_IsRefused()
        {
            var target = _root + "-target";
            Directory.CreateDirectory(target);
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_root));
                var mk = Process.Start(new ProcessStartInfo("cmd.exe", "/c mklink /J \"" + _root + "\" \"" + target + "\"")
                {
                    CreateNoWindow = true,
                    UseShellExecute = false,
                });
                mk.WaitForExit();
                Assert.AreEqual(0, mk.ExitCode, "could not create a junction for the test");

                var problems = new List<string>();
                using (var j = NewJournal())
                {
                    j.StorageProblem += (kind, message) => problems.Add(message);
                    Assert.IsNull(j.EnsureSession("test"));
                }
                Assert.AreEqual(0, Directory.GetDirectories(target).Length, "nothing written through the link");
                Assert.AreEqual(1, problems.Count);
                StringAssert.Contains(problems[0], "is a link");
            }
            finally
            {
                try { Directory.Delete(_root); } catch { }
                try { Directory.Delete(target, true); } catch { }
            }
        }

        [TestMethod]
        public void JournalLine_RejectsAnyChange()
        {
            var sealedArray = JournalLine.SealArray("[1,0,0,null,null,1,[21.5],{}");
            Assert.AreEqual("[1,0,0,null,null,1,[21.5],{}]", JournalLine.Verify(sealedArray));
            Assert.IsNull(JournalLine.Verify(sealedArray.Replace("21.5", "21.6")));
            Assert.IsNull(JournalLine.Verify(sealedArray.Substring(0, sealedArray.Length - 3)));

            var sealedObject = JournalLine.SealObject("{\"seq\":1,\"type\":\"X\",\"data\":{\"r\":\"תנור\"}");
            Assert.AreEqual("{\"seq\":1,\"type\":\"X\",\"data\":{\"r\":\"תנור\"}}", JournalLine.Verify(sealedObject));
            Assert.IsNull(JournalLine.Verify(sealedObject.Replace("X", "Y")));
            Assert.IsNull(JournalLine.Verify(""));
            Assert.IsNull(JournalLine.Verify("garbage"));
        }

        [TestMethod]
        public void OpenLatest_FilesCannotBeOpenedForWriting_ReportsAndLeavesNoSessionOpen()
        {
            string dir;
            using (var first = NewJournal())
            {
                StartWithLogger(first);
                dir = Path.Combine(_root, first.SessionId);
            }

            var problems = new List<string>();
            using (var j = NewJournal())
            {
                j.StorageProblem += (kind, message) => problems.Add(kind);

                // Another process holds the file for reading and refuses writers.
                using (new FileStream(Path.Combine(dir, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    string id = null;
                    try
                    {
                        id = j.OpenLatest();
                    }
                    catch (Exception ex)
                    {
                        Assert.Fail("OpenLatest threw " + ex.GetType().Name + ": " + ex.Message);
                    }

                    Assert.IsNull(id);
                    Assert.IsNull(j.SessionId, "no half-open session");
                    Assert.AreEqual(-1, j.BindLogger("FLUKE,2625A", "Hydra2", null));
                    Assert.AreEqual(1, problems.Count);

                    // Scans keep arriving: no new session is started in place of the unclosed one,
                    // and no attempt is made on every scan.
                    Assert.IsNull(j.EnsureSession("scan"));
                    _clock.Now += TimeSpan.FromSeconds(31);
                    Assert.IsNull(j.EnsureSession("scan"));
                    Assert.AreEqual(1, Directory.GetDirectories(_root).Length, "no extra session folders");
                }

                Assert.IsFalse(problems.Contains("abandoned"), "a lock is waited out, not given up at once");

                // The lock is gone: after the back-off the same session continues.
                _clock.Now += TimeSpan.FromSeconds(31);
                Assert.AreEqual(Path.GetFileName(dir), j.EnsureSession("scan"));
                Assert.AreEqual(1, Directory.GetDirectories(_root).Length);
            }
        }

        [TestMethod]
        public void OpenLatest_NewestFolderHasALastingFault_IsGivenUpAndANewSessionStarts()
        {
            // A line whose checksum holds but whose shape is not a session event's.
            var bad = Path.Combine(_root, "2026-12-08T09-00-00");
            Directory.CreateDirectory(bad);
            File.WriteAllText(Path.Combine(bad, "events.jsonl"), JournalLine.SealObject("{\"seq\":\"not a number\"") + "\n");

            var problems = new List<string>();
            using (var j = NewJournal())
            {
                j.StorageProblem += (kind, message) => problems.Add(kind);

                Assert.IsNull(j.OpenLatest());
                Assert.IsTrue(problems.Contains("abandoned"));

                var id = j.EnsureSession("scan");
                Assert.IsNotNull(id, "the run is journaled in a new session at once");
                Assert.AreNotEqual(Path.GetFileName(bad), id);
                Assert.IsTrue(File.Exists(Path.Combine(bad, "events.jsonl")), "the old folder is left as it is");
            }
        }

        [TestMethod]
        public void EnsureSession_UnclosedSessionStaysLocked_IsGivenUpAfterTheLastAttempt()
        {
            string dir;
            using (var first = NewJournal())
            {
                StartWithLogger(first);
                dir = Path.Combine(_root, first.SessionId);
            }

            using (new FileStream(Path.Combine(dir, "samples.jsonl"), FileMode.Open, FileAccess.Read, FileShare.Read))
            using (var j = NewJournal())
            {
                Assert.IsNull(j.OpenLatest());
                string id = null;
                for (int attempt = 2; attempt <= SessionJournal.MaxResumeAttempts && id == null; attempt++)
                {
                    _clock.Now += TimeSpan.FromSeconds(31);
                    id = j.EnsureSession("scan");
                }

                Assert.IsNotNull(id, "after the last attempt a new session starts");
                Assert.AreNotEqual(Path.GetFileName(dir), id);
                Assert.AreEqual(2, Directory.GetDirectories(_root).Length);
            }
        }
    }
}
