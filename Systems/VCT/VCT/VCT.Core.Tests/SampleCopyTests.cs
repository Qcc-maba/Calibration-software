using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using Maba.DAL.BaseDAL.Records;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1012 6a: the session's scans as they are copied to the database - every channel, raw and corrected,
    /// with the station time and UTC - and the GetSamples op that pages them out.
    /// </summary>
    [TestClass]
    public class SampleCopyTests
    {
        private const double Tolerance = 1e-9;
        private static readonly DateTime T0 = new DateTime(2026, 12, 8, 10, 0, 0);
        private static readonly TimeZoneInfo Israel = TimeZoneInfo.FindSystemTimeZoneById("Israel Standard Time");
        private static readonly JArray Table31_98 = new JArray(new JArray(0.031, -0.08, 0.0), new JArray(37.074, -0.170001, 0.0));
        private string _root;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1012-samples-" + Guid.NewGuid().ToString("N"));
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

        private static JObject HydraConfig(params (int Ch, string Sensor)[] channels) => new JObject
        {
            ["family"] = "Hydra2",
            ["channels"] = new JArray(channels.Select(c => new JObject { ["ch"] = c.Ch, ["sensor"] = c.Sensor })),
            ["intervalSec"] = 30,
        };

        private static JArray Row(long seq, int loggerRef, DateTime pcTime, int ver, JObject flags, params double?[] raw)
        {
            return new JArray(seq, loggerRef, 0, JValue.CreateNull(),
                pcTime.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture), ver,
                new JArray(raw.Select(v => v.HasValue ? new JValue(v.Value) : JValue.CreateNull())), flags ?? new JObject());
        }

        private static JObject Setup(string loggerId, params (string Sensor, string Channels, string Units)[] sensors) => new JObject
        {
            ["loggerId"] = loggerId,
            ["rate"] = "slow",
            ["interval"] = "30",
            ["channels"] = string.Join(",", sensors.Select(s => s.Channels)),
            ["sensors"] = new JArray(sensors.Select(s => new JObject
            {
                ["sensorId"] = s.Sensor,
                ["channels"] = s.Channels,
                ["units"] = s.Units,
                ["resolution"] = "2",
            })),
        };

        #region the scan built from a journal row

        [TestMethod]
        public void Sample_ASetupCarriedIntoANewSession_LabelsTheScansMeasuredBeforeItWasWritten()
        {
            // MBA-1012 6c (review of #133): the carried setup is written when the session opens - after the scan that
            // opened it was measured, and after every scan read back from the logger's memory
            foreach (var carried in new[] { true, false })
            {
                var b = new JournalReadingBuilder { SessionId = "S" };
                b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
                var setup = Setup("21-337", ("31-98", "11", "Celsius"));
                if (carried) setup["carried"] = true;
                b.ApplyEvent(3, "LoggerSetup", setup, new JValue(new DateTimeOffset(DateTime.SpecifyKind(T0.AddMinutes(5), DateTimeKind.Local)).ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz", System.Globalization.CultureInfo.InvariantCulture)));
                b.ApplyEvent(4, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((11, "31-98")) });

                Assert.IsTrue(b.TryBuildSample(Row(6, 0, T0, 1, null, 22.1), Israel, null, out var scan));
                if (carried) Assert.AreEqual("Celsius", scan.Channels[0].Units, "in effect from the session's start");
                else Assert.IsNull(scan.Channels[0].Units, "a setup the browser sent later does not label a scan measured before it");
            }
        }

        [TestMethod]
        public void Sample_KeepsEveryChannel_RawAndCorrected_WithItsFlagSensorAndUnits()
        {
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(3, "LoggerSetup", Setup("21-337", ("31-98", "11,12", "Celsius"), ("no-certificate", "13", "Celsius")));
            b.ApplyEvent(4, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((11, "31-98"), (12, "31-98"), (13, "no-certificate")) });
            b.ApplyEvent(5, "CertificateLoaded", new JObject { ["sensor"] = "31-98", ["certificate"] = Table31_98 });

            Assert.IsTrue(b.TryBuildSample(Row(6, 0, T0, 1, new JObject { ["12"] = "D" }, 22.1, null, 23.0), Israel, null, out var scan));

            Assert.AreEqual(6, scan.Seq);
            Assert.AreEqual("S", scan.SessionId);
            Assert.AreEqual("21-337", scan.LoggerKey, "the MABA id the session bound");
            Assert.AreEqual("FLUKE,2625A", scan.Serial);
            Assert.AreEqual(T0, scan.Time);
            Assert.AreEqual(new DateTime(2026, 12, 8, 8, 0, 0, DateTimeKind.Utc), scan.TimeUtc, "Israel is UTC+2 in December");

            Assert.AreEqual(3, scan.Channels.Count, "the channels the graph leaves out are copied too");
            var ch11 = scan.Channels[0];
            Assert.AreEqual(11, ch11.Channel);
            Assert.AreEqual("31-98", ch11.Sensor);
            Assert.AreEqual(22.1, ch11.Raw.Value, Tolerance);
            Assert.AreEqual(CorrectionMath.TemperatureTable(Table31_98.Select(r => new CorrectionValues((double)r[0], (double)r[1])).ToList(), 22.1).Item1,
                ch11.Value.Value, Tolerance, "the number the live path shows");
            Assert.IsNull(ch11.Flag);
            Assert.AreEqual("Celsius", ch11.Units, "the units the browser set for the sensor");

            var ch12 = scan.Channels[1];
            Assert.IsNull(ch12.Raw);
            Assert.IsNull(ch12.Value);
            Assert.AreEqual("D", ch12.Flag);

            var ch13 = scan.Channels[2];
            Assert.AreEqual(23.0, ch13.Raw.Value, Tolerance, "a reading with no certificate keeps its raw value");
            Assert.IsNull(ch13.Value, "and has no corrected one");
            Assert.IsNull(ch13.Flag);
        }

        [TestMethod]
        public void Sample_LoggerWithoutMabaId_IsKeyedByItsSerialAndTheStation_AndAChannelMissingWithoutAFlagIsM()
        {
            var b = new JournalReadingBuilder { SessionId = "S", StationName = "CAL-07" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = null });
            b.ApplyEvent(3, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S"), (2, "S")) });

            Assert.IsTrue(b.TryBuildSample(Row(4, 0, T0, 1, null, 20.0), Israel, null, out var scan));

            Assert.AreEqual("FLUKE,2625A@CAL-07", scan.LoggerKey, "review of #131: every 2625A says FLUKE,2625A");
            Assert.AreEqual(2, scan.Channels.Count);
            Assert.AreEqual("M", scan.Channels[1].Flag, "a channel beyond the row's values had no reading");
        }

        [TestMethod]
        public void Sample_UnknownConfiguration_OrNoChannel_IsNotBuilt()
        {
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig() });
            Assert.IsFalse(b.TryBuildSample(Row(4, 0, T0, 9, null, 20.0), Israel, null, out _), "no configuration 9");
            Assert.IsFalse(b.TryBuildSample(Row(5, 0, T0, 1, null), Israel, null, out _), "review of #131: a configuration with no channel");
        }

        [TestMethod]
        public void Sample_ANonFiniteValue_IsNoReading()
        {
            // Review of #131: JSON carries NaN / Infinity as text, which the database refuses for the whole chunk.
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(3, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S"), (2, "S")) });
            b.ApplyEvent(4, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = Table31_98 });

            Assert.IsTrue(b.TryBuildSample(Row(5, 0, T0, 1, null, double.NaN, double.PositiveInfinity), Israel, null, out var scan));

            Assert.IsNull(scan.Channels[0].Raw);
            Assert.IsNull(scan.Channels[0].Value);
            Assert.AreEqual("M", scan.Channels[0].Flag);
            Assert.IsNull(scan.Channels[1].Raw);
            Assert.AreEqual("M", scan.Channels[1].Flag);
        }

        [TestMethod]
        public void Sample_LongSerialWithoutMabaId_IsCutToFitTheKey()
        {
            var b = new JournalReadingBuilder { SessionId = "S", StationName = "CALIBRATION-STATION-07" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = new string('X', 80), ["mabaId"] = null });
            b.ApplyEvent(3, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });

            Assert.IsTrue(b.TryBuildSample(Row(4, 0, T0, 1, null, 20.0), Israel, null, out var scan));

            Assert.AreEqual(64, scan.LoggerKey.Length);
            StringAssert.EndsWith(scan.LoggerKey, "@CALIBRATION-STATION-07");
            Assert.AreEqual(64, scan.Serial.Length, "review of #131: cut to LoggerSerial's width, or the whole chunk is refused");
        }

        [TestMethod]
        public void Sample_SensorAndUnits_AreCutToTheirColumns()
        {
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(3, "LoggerSetup", Setup("21-337", ("S", "1", new string('u', 40))));
            b.ApplyEvent(4, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, new string('s', 70))) });

            Assert.IsTrue(b.TryBuildSample(Row(5, 0, T0, 1, null, 20.0), Israel, null, out var scan));

            Assert.AreEqual(50, scan.Channels[0].Sensor.Length);
            Assert.AreEqual(30, scan.Channels[0].Units.Length);
        }

        [TestMethod]
        public void Sample_IsKeyedByTheBindingOfItsOwnSeq_NotTheLatest()
        {
            // Review of #131: the operator names the logger mid-session; scans copied before and after keep one key.
            var b = new JournalReadingBuilder { SessionId = "S", StationName = "CAL-07" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = null });
            b.ApplyEvent(3, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });
            b.ApplyEvent(10, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });

            Assert.IsTrue(b.TryBuildSample(Row(5, 0, T0, 1, null, 20.0), Israel, null, out var before));
            Assert.IsTrue(b.TryBuildSample(Row(11, 0, T0.AddSeconds(30), 1, null, 20.0), Israel, null, out var after));

            Assert.AreEqual("FLUKE,2625A@CAL-07", before.LoggerKey, "as when it was first copied");
            Assert.AreEqual("21-337", after.LoggerKey);
        }

        [TestMethod]
        public void Sample_LoggerClock_GetsItsExactUtcFromTheClockEntry_AcrossTheClockChange()
        {
            // Review of #131. The init set the logger clock to the PC's at 00:30 summer time (+03:00) and the logger
            // keeps counting through the change, so 02:10 on its clock is 01:10 on the second pass (+02:00).
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(1, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });
            b.ApplyEvent(2, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = 0.0, ["newEpoch"] = true }, "2026-10-25T00:30:00.000+03:00");
            // re-measured after the change: the PC is an hour behind the logger now
            b.ApplyEvent(20, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = -3600.0, ["newEpoch"] = false }, "2026-10-25T01:35:00.000+02:00");
            JArray Logged(long seq, DateTime loggerTime) => new JArray(seq, 0, 2,
                loggerTime.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture), JValue.CreateNull(), 1, new JArray(20.0), new JObject());

            var utc = new[] { (3L, new DateTime(2026, 10, 25, 0, 50, 0)), (4L, new DateTime(2026, 10, 25, 1, 30, 0)),
                              (5L, new DateTime(2026, 10, 25, 2, 10, 0)), (21L, new DateTime(2026, 10, 25, 2, 40, 0)) }
                .Select(r =>
                {
                    // a fresh map each time: the exact UTC needs no memory of earlier scans
                    Assert.IsTrue(b.TryBuildSample(Logged(r.Item1, r.Item2), Israel, new Dictionary<string, DateTime>(), out var scan));
                    return scan.TimeUtc;
                }).ToArray();

            // review of #131: the local time copied is the wall clock of that instant, not the logger's summer time
            Assert.IsTrue(b.TryBuildSample(Logged(5, new DateTime(2026, 10, 25, 2, 10, 0)), Israel, null, out var secondPass));
            Assert.AreEqual(new DateTime(2026, 10, 25, 1, 10, 0, 500), secondPass.Time);

            CollectionAssert.AreEqual(new[]
            {
                new DateTime(2026, 10, 24, 21, 50, 0, 500, DateTimeKind.Utc),
                new DateTime(2026, 10, 24, 22, 30, 0, 500, DateTimeKind.Utc),
                new DateTime(2026, 10, 24, 23, 10, 0, 500, DateTimeKind.Utc), // 01:10 on the second pass
                new DateTime(2026, 10, 24, 23, 40, 0, 500, DateTimeKind.Utc), // after the re-measure: 01:40 at +02:00
            }, utc);
        }

        [TestMethod]
        public void Sample_TheRepeatedHour_FirstPassThenSecondPass_PerLogger()
        {
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(1, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });
            // Israel's clocks went back from 02:00 to 01:00 on Sunday 25 Oct 2026: 01:00-02:00 happened twice.
            var lastUtc = new Dictionary<string, DateTime>();
            var times = new[] { new DateTime(2026, 10, 25, 0, 50, 0), new DateTime(2026, 10, 25, 1, 30, 0), new DateTime(2026, 10, 25, 1, 50, 0),
                new DateTime(2026, 10, 25, 1, 10, 0), new DateTime(2026, 10, 25, 1, 30, 0), new DateTime(2026, 10, 25, 2, 10, 0) };
            var utc = times.Select((t, i) =>
            {
                Assert.IsTrue(b.TryBuildSample(Row(2 + i, 0, t, 1, null, 20.0), Israel, lastUtc, out var scan));
                return scan.TimeUtc;
            }).ToArray();

            CollectionAssert.AreEqual(new[]
            {
                new DateTime(2026, 10, 24, 21, 50, 0, DateTimeKind.Utc),
                new DateTime(2026, 10, 24, 22, 30, 0, DateTimeKind.Utc), // first pass, summer time
                new DateTime(2026, 10, 24, 22, 50, 0, DateTimeKind.Utc),
                new DateTime(2026, 10, 24, 23, 10, 0, DateTimeKind.Utc), // the clock went back: second pass
                new DateTime(2026, 10, 24, 23, 30, 0, DateTimeKind.Utc),
                new DateTime(2026, 10, 25, 0, 10, 0, DateTimeKind.Utc),
            }, utc, "every scan keeps its own instant, so none collides with another in the database");
        }

        #endregion

        #region GetSamples

        /// <summary>A reply as the browser reads it: times stay text.</summary>
        private static JObject Parse(string json)
        {
            using (var reader = new Newtonsoft.Json.JsonTextReader(new StringReader(json)) { DateParseHandling = Newtonsoft.Json.DateParseHandling.None })
            {
                return JObject.Load(reader);
            }
        }

        private sealed class Station : IDisposable
        {
            public ServerCore Server;
            public SessionJournal Journal;
            public MockComLayer Link;

            public void Send(string json) => Link.SimulateStringDataReceived(json);

            public JObject LastReply(string op) =>
                Link.SentStrings.Where(s => s.StartsWith("{", StringComparison.Ordinal)).Select(Parse)
                    .LastOrDefault(m => (string)m["op"] == op);

            /// <summary>Asks until the answer is not busy; with <paramref name="acceptBusy"/>, a busy answer after a second is the answer.</summary>
            public JObject Ask(string json, bool acceptBusy = false)
            {
                var before = Link.SentStrings.Count;
                var until = DateTime.UtcNow.AddSeconds(acceptBusy ? 1 : 10);
                while (true)
                {
                    Send(json);
                    var reply = Link.SentStrings.Skip(before).Where(s => s.StartsWith("{", StringComparison.Ordinal))
                        .Select(Parse).LastOrDefault(m => (string)m["op"] == "Samples");
                    // The feed reads a new session's files on a worker; until then the answer is busy.
                    if (reply != null && reply["busy"]?.Value<bool>() != true) return reply;
                    if (DateTime.UtcNow > until) return reply;
                    System.Threading.Thread.Sleep(20);
                    before = Link.SentStrings.Count;
                }
            }

            public void Dispose() => Server.Stop();
        }

        private Station Start()
        {
            var server = new ServerCore { StationZone = Israel };
            var journal = server.StartJournal(_root);
            var link = new MockComLayer();
            var client = new WebSocketDeviceHost(new EventsBus(), link, "c");
            server.RegisterWebSocketClient("c", client);
            return new Station { Server = server, Journal = journal, Link = link };
        }

        private static void RecordScans(SessionJournal journal, int count)
        {
            journal.EnsureSession("test");
            int loggerRef = journal.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
            journal.RecordScanConfig(loggerRef, HydraConfig((11, "31-98"), (12, "31-98")));
            journal.RecordCertificate("31-98", Table31_98);
            for (int i = 0; i < count; i++)
            {
                journal.RecordScan(loggerRef, null, T0.AddSeconds(30 * i), new double?[] { 22.1, i % 2 == 0 ? (double?)null : 22.2 },
                    i % 2 == 0 ? new Dictionary<int, string> { [12] = "D" } : null);
            }
        }

        [TestMethod]
        public void ClosedSession_IsListed_ServedByName_AndConfirmed_ThroughTheOps()
        {
            // MBA-1012 6c: the samples of a session that closed before they were all copied are still copied
            using (var station = Start())
            {
                RecordScans(station.Journal, 4);
                var old = station.Journal.SessionId;
                station.Journal.CloseSession("test", carryLoggers: true);
                station.Journal.EnsureSession("scan");

                station.Send("{\"op\":\"ListSessions\"}");
                var sessions = station.LastReply("Sessions");
                Assert.AreEqual(station.Journal.SessionId, (string)sessions["open"]);
                var listed = sessions["sessions"].Single();
                Assert.AreEqual(old, (string)listed["session"]);
                Assert.AreEqual(0, (long)listed["confirmedUpTo"]);
                long last = (long)listed["lastSampleSeq"];

                var page = station.Ask("{\"op\":\"GetSamples\",\"fromSeq\":0,\"session\":\"" + old + "\"}");
                Assert.AreEqual(old, (string)page["session"], "the closed session, not the open one");
                Assert.IsTrue((bool)page["closed"]);
                Assert.IsFalse((bool)page["restarted"]);
                Assert.AreEqual(4, ((JArray)page["scans"]).Count);
                Assert.AreEqual(last, (long)page["lastSeq"]);
                Assert.IsNotNull(page["scans"][1]["channels"][1]["value"], "corrected with the certificate the closed session recorded");

                station.Send("{\"op\":\"ConfirmSamples\",\"session\":\"" + old + "\",\"upToSeq\":" + last + "}");
                Assert.IsTrue((bool)station.LastReply("SamplesConfirmed")["ok"]);
                station.Send("{\"op\":\"ListSessions\"}");
                Assert.AreEqual(last, (long)station.LastReply("Sessions")["sessions"].Single()["confirmedUpTo"]);

                station.Send("{\"op\":\"GetSamples\",\"fromSeq\":5,\"session\":\"2020-01-01T00-00-00\"}");
                var other = station.Ask("{\"op\":\"GetSamples\",\"fromSeq\":5,\"session\":\"2020-01-01T00-00-00\"}", acceptBusy: true);
                Assert.IsTrue((bool)other["restarted"], "an unknown session still starts the open one over");
            }
        }

        [TestMethod]
        public void GetSamples_PagesTheSessionsScans_ReadyForTheDatabase()
        {
            using (var s = Start())
            {
                RecordScans(s.Journal, 5);

                var first = s.Ask("{\"op\":\"GetSamples\",\"limit\":2}");
                Assert.IsTrue((bool)first["journal"]);
                Assert.IsTrue((bool)first["more"]);
                Assert.IsFalse((bool)first["restarted"]);
                var scans = (JArray)first["scans"];
                Assert.AreEqual(2, scans.Count);
                var scan = (JObject)scans[0];
                Assert.AreEqual("21-337", (string)scan["logger"]);
                Assert.AreEqual("FLUKE,2625A", (string)scan["serial"]);
                Assert.AreEqual("2026-12-08T10:00:00.000", (string)scan["time"]);
                Assert.AreEqual("2026-12-08T08:00:00.000Z", (string)scan["utc"]);
                var channels = (JArray)scan["channels"];
                Assert.AreEqual(2, channels.Count);
                Assert.AreEqual(11, (int)channels[0]["ch"]);
                Assert.AreEqual("31-98", (string)channels[0]["sensor"]);
                Assert.AreEqual(22.1, (double)channels[0]["raw"], Tolerance);
                Assert.AreEqual(22.233620, (double)channels[0]["value"], 1e-6);
                Assert.AreEqual(JTokenType.Null, channels[1]["raw"].Type);
                Assert.AreEqual("D", (string)channels[1]["flag"]);

                var session = (string)first["session"];
                var rest = s.Ask("{\"op\":\"GetSamples\",\"fromSeq\":" + (long)first["lastSeq"] + ",\"session\":\"" + session + "\"}");
                Assert.IsFalse((bool)rest["more"]);
                Assert.AreEqual(3, ((JArray)rest["scans"]).Count);
                var seqs = scans.Concat((JArray)rest["scans"]).Select(x => (long)x["seq"]).ToList();
                CollectionAssert.AreEqual(seqs.OrderBy(x => x).ToList(), seqs, "oldest first");
                Assert.AreEqual(5, seqs.Distinct().Count(), "no scan twice, none left out");
            }
        }

        [TestMethod]
        public void GetSamples_NamingASessionNoLongerOpen_StartsTheOpenOneOver()
        {
            using (var s = Start())
            {
                RecordScans(s.Journal, 3);
                var first = s.Ask("{\"op\":\"GetSamples\",\"limit\":1}");

                var answer = s.Ask("{\"op\":\"GetSamples\",\"fromSeq\":" + (long)first["lastSeq"] + ",\"session\":\"an-older-one\"}");

                Assert.IsTrue((bool)answer["restarted"]);
                Assert.AreEqual(3, ((JArray)answer["scans"]).Count, "the open session from its start");
            }
        }

        [TestMethod]
        public void GetSamples_PcTimedScansInTheRepeatedHour_KeepTheirOrderAcrossPages()
        {
            // Review of #131: the page boundary falls inside the repeated hour; the second page still knows where
            // the logger was.
            using (var s = Start())
            {
                s.Journal.EnsureSession("test");
                int loggerRef = s.Journal.BindLogger("DAQ9600,1", "Daq9600", "31-83");
                s.Journal.RecordScanConfig(loggerRef, new JObject
                {
                    ["family"] = "Daq9600",
                    ["function"] = "VoltageDc",
                    ["channels"] = new JArray(new JObject { ["ch"] = 1, ["sensor"] = "V" }),
                    ["intervalSec"] = 600,
                });
                foreach (var t in new[] { "01:30", "01:50", "01:10", "01:30" })
                {
                    var pc = DateTime.ParseExact("2026-10-25 " + t, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
                    s.Journal.RecordScan(loggerRef, null, pc, new double?[] { 1.0 }, null);
                }

                var first = s.Ask("{\"op\":\"GetSamples\",\"limit\":2}");
                var second = s.Ask("{\"op\":\"GetSamples\",\"limit\":2,\"fromSeq\":" + (long)first["lastSeq"] + ",\"session\":\"" + (string)first["session"] + "\"}");

                CollectionAssert.AreEqual(
                    new[] { "2026-10-24T22:30:00.000Z", "2026-10-24T22:50:00.000Z", "2026-10-24T23:10:00.000Z", "2026-10-24T23:30:00.000Z" },
                    ((JArray)first["scans"]).Concat((JArray)second["scans"]).Select(x => (string)x["utc"]).ToArray());
            }
        }

        [TestMethod]
        public void GetSamples_PcTimedScansInTheRepeatedHour_AnEarlierPageAskedAgainGetsTheSameUtc()
        {
            // Review of #131: a retried page (or one asked by another tab) starts before what was built last.
            using (var s = Start())
            {
                s.Journal.EnsureSession("test");
                int loggerRef = s.Journal.BindLogger("DAQ9600,1", "Daq9600", "31-83");
                s.Journal.RecordScanConfig(loggerRef, new JObject
                {
                    ["family"] = "Daq9600",
                    ["function"] = "VoltageDc",
                    ["channels"] = new JArray(new JObject { ["ch"] = 1, ["sensor"] = "V" }),
                    ["intervalSec"] = 600,
                });
                foreach (var t in new[] { "01:30", "01:50", "01:10", "01:30", "01:50" })
                {
                    var pc = DateTime.ParseExact("2026-10-25 " + t, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
                    s.Journal.RecordScan(loggerRef, null, pc, new double?[] { 1.0 }, null);
                }

                var all = s.Ask("{\"op\":\"GetSamples\"}");
                var first = s.Ask("{\"op\":\"GetSamples\",\"limit\":2}");
                var again = s.Ask("{\"op\":\"GetSamples\",\"limit\":2,\"fromSeq\":" + (long)first["lastSeq"] + ",\"session\":\"" + (string)first["session"] + "\"}");

                var utcBySeq = ((JArray)all["scans"]).ToDictionary(x => (long)x["seq"], x => (string)x["utc"]);
                foreach (JObject scan in (JArray)again["scans"])
                {
                    Assert.AreEqual(utcBySeq[(long)scan["seq"]], (string)scan["utc"], "seq " + (long)scan["seq"]);
                }
                Assert.AreEqual("2026-10-24T23:10:00.000Z", (string)((JArray)again["scans"])[0]["utc"]);
            }
        }

        [TestMethod]
        public void GetSamples_AfterARestart_APageStartingOnTheSecondPassStillGetsIt()
        {
            // Review of #131: the history is in memory; after a restart it is rebuilt from the journal for this.
            long secondPass;
            string session;
            using (var s = Start())
            {
                s.Journal.EnsureSession("test");
                int loggerRef = s.Journal.BindLogger("DAQ9600,1", "Daq9600", "31-83");
                s.Journal.RecordScanConfig(loggerRef, new JObject
                {
                    ["family"] = "Daq9600",
                    ["function"] = "VoltageDc",
                    ["channels"] = new JArray(new JObject { ["ch"] = 1, ["sensor"] = "V" }),
                    ["intervalSec"] = 600,
                });
                foreach (var t in new[] { "01:30", "01:50", "01:10" })
                {
                    var pc = DateTime.ParseExact("2026-10-25 " + t, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
                    s.Journal.RecordScan(loggerRef, null, pc, new double?[] { 1.0 }, null);
                }
                secondPass = s.Journal.LastSeq;
                session = s.Journal.SessionId;
            }

            using (var restarted = Start())
            {
                Assert.AreEqual(session, restarted.Journal.SessionId, "the unfinished session is resumed");
                var page = restarted.Ask("{\"op\":\"GetSamples\",\"fromSeq\":" + (secondPass - 1) + ",\"session\":\"" + session + "\"}");
                var scans = (JArray)page["scans"];
                Assert.AreEqual(1, scans.Count);
                Assert.AreEqual("2026-10-24T23:10:00.000Z", (string)scans[0]["utc"], "the second pass, not the first pass's 22:10");
            }
        }

        [TestMethod]
        public void GetSamples_AHistoryThatStopsLongBeforeThePage_IsFilledUpToIt()
        {
            // Review of #131: an early page was built, then a page inside the second pass is asked; what lies between
            // is built first, so the scan is placed after the logger's last scan before it.
            using (var s = Start())
            {
                s.Journal.EnsureSession("test");
                int loggerRef = s.Journal.BindLogger("DAQ9600,1", "Daq9600", "31-83");
                s.Journal.RecordScanConfig(loggerRef, new JObject
                {
                    ["family"] = "Daq9600",
                    ["function"] = "VoltageDc",
                    ["channels"] = new JArray(new JObject { ["ch"] = 1, ["sensor"] = "V" }),
                    ["intervalSec"] = 600,
                });
                foreach (var t in new[] { "00:30", "00:40", "01:30", "01:50", "01:10" })
                {
                    var pc = DateTime.ParseExact("2026-10-25 " + t, "yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
                    s.Journal.RecordScan(loggerRef, null, pc, new double?[] { 1.0 }, null);
                }
                long secondPass = s.Journal.LastSeq;

                var early = s.Ask("{\"op\":\"GetSamples\",\"limit\":1}");
                Assert.AreEqual(1, ((JArray)early["scans"]).Count);
                var page = s.Ask("{\"op\":\"GetSamples\",\"fromSeq\":" + (secondPass - 1) + ",\"session\":\"" + (string)early["session"] + "\"}");

                Assert.AreEqual("2026-10-24T23:10:00.000Z", (string)((JArray)page["scans"])[0]["utc"], "the second pass");
            }
        }

        [TestMethod]
        public void GetSamples_ARowThatCannotBeBuilt_IsCountedAsSkipped()
        {
            using (var s = Start())
            {
                RecordScans(s.Journal, 2);
                int loggerRef = s.Journal.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
                s.Journal.RecordScanConfig(loggerRef, HydraConfig()); // a configuration with no channel
                s.Journal.RecordScan(loggerRef, null, T0.AddMinutes(5), new double?[0], null);

                var answer = s.Ask("{\"op\":\"GetSamples\"}");

                Assert.AreEqual(2, ((JArray)answer["scans"]).Count);
                Assert.AreEqual(1, (int)answer["skipped"]);
                Assert.AreEqual(1, ((JArray)answer["skippedSeqs"]).Count);
            }
        }

        [TestMethod]
        public void Sample_LoggerClock_IsNotFinal_UntilItsEpochHasAnOffset_OrALaterEpoch_OrTheGraceRunsOut()
        {
            // Review of #131: copied before the offset is measured, the same scan would be copied again later with it.
            var now = new DateTimeOffset(2026, 12, 14, 10, 0, 0, TimeSpan.FromHours(2));
            JArray Logged(long seq, long epoch) => new JArray(seq, 0, epoch, "2026-12-14T09:59:00", JValue.CreateNull(), 1, new JArray(20.0), new JObject());
            string Pc(DateTimeOffset at) => at.ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz", CultureInfo.InvariantCulture);

            var b = new JournalReadingBuilder();
            b.ApplyEvent(10, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = null, ["newEpoch"] = true }, Pc(now.AddMinutes(-1)));
            Assert.IsFalse(b.IsTimeFinal(Logged(11, 10), now), "a new epoch, its offset not read yet");
            Assert.IsTrue(b.IsTimeFinal(Logged(11, 10), now.AddMinutes(11)), "a clock read that never came leaves offset 0");
            Assert.IsTrue(b.IsTimeFinal(Row(11, 0, T0, 1, null, 20.0), now), "a PC-timed scan is always final");

            b.ApplyEvent(12, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = 0.4, ["newEpoch"] = false }, Pc(now));
            Assert.IsTrue(b.IsTimeFinal(Logged(11, 10), now), "measured");

            b.ApplyEvent(20, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = null, ["newEpoch"] = true }, Pc(now));
            Assert.IsFalse(b.IsTimeFinal(Logged(21, 20), now));
            b.ApplyEvent(30, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = null, ["newEpoch"] = true }, Pc(now));
            Assert.IsTrue(b.IsTimeFinal(Logged(21, 20), now), "superseded by a later epoch without an offset: 0 is final");
        }

        [TestMethod]
        public void GetSamples_ALoggerClockScanBeforeItsOffset_WaitsAndThePageEndsBeforeIt()
        {
            using (var s = Start())
            {
                RecordScans(s.Journal, 2);
                int loggerRef = s.Journal.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
                s.Journal.RecordClockOffset(loggerRef, null, DateTime.Now, newEpoch: true);
                s.Journal.RecordScan(loggerRef, DateTime.Now.AddSeconds(-5), null, new double?[] { 22.1, 22.2 }, null);

                var first = s.Ask("{\"op\":\"GetSamples\"}");
                Assert.AreEqual(2, ((JArray)first["scans"]).Count, "the scans before it");
                Assert.IsTrue((bool)first["more"], "it is still to come");
                var waiting = s.Ask("{\"op\":\"GetSamples\",\"fromSeq\":" + (long)first["lastSeq"] + "}", acceptBusy: true);
                Assert.IsTrue((bool)waiting["busy"], "first on its page: asked again later");

                s.Journal.RecordClockOffset(loggerRef, 0.4, DateTime.Now, newEpoch: false);
                var after = s.Ask("{\"op\":\"GetSamples\",\"fromSeq\":" + (long)first["lastSeq"] + "}");
                Assert.AreEqual(1, ((JArray)after["scans"]).Count, "copied once, with its offset");
            }
        }

        [TestMethod]
        public void ReadSamples_PageAfterPage_FromWhereTheLastOneStopped_AndFromTheTopAgain()
        {
            using (var journal = new SessionJournal(_root))
            {
                RecordScans(journal, 25);
                var seen = new List<long>();
                long after = 0;
                bool more;
                do
                {
                    var page = journal.ReadSamples(after, 7, int.MaxValue, out _, out more, out var last);
                    seen.AddRange(page.Select(r => (long)r[0]));
                    after = last;
                } while (more);

                Assert.AreEqual(25, seen.Count);
                CollectionAssert.AreEqual(seen.OrderBy(x => x).ToList(), seen);
                var again = journal.ReadSamples(0, 100, int.MaxValue, out _, out var moreAgain, out _);
                CollectionAssert.AreEqual(seen, again.Select(r => (long)r[0]).ToList(), "a page from an earlier seq reads from the top");
                Assert.IsFalse(moreAgain);

                // review of #131: two readers at different places both go on from their own (and get the right rows)
                var a = journal.ReadSamples(seen[5], 3, int.MaxValue, out _, out _, out var lastA);
                var b = journal.ReadSamples(seen[15], 3, int.MaxValue, out _, out _, out var lastB);
                var a2 = journal.ReadSamples(lastA, 3, int.MaxValue, out _, out _, out _);
                var b2 = journal.ReadSamples(lastB, 3, int.MaxValue, out _, out _, out _);
                CollectionAssert.AreEqual(seen.Skip(6).Take(6).ToList(), a.Concat(a2).Select(r => (long)r[0]).ToList());
                CollectionAssert.AreEqual(seen.Skip(16).Take(6).ToList(), b.Concat(b2).Select(r => (long)r[0]).ToList());
            }
        }

        [TestMethod]
        public void GetSamples_WithoutAJournal_SaysSo()
        {
            var server = new ServerCore();
            var link = new MockComLayer();
            server.RegisterWebSocketClient("c", new WebSocketDeviceHost(new EventsBus(), link, "c"));
            link.SimulateStringDataReceived("{\"op\":\"GetSamples\"}");
            var reply = link.SentStrings.Select(Parse).Last();
            Assert.AreEqual("Samples", (string)reply["op"]);
            Assert.IsFalse((bool)reply["journal"]);
        }

        #endregion
    }
}
