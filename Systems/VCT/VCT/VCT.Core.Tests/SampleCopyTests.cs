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
        public void Sample_LoggerWithoutMabaId_IsKeyedByItsSerial_AndAChannelMissingWithoutAFlagIsM()
        {
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = null });
            b.ApplyEvent(3, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S"), (2, "S")) });

            Assert.IsTrue(b.TryBuildSample(Row(4, 0, T0, 1, null, 20.0), Israel, null, out var scan));

            Assert.AreEqual("FLUKE,2625A", scan.LoggerKey);
            Assert.AreEqual(2, scan.Channels.Count);
            Assert.AreEqual("M", scan.Channels[1].Flag, "a channel beyond the row's values had no reading");
        }

        [TestMethod]
        public void Sample_UnknownConfiguration_IsNotBuilt()
        {
            var b = new JournalReadingBuilder();
            Assert.IsFalse(b.TryBuildSample(Row(4, 0, T0, 9, null, 20.0), Israel, null, out _));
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

            public JObject Ask(string json)
            {
                var before = Link.SentStrings.Count;
                var until = DateTime.UtcNow.AddSeconds(10);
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
