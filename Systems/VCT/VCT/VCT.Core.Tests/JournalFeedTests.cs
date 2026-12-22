using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using ComServerBL.Hydra2.DAL.Calibration;
using Maba.DAL.BaseDAL.Records;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.CommServer.BL.HydraDevices.BLCore;
using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.BL.HydraDevices.Device.Calculations;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1012 PR 3: browsers fed from the session journal - the readings rebuilt from journal rows
    /// with the journaled certificate, the per-client cursor, and the same numbers as the live path.
    /// </summary>
    [TestClass]
    public class JournalFeedTests
    {
        private const double Tolerance = 1e-9;
        private static readonly DateTime T0 = new DateTime(2026, 12, 8, 10, 0, 0);
        private string _root;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1012-feed-" + Guid.NewGuid().ToString("N"));
        }

        [TestCleanup]
        public void Cleanup()
        {
            foreach (var family in HardwareBL_Settings.ActiveFamilies())
            {
                HardwareBL_Settings.UnregisterActiveFamily(family);
            }
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            HardwareBL_Settings._settings = null;
            try { Directory.Delete(_root, true); } catch { }
        }

        private static readonly JArray Table31_98 = new JArray(new JArray(0.031, -0.08, 0.0), new JArray(37.074, -0.170001, 0.0));
        private static readonly JArray FlatHalf = new JArray(new JArray(0.0, 0.5, 0.0), new JArray(50.0, 0.5, 0.0));

        private static List<CorrectionValues> Rows(JArray table)
        {
            return table.Select(r => new CorrectionValues((double)r[0], (double)r[1])).ToList();
        }

        private static JObject HydraConfig(params (int Ch, string Sensor)[] channels)
        {
            return new JObject
            {
                ["family"] = "Hydra2",
                ["channels"] = new JArray(channels.Select(c => new JObject { ["ch"] = c.Ch, ["sensor"] = c.Sensor })),
                ["intervalSec"] = 30,
            };
        }

        private static JArray Row(long seq, int loggerRef, long epoch, DateTime? loggerTime, DateTime? pcTime, int ver, params double?[] raw)
        {
            JToken Time(DateTime? t) => t.HasValue ? new JValue(t.Value.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture)) : JValue.CreateNull();
            return new JArray(seq, loggerRef, epoch, Time(loggerTime), Time(pcTime), ver,
                new JArray(raw.Select(v => v.HasValue ? new JValue(v.Value) : JValue.CreateNull())), new JObject());
        }

        #region the reading rebuilt from a journal row

        [TestMethod]
        public void Builder_HydraRow_IsCorrectedWithTheJournaledCertificate_AndLeavesOutWhatLiveLeavesOut()
        {
            var b = new JournalReadingBuilder { SessionId = "S" };
            b.ApplyEvent(2, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(3, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((11, "31-98"), (12, "31-98"), (13, "no-certificate")) });
            b.ApplyEvent(4, "CertificateLoaded", new JObject { ["sensor"] = "31-98", ["certificate"] = Table31_98 });

            Assert.IsTrue(b.TryBuild(Row(5, 0, 0, null, T0, 1, 22.1, null, 22.1), out var reading));

            CollectionAssert.AreEqual(new[] { 11 }, reading.Channels, "12 disconnected, 13 has no certificate");
            Assert.AreEqual(CorrectionMath.TemperatureTable(Rows(Table31_98), 22.1).Item1, reading.Values[0], Tolerance);
            Assert.AreEqual(22.233620, reading.Values[0], 1e-6, "the number Hydra2CompensationSensorTests pins for the live path");
            Assert.AreEqual("FLUKE,2625A", reading.Serial);
            Assert.AreEqual("21-337", reading.MabaId);
            Assert.AreEqual(T0, reading.Time, "an instrument without a clock journaled the PC time");
        }

        [TestMethod]
        public void Builder_LoggerTime_IsMovedOntoThePcClockWithTheOffsetOfItsEpoch()
        {
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });
            b.ApplyEvent(2, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = FlatHalf });
            b.ApplyEvent(3, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = null, ["newEpoch"] = true });
            // seq 4 scanned before the clock read; the offset measured at seq 5 is the epoch's
            b.ApplyEvent(5, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = 3.0, ["newEpoch"] = false });
            b.ApplyEvent(7, "ClockOffset", new JObject { ["logger"] = 0, ["offsetSec"] = -10.0, ["newEpoch"] = true });

            Assert.IsTrue(b.TryBuild(Row(4, 0, 3, T0, null, 1, 20.0), out var first));
            Assert.IsTrue(b.TryBuild(Row(6, 0, 3, T0.AddSeconds(30), null, 1, 20.0), out var second));
            Assert.IsTrue(b.TryBuild(Row(8, 0, 7, T0.AddSeconds(60), null, 1, 20.0), out var nextEpoch));

            Assert.AreEqual(T0.AddMilliseconds(500).AddSeconds(3), first.Time, "the offset measured later in the same epoch");
            Assert.AreEqual(T0.AddSeconds(30).AddMilliseconds(500).AddSeconds(3), second.Time);
            Assert.AreEqual(T0.AddSeconds(60).AddMilliseconds(500).AddSeconds(-10), nextEpoch.Time, "the next epoch has its own");
            Assert.AreEqual(19.5, first.Values[0], Tolerance);
        }

        [TestMethod]
        public void Builder_CertificateReplacedMidSession_EachScanKeepsTheOneInEffectAtItsSeq()
        {
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });
            b.ApplyEvent(2, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = FlatHalf });
            b.ApplyEvent(10, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = Table31_98 });

            Assert.IsTrue(b.TryBuild(Row(9, 0, 0, null, T0, 1, 22.1), out var before));
            Assert.IsTrue(b.TryBuild(Row(11, 0, 0, null, T0, 1, 22.1), out var after));

            Assert.AreEqual(21.6, before.Values[0], Tolerance);
            Assert.AreEqual(22.233620, after.Values[0], 1e-6);
        }

        [TestMethod]
        public void Builder_Daq9600_VoltsAsRead_Pt100ThroughIts90_AndAnUnconvertibleValueLeftOut()
        {
            var coefficients = new SensorCoefficients(100.0, -1e-4, 0, -1e-4, 0, 0);
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "ScanConfig", new JObject
            {
                ["ver"] = 1,
                ["logger"] = 0,
                ["config"] = new JObject
                {
                    ["family"] = "Daq9600",
                    ["function"] = "Resistance4W",
                    ["channels"] = new JArray(new JObject { ["ch"] = 1, ["sensor"] = "PT" }, new JObject { ["ch"] = 2, ["sensor"] = "PT" }),
                },
            });
            b.ApplyEvent(2, "ScanConfig", new JObject
            {
                ["ver"] = 2,
                ["logger"] = 0,
                ["config"] = new JObject { ["family"] = "Daq9600", ["function"] = "VoltageDc", ["channels"] = new JArray(new JObject { ["ch"] = 1 }) },
            });
            b.ApplyEvent(3, "CertificateLoaded", new JObject { ["sensor"] = "PT", ["certificate"] = new JObject { ["its90"] = JToken.FromObject(coefficients) } });

            Assert.IsTrue(b.TryBuild(Row(4, 0, 0, null, T0, 1, 108.0, 0.0), out var pt));
            Assert.IsTrue(b.TryBuild(Row(5, 0, 0, null, T0, 2, 1.25), out var volts));

            CollectionAssert.AreEqual(new[] { 1 }, pt.Channels, "a resistance ITS-90 cannot convert is held back, as live");
            Assert.AreEqual(HydraCalculations.ResistanceToTemperatureITS90(108.0, coefficients).Item1, pt.Values[0], Tolerance);
            Assert.AreEqual(1.25, volts.Values[0], Tolerance);
        }

        [TestMethod]
        public void Builder_UnknownConfiguration_BuildsNothing()
        {
            var b = new JournalReadingBuilder();
            Assert.IsFalse(b.TryBuild(Row(4, 0, 0, null, T0, 9, 20.0), out _));
        }

        /// <summary>A LoggerSetup as the app writes it: the setup plus the SensorsAssociations it sent.</summary>
        private static JObject LoggerSetup(string loggerId, params (string Sensor, string Channels)[] sensors) => new JObject
        {
            ["loggerId"] = loggerId,
            ["channels"] = string.Join(",", sensors.Select(s => s.Channels)),
            ["sensors"] = new JArray(sensors.Select(s => new JObject { ["sensorId"] = s.Sensor, ["channels"] = s.Channels, ["units"] = "°C", ["resolution"] = "2" })),
            ["associations"] = new JArray(sensors.Select(s => new JObject
            {
                ["deviceId"] = s.Sensor,
                ["loggerId"] = loggerId,
                ["batchId"] = s.Sensor,
                ["batchChannels"] = s.Channels,
                ["units"] = "°C",
                ["resolution"] = "3",
            })),
        };

        [TestMethod]
        public void Builder_EachReading_CarriesTheSensorsOfItsOwnTime_NotTheLatestSetup()
        {
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(2, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S"), (2, "S")) });
            b.ApplyEvent(3, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = FlatHalf });
            Assert.IsTrue(b.TryBuild(Row(4, 0, 0, null, T0, 1, 20.0, 20.0), out var beforeAnySetup));
            b.ApplyEvent(5, "LoggerSetup", LoggerSetup("21-337", ("31-98", "1"), ("31-99", "2")));
            // the sensor on channel 1 was moved to another logger; 31-50 took its place
            b.ApplyEvent(7, "LoggerSetup", LoggerSetup("21-337", ("31-50", "1"), ("31-99", "2")));
            b.ApplyEvent(9, "SensorRemoved", new JObject { ["loggerId"] = "21-337", ["sensorId"] = "31-99" });
            b.ApplyEvent(11, "LoggerRemoved", new JObject { ["loggerId"] = "21-337" });

            // built after every event, as a replay from the files is
            Assert.IsTrue(b.TryBuild(Row(6, 0, 0, null, T0, 1, 20.0, 20.0), out var first));
            Assert.IsTrue(b.TryBuild(Row(8, 0, 0, null, T0, 1, 20.0, 20.0), out var moved));
            Assert.IsTrue(b.TryBuild(Row(10, 0, 0, null, T0, 1, 20.0, 20.0), out var sensorGone));
            Assert.IsTrue(b.TryBuild(Row(12, 0, 0, null, T0, 1, 20.0, 20.0), out var loggerGone));

            Assert.IsNull(beforeAnySetup.Labels, "no setup yet: labelled from the connection, as today");
            Assert.AreEqual("31-98", first.Labels[1].DeviceId);
            Assert.AreEqual("31-99", first.Labels[2].DeviceId);
            Assert.AreEqual("21-337", first.Labels[1].LoggerId);
            Assert.AreEqual("31-98", first.Labels[1].BatchId);
            Assert.AreEqual("3", first.Labels[1].Resolution, "the association the browser sent, not the setup's sensor list");
            Assert.AreEqual("°C", first.Labels[1].Units);
            Assert.AreEqual("31-50", moved.Labels[1].DeviceId);
            Assert.IsTrue(sensorGone.Labels.ContainsKey(1));
            Assert.IsFalse(sensorGone.Labels.ContainsKey(2), "a removed sensor's channels lose its label");
            Assert.IsNull(loggerGone.Labels);
        }

        [TestMethod]
        public void Builder_AScanReadBackLate_GetsTheSensorsOfWhenItWasMeasured_NotOfWhenItWasJournaled()
        {
            string Stamp(DateTime t) => new DateTimeOffset(t).ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz", CultureInfo.InvariantCulture);
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(2, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S")) });
            b.ApplyEvent(3, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = FlatHalf });
            b.ApplyEvent(4, "LoggerSetup", LoggerSetup("21-337", ("31-98", "1")), new JValue(Stamp(T0)));
            // the link drops; while it is down 31-98 is moved away and 31-50 takes channel 1
            b.ApplyEvent(5, "LoggerSetup", LoggerSetup("21-337", ("31-50", "1")), new JValue(Stamp(T0.AddMinutes(10))));

            // read back from the logger's memory afterwards: later seqs, earlier measurement times
            Assert.IsTrue(b.TryBuild(Row(6, 0, 0, null, T0.AddMinutes(5), 1, 20.0), out var offline));
            Assert.IsTrue(b.TryBuild(Row(7, 0, 0, null, T0.AddMinutes(11), 1, 20.0), out var after));
            Assert.IsTrue(b.TryBuild(Row(8, 0, 0, null, T0.AddSeconds(-1), 1, 20.0), out var beforeAny));

            Assert.AreEqual("31-98", offline.Labels[1].DeviceId, "review of #123: measured before the move");
            Assert.AreEqual("31-50", after.Labels[1].DeviceId);
            Assert.IsNull(beforeAny.Labels);
        }

        [TestMethod]
        public void Builder_MalformedFields_AreSkipped_NotThrown_AndAnotherLoggersAssociationIsLeftOut()
        {
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(2, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S"), (2, "S")) });
            b.ApplyEvent(3, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = FlatHalf });
            var setup = LoggerSetup("21-337", ("31-98", "1"));
            ((JArray)setup["associations"]).Add(new JObject { ["deviceId"] = "99-1", ["loggerId"] = "21-400", ["batchChannels"] = "1,2" });
            b.ApplyEvent(4, "LoggerSetup", setup, new JValue("not a time"));
            b.ApplyEvent(5, "SensorRemoved", new JObject { ["sensorId"] = "31-98", ["loggerId"] = new JObject { ["x"] = 1 } });
            b.ApplyEvent(6, "SensorRemoved", new JObject { ["sensorId"] = new JArray() });
            b.ApplyEvent(7, "LoggerRemoved", new JObject { ["loggerId"] = 5 });

            Assert.IsTrue(b.TryBuild(Row(5, 0, 0, null, T0, 1, 20.0, 20.0), out var before));
            Assert.IsTrue(b.TryBuild(Row(8, 0, 0, null, T0, 1, 20.0, 20.0), out var after));
            Assert.AreEqual("31-98", before.Labels[1].DeviceId, "21-400's channel 1 is not 21-337's");
            Assert.IsFalse(before.Labels.ContainsKey(2), "nor its channel 2");
            Assert.AreEqual(0, after.Labels.Count, "a logger that is not text names none: as SessionState, the sensor leaves every logger");
        }

        [TestMethod]
        public void Builder_ASetupWithoutAssociations_LabelsFromItsSensors_AndASensorRemovedFromEveryLogger()
        {
            var b = new JournalReadingBuilder();
            b.ApplyEvent(1, "LoggerBound", new JObject { ["ref"] = 0, ["serial"] = "FLUKE,2625A", ["mabaId"] = "21-337" });
            b.ApplyEvent(2, "ScanConfig", new JObject { ["ver"] = 1, ["logger"] = 0, ["config"] = HydraConfig((1, "S"), (2, "S")) });
            b.ApplyEvent(3, "CertificateLoaded", new JObject { ["sensor"] = "S", ["certificate"] = FlatHalf });
            var setup = LoggerSetup(" 21-337 ", ("31-98", "1"), ("31-99", "2"));
            setup.Remove("associations");
            b.ApplyEvent(4, "LoggerSetup", setup);
            b.ApplyEvent(6, "SensorRemoved", new JObject { ["sensorId"] = "31-98" });
            b.ApplyEvent(8, "SensorRemoved", new JObject { ["sensorId"] = "not here" });
            b.ApplyEvent(9, "LoggerSetup", new JObject { ["loggerId"] = " " });

            Assert.IsTrue(b.TryBuild(Row(5, 0, 0, null, T0, 1, 20.0, 20.0), out var before));
            Assert.IsTrue(b.TryBuild(Row(7, 0, 0, null, T0, 1, 20.0, 20.0), out var after));
            Assert.AreEqual("31-98", before.Labels[1].DeviceId);
            Assert.AreEqual("31-98", before.Labels[1].BatchId, "the sensor is its own batch, as the app sends it");
            Assert.AreEqual("21-337", before.Labels[1].LoggerId);
            Assert.AreEqual("2", before.Labels[1].Resolution);
            CollectionAssert.AreEqual(new[] { 2 }, after.Labels.Keys.ToArray(), "no logger named: removed from every logger");
        }

        #endregion

        #region the per-client cursor

        private sealed class Sink : IJournalFeedSink
        {
            public readonly ConcurrentQueue<FeedReading> Readings = new ConcurrentQueue<FeedReading>();
            public readonly ConcurrentQueue<(string Session, long AfterSeq, bool Resumed)> Sessions = new ConcurrentQueue<(string, long, bool)>();
            public int PendingSends => 0;
            public void SessionStarted(string sessionId, long afterSeq, bool resumed) => Sessions.Enqueue((sessionId, afterSeq, resumed));
            public readonly ConcurrentQueue<(string Session, long Seq)> CaughtUps = new ConcurrentQueue<(string, long)>();
            public readonly ConcurrentQueue<string> EventTypes = new ConcurrentQueue<string>();
            public void Reading(FeedReading reading) => Readings.Enqueue(reading);
            public void BrowserEvent(string sessionId, long seq, JObject line) => EventTypes.Enqueue((string)line["type"]);
            public void CaughtUp(string sessionId, long seq) => CaughtUps.Enqueue((sessionId, seq));
        }

        /// <summary>A session with one logger, a flat +0.5 certificate on S and the configuration of channel 1.</summary>
        private static int StartLogger(SessionJournal j)
        {
            j.EnsureSession("test");
            int r = j.BindLogger("FLUKE,2625A", "Hydra2", "21-337");
            j.RecordCertificate("S", FlatHalf);
            j.RecordScanConfig(r, HydraConfig((1, "S")));
            return r;
        }

        private static void Scans(SessionJournal j, int r, int count, int start = 0)
        {
            for (int i = 0; i < count; i++)
            {
                j.RecordScan(r, null, T0.AddSeconds(30 * (start + i)), new List<double?> { 20.0 + start + i }, new Dictionary<int, string>());
            }
        }

        [TestMethod]
        public void Subscribe_FromZero_GetsEveryReadingInOrder_ThenTheLiveOnes()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 3);
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe(null, 0, sink))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Scans(j, r, 2, start: 3);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));

                        CollectionAssert.AreEqual(new[] { 19.5, 20.5, 21.5, 22.5, 23.5 }, sink.Readings.Select(x => x.Values[0]).ToArray());
                        var seqs = sink.Readings.Select(x => x.Seq).ToList();
                        CollectionAssert.AreEqual(seqs.OrderBy(s => s).ToList(), seqs, "oldest first");
                        Assert.AreEqual((j.SessionId, 0L, false), sink.Sessions.Single());
                    }
                }
            }
        }

        [TestMethod]
        public void ReplayedReadings_KeepTheSensorsOfTheirTime_LiveOnesAreLabelledFromTheConnection()
        {
            // the station clock: the setup is written before the scans it labels
            using (var j = new SessionJournal(_root, new FixedClock { Now = new DateTimeOffset(T0.AddSeconds(-5)) }))
            {
                int r = StartLogger(j);
                j.RecordBrowserEvent("s1", "LoggerSetup", LoggerSetup("21-337", ("31-98", "1")), out _, out _);
                Scans(j, r, 2);
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe(null, 0, sink))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Scans(j, r, 1, start: 2);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));

                        var readings = sink.Readings.ToList();
                        Assert.AreEqual(3, readings.Count);
                        Assert.AreEqual("31-98", readings[0].Labels[1].DeviceId);
                        Assert.AreEqual("31-98", readings[1].Labels[1].DeviceId);
                        Assert.IsNull(readings[2].Labels, "live: as before this change");
                    }
                }
            }
        }

        [TestMethod]
        public void Subscribe_AfterASeqOfTheOpenSession_ResumesThere()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 4);
                using (var feed = new JournalFeed(j))
                {
                    var all = new Sink();
                    using (feed.Subscribe(null, 0, all)) { Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10))); }
                    long second = all.Readings.ElementAt(1).Seq;

                    var sink = new Sink();
                    using (feed.Subscribe(j.SessionId, second, sink))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        CollectionAssert.AreEqual(new[] { 21.5, 22.5 }, sink.Readings.Select(x => x.Values[0]).ToArray());
                        Assert.AreEqual((j.SessionId, second, true), sink.Sessions.Single());
                    }
                }
            }
        }

        [TestMethod]
        public void Subscribe_WithAnotherSessionsSeq_StartsFromTheBeginningOfTheOpenOne()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 2);
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe("yesterday", 500, sink))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(2, sink.Readings.Count);
                        Assert.AreEqual((j.SessionId, 0L, false), sink.Sessions.Single());
                    }
                }
            }
        }

        [TestMethod]
        public void Subscribe_FromNow_SkipsWhatIsWritten_AndGetsTheNextOnes()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 3);
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe(null, -1, sink))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(0, sink.Readings.Count, "a page just opened is not replayed the session");
                        Scans(j, r, 1, start: 3);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));

                        Assert.AreEqual(22.5, sink.Readings.Single().Values[0], Tolerance);
                        var started = sink.Sessions.Single();
                        Assert.AreEqual(j.SessionId, started.Session);
                        Assert.AreEqual(sink.Readings.Single().Seq - 1, started.AfterSeq, "the cursor it starts from, for its next reconnect");
                    }
                }
            }
        }

        [TestMethod]
        public void Subscribe_OlderThanMemoryReaches_IsCaughtUpFromTheFiles()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j, recentLimit: 5))
            {
                int r = StartLogger(j);
                Scans(j, r, 25); // inside the 0..50 table: at exactly 50 the correction answers its deviation (see PR notes)

                var sink = new Sink();
                using (feed.Subscribe(null, 0, sink))
                {
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    Assert.AreEqual(25, sink.Readings.Count);
                    CollectionAssert.AreEqual(Enumerable.Range(0, 25).Select(i => 19.5 + i).ToArray(), sink.Readings.Select(x => x.Values[0]).ToArray());
                }
            }
        }

        #region MBA-1012 5d: a reload refills from a time; events read back without readings

        private sealed class FixedClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(T0);
        }

        /// <summary>CaughtUp goes out on the feed's thread just after its cursor moves, so an idle feed may not have sent it yet.</summary>
        private static int CaughtUpCount(Sink sink, int expected)
        {
            var until = DateTime.UtcNow.AddSeconds(10);
            while (sink.CaughtUps.Count < expected && DateTime.UtcNow < until) System.Threading.Thread.Sleep(10);
            return sink.CaughtUps.Count;
        }

        [TestMethod]
        public void Subscribe_FromTime_LeavesOutWhatWasWrittenBefore_ThenSaysCaughtUp_ThenGoesLive()
        {
            var clock = new FixedClock();
            using (var j = new SessionJournal(_root, clock))
            {
                int r = StartLogger(j);
                j.RecordBrowserEvent("e1", "CycleState", new JObject { ["cycleUid"] = "a" }, out _, out _); // stamped T0
                Scans(j, r, 4); // T0, +30 s, +60 s, +90 s
                clock.Now = new DateTimeOffset(T0.AddSeconds(70));
                j.RecordBrowserEvent("e2", "CycleState", new JObject { ["cycleUid"] = "a" }, out _, out _);
                long last = j.LastSeq;
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe("an old session", 3, sink, null, 0, T0.AddSeconds(45)))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        CollectionAssert.AreEqual(new[] { 21.5, 22.5 }, sink.Readings.Select(x => x.Values[0]).ToArray(),
                            "the scans at +60 s and +90 s; session and seq are not used");
                        CollectionAssert.AreEqual(new[] { "CycleState" }, sink.EventTypes.ToArray(), "only the event stamped after the time");
                        Assert.AreEqual((j.SessionId, 0L, false), sink.Sessions.Single());
                        Assert.AreEqual(1, CaughtUpCount(sink, 1));
                        Assert.AreEqual((j.SessionId, last), sink.CaughtUps.Single());

                        // live: sent whatever its time, and no second CaughtUp
                        j.RecordScan(r, null, T0, new List<double?> { 30.0 }, new Dictionary<int, string>());
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(29.5, sink.Readings.Last().Values[0], Tolerance);
                        Assert.AreEqual(1, sink.CaughtUps.Count);
                    }
                }
            }
        }

        [TestMethod]
        public void Subscribe_FromTime_OlderThanMemoryReaches_IsFilteredFromTheFilesToo()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j, recentLimit: 3))
            {
                int r = StartLogger(j);
                Scans(j, r, 10);
                var sink = new Sink();
                using (feed.Subscribe(null, -1, sink, null, 0, T0.AddSeconds(30 * 6)))
                {
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    CollectionAssert.AreEqual(new[] { 25.5, 26.5, 27.5, 28.5 }, sink.Readings.Select(x => x.Values[0]).ToArray());
                    Assert.AreEqual(1, CaughtUpCount(sink, 1));
                }
            }
        }

        [TestMethod]
        public void Subscribe_FromTime_InAnEmptySession_IsCaughtUpAtOnce_AndFromASeq_NeverSaysCaughtUp()
        {
            using (var j = new SessionJournal(_root))
            {
                j.EnsureSession("test");
                using (var feed = new JournalFeed(j))
                {
                    var fromTime = new Sink();
                    var fromSeq = new Sink();
                    using (feed.Subscribe(null, -1, fromTime, null, 0, T0))
                    using (feed.Subscribe(null, 0, fromSeq))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(1, CaughtUpCount(fromTime, 1));
                        Assert.AreEqual(0, fromSeq.CaughtUps.Count);
                    }
                }
            }
        }

        [TestMethod]
        public void Subscribe_FromTime_BeforeAnySession_SaysCaughtUpRightAfterTheSessionOpens_AndSendsAllOfIt()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j))
            {
                var sink = new Sink();
                using (feed.Subscribe(null, -1, sink, null, 0, T0.AddDays(1)))
                {
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    int r = StartLogger(j);
                    Scans(j, r, 2);
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));

                    Assert.AreEqual(1, CaughtUpCount(sink, 1), "review of #122: a page told fromTime was honoured gets its CaughtUp");
                    Assert.AreEqual((j.SessionId, 0L), sink.CaughtUps.Single(), "opened after the subscription: nothing in it is older");
                    Assert.AreEqual(2, sink.Readings.Count, "all of the new session, whatever the start time");
                }
            }
        }

        [TestMethod]
        public void Subscribe_FromTime_ANewSessionAfterTheCatchUp_DoesNotSayCaughtUpAgain()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 2);
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe(null, -1, sink, null, 0, T0))
                    {
                        Assert.AreEqual(1, CaughtUpCount(sink, 1));
                        j.CloseSession("test");
                        StartLogger(j);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(2, sink.Sessions.Count, "the new session is announced");
                        Assert.AreEqual(1, CaughtUpCount(sink, 2), "exactly once per subscription");
                    }
                }
            }
        }

        /// <summary>Records every call in order; writes more scans while it is told the session started.</summary>
        private sealed class OrderSink : IJournalFeedSink
        {
            public readonly ConcurrentQueue<string> Calls = new ConcurrentQueue<string>();
            public Action OnSessionStarted;
            public int PendingSends => 0;
            public void SessionStarted(string sessionId, long afterSeq, bool resumed)
            {
                Calls.Enqueue("session");
                OnSessionStarted?.Invoke();
                OnSessionStarted = null;
            }
            public void BrowserEvent(string sessionId, long seq, JObject line) => Calls.Enqueue("event " + seq);
            public void Reading(FeedReading reading) => Calls.Enqueue("reading " + reading.Seq);
            public void CaughtUp(string sessionId, long seq) => Calls.Enqueue("caughtUp " + seq);
        }

        [TestMethod]
        public void Subscribe_FromTime_CaughtUpComesBeforeTheFirstLiveLine_AndNamesTheLastReplayedSeq()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j, recentLimit: 1))
            {
                int r = StartLogger(j);
                Scans(j, r, 3);
                long replayUpTo = j.LastSeq;
                // Written once the pass has started and before it reads the files: the same batch then holds
                // the replay and these live lines.
                var sink = new OrderSink { OnSessionStarted = () => Scans(j, r, 2, start: 3) };
                using (feed.Subscribe(null, -1, sink, null, 0, T0))
                {
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    var calls = sink.Calls.ToList();
                    int caughtUp = calls.IndexOf("caughtUp " + replayUpTo);
                    Assert.IsTrue(caughtUp > 0, string.Join(", ", calls));
                    Assert.AreEqual(3, calls.Take(caughtUp).Count(c => c.StartsWith("reading", StringComparison.Ordinal)), "the replay before it");
                    Assert.AreEqual(2, calls.Skip(caughtUp).Count(c => c.StartsWith("reading", StringComparison.Ordinal)), "the live lines after it");
                }
            }
        }

        private sealed class CaughtUpThrowsSink : IJournalFeedSink
        {
            public readonly ConcurrentQueue<FeedReading> Readings = new ConcurrentQueue<FeedReading>();
            public int PendingSends => 0;
            public void SessionStarted(string sessionId, long afterSeq, bool resumed) { }
            public void BrowserEvent(string sessionId, long seq, JObject line) { }
            public void Reading(FeedReading reading) => Readings.Enqueue(reading);
            public void CaughtUp(string sessionId, long seq) => throw new InvalidOperationException("socket gone for a moment");
        }

        [TestMethod]
        public void ACaughtUpThatCannotBeSent_DoesNotStopTheLiveReadings()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                using (var feed = new JournalFeed(j))
                {
                    var sink = new CaughtUpThrowsSink();
                    using (feed.Subscribe(null, -1, sink, null, 0, T0))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Scans(j, r, 2);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(2, sink.Readings.Count);
                    }
                }
            }
        }

        [TestMethod]
        public void ReadEvents_ReturnsTheTypesAsked_InPages_WithoutReadings()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                for (int i = 0; i < 5; i++)
                {
                    j.RecordBrowserEvent("c" + i, "CycleState", new JObject { ["n"] = i }, out _, out _);
                    Scans(j, r, 1, start: i);
                }
                j.RecordBrowserEvent("d", "CycleDeleted", new JObject { ["cycleUid"] = "x" }, out _, out _);
                j.RecordBrowserEvent("w", "WizardContext", new JObject(), out _, out _);

                var types = new HashSet<string> { "CycleState", "CycleDeleted" };
                var first = j.ReadEvents(0, types, 4, 1024 * 1024, out var session, out var more, out var lastSeq);
                Assert.AreEqual(j.SessionId, session);
                CollectionAssert.AreEqual(new[] { 0, 1, 2, 3 }, first.Select(e => (int)e["data"]["n"]).ToArray());
                Assert.IsTrue(more);
                Assert.AreEqual((long)first.Last()["seq"], lastSeq);

                var rest = j.ReadEvents(lastSeq, types, 4, 1024 * 1024, out _, out more, out var end);
                CollectionAssert.AreEqual(new[] { "CycleState", "CycleDeleted" }, rest.Select(e => (string)e["type"]).ToArray());
                Assert.IsFalse(more);
                Assert.AreEqual((long)rest.Last()["seq"], end);

                Assert.AreEqual(0, j.ReadEvents(end, types, 4, 1024 * 1024, out _, out more, out var same).Count);
                Assert.IsFalse(more);
                Assert.AreEqual(end, same, "nothing new: the cursor stays");

                var bySize = j.ReadEvents(0, types, 100, 1, out _, out more, out _);
                Assert.AreEqual(1, bySize.Count, "one event always goes, even over the size");
                Assert.IsTrue(more);
            }
        }

        [TestMethod]
        public void ReadEvents_WithNoSessionOpen_IsEmpty()
        {
            using (var j = new SessionJournal(_root))
            {
                var none = j.ReadEvents(0, null, 10, 1000, out var session, out var more, out var lastSeq);
                Assert.AreEqual(0, none.Count);
                Assert.IsNull(session);
                Assert.IsFalse(more);
                Assert.AreEqual(0L, lastSeq);
            }
        }

        [TestMethod]
        public void FeedLines_UseTheReadingsOwnLabels_WhenItHasThem_ElseTheConnections()
        {
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            var server = new ServerCore();
            var com = new MockComLayer();
            var client = new WebSocketDeviceHost(new EventsBus(), com, "WS");
            server.RegisterWebSocketClient("WS", client);
            com.SimulateStringDataReceived("CMD:\"SensorsAssociation\", LoggerID:\"21-337\", DeviceID:\"31-50\", BatchID:\"31-50\", BatchChannels:\"1\", Units:\"Celsius\", Resolution:\"2\", SendData:\"true\"");

            FeedReading Reading(IReadOnlyDictionary<int, ChannelLabel> labels) => new FeedReading
            {
                Seq = 5,
                SessionId = "S",
                Serial = "FLUKE,2625A",
                Time = T0,
                Channels = new List<int> { 1 },
                Values = new List<double> { 20.5 },
                Labels = labels,
            };

            var then = server.BuildFeedLines(client, Reading(new Dictionary<int, ChannelLabel>
            {
                [1] = new ChannelLabel("31-98", "21-337", "31-98", "Celsius", "2"),
            })).Single();
            var now = server.BuildFeedLines(client, Reading(null)).Single();

            StringAssert.Contains(then, "DeviceID:\"31-98\"", "replayed: the sensor that was on channel 1 then");
            StringAssert.Contains(now, "DeviceID:\"31-50\"", "no labels of its own: this connection's association");
            StringAssert.Contains(then, "Seq:\"5\"");

            var reading = Reading(new Dictionary<int, ChannelLabel>());
            reading.MabaId = "21-337";
            var unnamed = server.BuildFeedLines(client, reading).Single();
            StringAssert.Contains(unnamed, "DeviceID:\"FLUKE,2625A\"", "review of #123: no sensor then - the logger itself, not 31-50");
            StringAssert.Contains(unnamed, "LoggerID:\"21-337\"");
        }

        [TestMethod]
        public void SessionState_ASensorRemovedWithAMalformedLogger_IsKeptWithoutStoppingTheSession()
        {
            using (var j = new SessionJournal(_root))
            {
                j.EnsureSession("test");
                j.RecordBrowserEvent("s1", "LoggerSetup", LoggerSetup("21-337", ("31-98", "1"), ("31-99", "2")), out _, out _);
                // journaled directly, as one written before ServerCore checked the field
                Assert.AreEqual(SessionJournal.BrowserEventResult.Saved,
                    j.RecordBrowserEvent("s2", "SensorRemoved", new JObject { ["sensorId"] = "31-98", ["loggerId"] = new JObject() }, out _, out _));
                var sensors = (JArray)j.GetSetup(out _).Single()["sensors"];
                Assert.AreEqual(1, sensors.Count, "taken as no logger named: removed from every logger");
            }
        }

        [TestMethod]
        public void ParseLocalTime_TakesAPlainTimeAsLocal_AndConvertsOneWithAnOffset()
        {
            Assert.AreEqual(new DateTime(2026, 12, 10, 8, 30, 0), ServerCore.ParseLocalTime("2026-12-10T08:30:00"));
            var utc = new DateTime(2026, 12, 10, 6, 30, 0, DateTimeKind.Utc);
            Assert.AreEqual(utc.ToLocalTime(), ServerCore.ParseLocalTime("2026-12-10T06:30:00Z"));
            Assert.IsNull(ServerCore.ParseLocalTime("yesterday"));
            Assert.IsNull(ServerCore.ParseLocalTime("  "));

            // as the envelope arrives: Newtonsoft has already made Dates of them
            var parsed = JObject.Parse("{\"a\":\"2026-12-10T08:30:00\",\"b\":\"2026-12-10T06:30:00Z\",\"c\":\"2026-12-10T08:30:00+02:00\"}");
            Assert.AreEqual(JTokenType.Date, parsed["a"].Type);
            Assert.AreEqual(new DateTime(2026, 12, 10, 8, 30, 0), ServerCore.ParseLocalTime(parsed["a"]));
            Assert.AreEqual(utc.ToLocalTime(), ServerCore.ParseLocalTime(parsed["b"]));
            Assert.AreEqual(new DateTimeOffset(2026, 12, 10, 8, 30, 0, TimeSpan.FromHours(2)).LocalDateTime, ServerCore.ParseLocalTime(parsed["c"]));
            Assert.IsNull(ServerCore.ParseLocalTime(new JValue(5)));
        }

        #endregion

        private sealed class ThrowingOnceSink : IJournalFeedSink
        {
            public readonly ConcurrentQueue<FeedReading> Readings = new ConcurrentQueue<FeedReading>();
            private int _calls;
            public int PendingSends => 0;
            public void SessionStarted(string sessionId, long afterSeq, bool resumed) { }
            public void BrowserEvent(string sessionId, long seq, JObject line) { }
            public void CaughtUp(string sessionId, long seq) { }
            public void Reading(FeedReading reading)
            {
                if (System.Threading.Interlocked.Increment(ref _calls) == 1) throw new InvalidOperationException("socket gone for a moment");
                Readings.Enqueue(reading);
            }
        }

        [TestMethod]
        public void AReadingThatCannotBeSent_IsPassedOver_AndTheFeedGoesOn()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j))
            {
                int r = StartLogger(j);
                var sink = new ThrowingOnceSink();
                using (feed.Subscribe(null, 0, sink))
                {
                    Scans(j, r, 3);
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    CollectionAssert.AreEqual(new[] { 20.5, 21.5 }, sink.Readings.Select(x => x.Values[0]).ToArray());
                }
            }
        }

        [TestMethod]
        public void HeldScansWrittenLate_AreNotSentAgainToABrowserThatHadThemLive_ButAreToOneThatComesLater()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j))
            {
                int r = StartLogger(j);
                var live = new Sink();
                using (feed.Subscribe(null, 0, live))
                {
                    long broadcastAt = SessionJournal.HoldStamp(); // the held scans went out on the plain broadcast here

                    // A browser that connects after that, but before the scans are written, did not get them.
                    var reconnected = new Sink();
                    using (feed.Subscribe(null, 0, reconnected))
                    {
                        using (SessionJournal.BackfillScope(broadcastAt))
                        {
                            Scans(j, r, 2);
                        }
                        Scans(j, r, 1, start: 2);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));

                        CollectionAssert.AreEqual(new[] { 21.5 }, live.Readings.Select(x => x.Values[0]).ToArray(), "had them live");
                        Assert.AreEqual(3, reconnected.Readings.Count, "subscribed after the broadcast: gets them from the journal");
                    }

                    var later = new Sink();
                    using (feed.Subscribe(null, 0, later))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(3, later.Readings.Count, "a browser that was not there gets the whole session");
                    }
                }
            }
        }

        [TestMethod]
        public void HeldScansWrittenLate_AreSkippedForAConnectionOpenBeforeTheBroadcast_EvenIfItSubscribedAfter()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j))
            {
                int r = StartLogger(j);
                long connectedAt = SessionJournal.HoldStamp(); // the page connects: plain readings from here
                long broadcastAt = SessionJournal.HoldStamp(); // a held scan goes out plain, before it subscribes
                var sink = new Sink();
                using (feed.Subscribe(null, 0, sink, null, connectedAt))
                {
                    using (SessionJournal.BackfillScope(broadcastAt))
                    {
                        Scans(j, r, 1);
                    }
                    Scans(j, r, 1, start: 1);
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    CollectionAssert.AreEqual(new[] { 20.5 }, sink.Readings.Select(x => x.Values[0]).ToArray(), "had the held one plain already");
                }
            }
        }

        [TestMethod]
        public void HeldScansWrittenLate_KeepTheirMarkOnDisk_SoACatchUpFromTheFilesSkipsThemToo()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j, recentLimit: 2))
            {
                int r = StartLogger(j);
                var live = new Sink();
                using (feed.Subscribe(null, 0, live))
                {
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    long broadcastAt = SessionJournal.HoldStamp();
                    using (SessionJournal.BackfillScope(broadcastAt))
                    {
                        Scans(j, r, 3);
                    }
                    Scans(j, r, 3, start: 3);

                    // A browser that had them live and catches up from the files (memory holds 2 lines).
                    var resumed = new Sink();
                    using (feed.Subscribe(j.SessionId, 0, resumed))
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    }
                    CollectionAssert.AreEqual(new[] { 22.5, 23.5, 24.5 }, live.Readings.Select(x => x.Values[0]).ToArray());
                    Assert.AreEqual(6, resumed.Readings.Count, "subscribed after the broadcast, from the files: all of them");
                    CollectionAssert.AreEqual(new[] { broadcastAt, broadcastAt, broadcastAt, 0L, 0L, 0L }, resumed.Readings.Select(x => x.HeldAt).ToArray(),
                        "the fed copy of a held scan carries its stamp, so the browser knows it from the plain copy");

                    var row = (JArray)SessionJournal.ParseLine(JournalLine.Verify(j.ReadSince(0).First(l => l.StartsWith("[", StringComparison.Ordinal))));
                    Assert.AreEqual(broadcastAt, (long)row[8], "a held scan's row keeps its broadcast stamp");
                }
            }
        }

        [TestMethod]
        public void HeldScansWrittenLate_FromTheFiles_AreSkippedForASubscriptionOlderThanTheBroadcast()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 1);
                using (var feed = new JournalFeed(j, recentLimit: 1))
                {
                    var sink = new Sink();
                    // Subscribed before the broadcast. With one line of memory it reads most of them from the files.
                    using (feed.Subscribe(j.SessionId, 0, sink))
                    {
                        long broadcastAt = SessionJournal.HoldStamp();
                        using (SessionJournal.BackfillScope(broadcastAt))
                        {
                            Scans(j, r, 3, start: 1);
                        }
                        Scans(j, r, 2, start: 4);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        CollectionAssert.AreEqual(new[] { 19.5, 23.5, 24.5 }, sink.Readings.Select(x => x.Values[0]).ToArray());
                    }
                }
            }
        }

        [TestMethod]
        public void Resume_BeyondWhatTheSessionHolds_StartsAtItsLastSeq_SoNothingNewIsSkipped()
        {
            using (var j = new SessionJournal(_root))
            {
                int r = StartLogger(j);
                Scans(j, r, 2);
                long last = j.LastSeq;
                using (var feed = new JournalFeed(j))
                {
                    var sink = new Sink();
                    using (feed.Subscribe(j.SessionId, last + 50, sink)) // the crash lost lines this browser saw
                    {
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(last, sink.Sessions.Single().AfterSeq);
                        Scans(j, r, 1, start: 5);
                        Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                        Assert.AreEqual(24.5, sink.Readings.Single().Values[0], Tolerance);
                    }
                }
            }
        }

        [TestMethod]
        public void SessionClosed_ASubscriberOlderThanMemory_WaitsInsteadOfSpinning()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j, recentLimit: 2))
            {
                int r = StartLogger(j);
                Scans(j, r, 10);
                j.CloseSession("done");
                var sink = new Sink();
                var reads = 0;
                using (feed.Subscribe(null, 0, sink))
                {
                    var process = System.Diagnostics.Process.GetCurrentProcess();
                    var cpuBefore = process.TotalProcessorTime;
                    System.Threading.Thread.Sleep(1500);
                    process.Refresh();
                    var cpu = process.TotalProcessorTime - cpuBefore;
                    reads = sink.Readings.Count;
                    Assert.IsTrue(cpu < TimeSpan.FromMilliseconds(900), "the pump spun: " + cpu.TotalMilliseconds + " ms CPU in 1.5 s");
                }
                Assert.AreEqual(0, reads, "a closed session has nothing more to send");
            }
        }

        [TestMethod]
        public void NewSession_RestartsTheCursorAndSaysSo()
        {
            using (var j = new SessionJournal(_root))
            using (var feed = new JournalFeed(j))
            {
                int r = StartLogger(j);
                Scans(j, r, 2);
                var sink = new Sink();
                using (feed.Subscribe(null, 0, sink))
                {
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));
                    var first = j.SessionId;
                    j.CloseSession("done");
                    System.Threading.Thread.Sleep(1100); // the session id has one-second resolution
                    int r2 = StartLogger(j);
                    Scans(j, r2, 1, start: 7);
                    Assert.IsTrue(feed.WaitIdle(TimeSpan.FromSeconds(10)));

                    Assert.AreNotEqual(first, j.SessionId);
                    Assert.AreEqual((j.SessionId, 0L, false), sink.Sessions.Last());
                    Assert.AreEqual(26.5, sink.Readings.Last().Values[0], Tolerance);
                    Assert.AreEqual(j.SessionId, sink.Readings.Last().SessionId);
                }
            }
        }

        #endregion

        #region end to end: the live path and the feed give the same numbers

        private static readonly Regex ChannelValue = new Regex("Channel:\"(\\d+)\", Value:\"([^\"]+)\"");

        [TestMethod]
        public void SubscribedBrowser_GetsTheLiveNumbersWithSeq_AndNotTheBroadcastToo()
        {
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            var server = new ServerCore();
            var journal = server.StartJournal(_root);
            try
            {
                var link = new MockComLayer();
                var fluke = new HardwareDeviceHost(server.MainEventsBus, link, new DeviceSettings());
                fluke.InitSessions();
                var idn = System.Text.Encoding.ASCII.GetBytes("FLUKE,2625A\r\n");
                link.SimulateDataReceived(idn, 0, idn.Length);
                var blCore = new Hydra2BLCore();
                blCore.Start(server);
                Assert.IsTrue(blCore.OnDeviceConnetion(fluke));
                var bl = new PrivateObject(fluke.BL);
                bl.Invoke("OnCreateStates");
                var repository = (CalibrationRepository)new PrivateObject(bl.GetField("HC")).GetField("_repository");
                repository.SetCorrectionValues("31-98", Rows(Table31_98));
                bl.Invoke("JournalCertificateOf", "31-98");

                var plain = new MockComLayer();
                var fed = new MockComLayer();
                server.RegisterWebSocketClient("plain", new WebSocketDeviceHost(new EventsBus(), plain, "plain"));
                server.RegisterWebSocketClient("fed", new WebSocketDeviceHost(new EventsBus(), fed, "fed"));
                foreach (var client in new[] { plain, fed })
                {
                    client.SimulateStringDataReceived("CMD:\"LoggerConfiguration\", LoggerID:\"21-337\", Rate:\"slow\", Interval:\"30\", BatchChannels:\"11,12\", DeviceID:\"0\"");
                    client.SimulateStringDataReceived("CMD:\"SensorsAssociation\", LoggerID:\"21-337\", DeviceID:\"31-98\", BatchID:\"31-98\", BatchChannels:\"11,12\", Units:\"Celsius\", Resolution:\"2\", SendData:\"true\"");
                }
                // The re-init a new channel list brings programs 11, 12 into the logger.
                bl.Invoke("OnCreateStates");
                bl.Invoke("JournalCertificateOf", "31-98");
                fed.SimulateStringDataReceived("{\"op\":\"Subscribe\",\"session\":null,\"fromSeq\":0}");

                var entry = new LogsResponse(true, LogsRequest.LogCommands.GetLogs);
                entry.Measurements.AddRange(new[] { 22.1, 22.2 });
                bl.Invoke("BroadcastEntry", entry);
                Assert.IsTrue(server.JournalFeed.WaitIdle(TimeSpan.FromSeconds(10)));

                var plainLines = plain.SentStrings.Where(l => l.StartsWith("CMD:\"LoggerData\"", StringComparison.Ordinal)).ToList();
                var fedLines = fed.SentStrings.Where(l => l.StartsWith("CMD:\"LoggerData\"", StringComparison.Ordinal)).ToList();

                Assert.AreEqual(1, plainLines.Count, "a browser that did not subscribe gets the plain line");
                StringAssert.Contains(plainLines[0], "Session:\"" + journal.SessionId + "\"", "the plain line says where the reading is in the journal too");
                var plainSeq = Regex.Match(plainLines[0], "Seq:\"([0-9]+)\"").Groups[1].Value;
                StringAssert.Contains(fedLines.Single(), "Seq:\"" + plainSeq + "\"", "the same reading, the same seq on both paths");
                Assert.AreEqual(1, fedLines.Count, "the subscribed browser gets it once, from the journal");
                StringAssert.Contains(fedLines[0], "Seq:\"");
                StringAssert.Contains(fedLines[0], "Session:\"" + journal.SessionId + "\"");

                string Values(string line) => string.Join(",", ChannelValue.Matches(line).Cast<Match>().Select(m => m.Groups[1].Value + "=" + m.Groups[2].Value));
                Assert.AreEqual(Values(plainLines[0]), Values(fedLines[0]), "the same channels and the same numbers, digit for digit");
                StringAssert.Contains(fedLines[0], "DeviceID:\"31-98\"", "labelled with the browser's own association");

                var subscribed = fed.SentStrings.First(l => l.StartsWith("{", StringComparison.Ordinal));
                Assert.AreEqual("Subscribed", (string)JObject.Parse(subscribed)["op"]);
            }
            finally
            {
                server.Stop();
            }
        }

        #endregion

        #region the envelope

        [TestMethod]
        public void Envelope_OnlyAnObjectWithOpAndNoCmd_TheJsonShapedCmdLinesStayOnTheOldParser()
        {
            var host = new WebSocketDeviceHost(new EventsBus(), new MockComLayer(), "c");
            var handled = new List<string>();
            host.EnvelopeHandler = (h, m) => handled.Add((string)m["op"]);

            Assert.IsFalse(host.TryHandleEnvelope("{\"CMD\":\"Status\",\"Value\":\"Start\",\"op\":\"x\"}"));
            Assert.IsFalse(host.TryHandleEnvelope("CMD:\"Status\", Value:\"Start\""));
            Assert.IsFalse(host.TryHandleEnvelope("{not json"));
            Assert.IsFalse(host.TryHandleEnvelope("{\"op\":5}"));
            Assert.IsTrue(host.TryHandleEnvelope("  {\"op\":\"Subscribe\",\"fromSeq\":0}"));
            CollectionAssert.AreEqual(new[] { "Subscribe" }, handled);
        }

        [TestMethod]
        public void HandOver_EachReadingGoesOneWayOnly_ByWhereTheFeedStarted()
        {
            var host = new WebSocketDeviceHost(new EventsBus(), new MockComLayer(), "c");
            Common.HardwarePacket Packet(bool inJournal, long seq, string session) =>
                new Common.HardwarePacket("E,X,1,20", false) { InJournal = inJournal, JournalSeq = seq, JournalSession = session };

            Assert.IsFalse(host.FeedSends(Packet(true, 7, "S")), "not subscribed: the plain broadcast");

            host.SetJournalSubscription(new MemoryStream(), "S", 10);
            Assert.IsFalse(host.FeedSends(Packet(true, 10, "S")), "written before the subscription: the feed never sends it");
            Assert.IsTrue(host.FeedSends(Packet(true, 11, "S")), "after the start point: the feed sends it");
            Assert.IsTrue(host.FeedSends(Packet(true, 3, "T")), "another session: the feed restarts at 0 and sends it");
            Assert.IsTrue(host.FeedSends(Packet(true, 0, null)), "held for a session: the feed sends it once written");
            Assert.IsFalse(host.FeedSends(Packet(false, 0, null)), "not in the journal: the plain broadcast");

            host.SetJournalSubscription(null);
            Assert.IsFalse(host.FeedSends(Packet(true, 11, "S")));
        }

        [TestMethod]
        public void Subscribe_WithoutAJournal_SaysSo_AndUnknownOpsAreAnswered()
        {
            var server = new ServerCore();
            var client = new MockComLayer();
            var host = new WebSocketDeviceHost(new EventsBus(), client, "c");
            server.RegisterWebSocketClient("c", host);

            client.SimulateStringDataReceived("{\"op\":\"Subscribe\",\"fromSeq\":0}");
            client.SimulateStringDataReceived("{\"op\":\"Nope\"}");

            var replies = client.SentStrings.Select(JObject.Parse).ToList();
            Assert.AreEqual("Subscribed", (string)replies[0]["op"]);
            Assert.AreEqual(false, (bool)replies[0]["journal"]);
            Assert.IsFalse(host.JournalSubscribed);
            Assert.AreEqual("Error", (string)replies[1]["op"]);
        }

        [TestMethod]
        public void GetStation_AnswersThePcName_WithoutAJournal()
        {
            // MBA-1122: the app keys a serial logger's COM port by this name
            var server = new ServerCore();
            var client = new MockComLayer();
            var host = new WebSocketDeviceHost(new EventsBus(), client, "c");
            server.RegisterWebSocketClient("c", host);

            client.SimulateStringDataReceived("{\"op\":\"GetStation\"}");

            var reply = JObject.Parse(client.SentStrings.Single());
            Assert.AreEqual("Station", (string)reply["op"]);
            Assert.AreEqual(Environment.MachineName, (string)reply["name"]);
            Assert.IsFalse(host.JournalSubscribed);
        }

        #endregion
    }
}
