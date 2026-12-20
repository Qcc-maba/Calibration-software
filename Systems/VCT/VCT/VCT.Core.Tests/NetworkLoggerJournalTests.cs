using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Maba.VCT.ComLayer;
using Maba.VCT.Core.Journal;
using Maba.VCT.Core.Settings;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1096: the station journal records which network loggers the station dials (the list from the database,
    /// MBA-1071) and when their links open, drop or cannot be reached. The list usually loads before any session is
    /// open, so each session starts with what the run knows.
    /// </summary>
    [TestClass]
    public class NetworkLoggerJournalTests
    {
        private sealed class TestClock : IJournalClock
        {
            public DateTimeOffset Now { get; set; } = new DateTimeOffset(2026, 12, 20, 8, 0, 0, TimeSpan.FromHours(2));
        }

        private const string A = "a@mba.co.il";

        private string _root;
        private TestClock _clock;

        [TestInitialize]
        public void Init()
        {
            _root = Path.Combine(Path.GetTempPath(), "mba1096-journal-" + Guid.NewGuid().ToString("N"));
            _clock = new TestClock();
        }

        [TestCleanup]
        public void Cleanup()
        {
            try { Directory.Delete(_root, true); } catch { }
        }

        private SessionJournal NewJournal()
        {
            return new SessionJournal(_root, _clock, _ => 100L * 1024 * 1024 * 1024);
        }

        private static NetworkLoggerList List(long version, string why, params string[] mabaAtEndpoint)
        {
            var entries = mabaAtEndpoint.Select(x =>
            {
                var parts = x.Split(' ');
                var colon = parts[1].LastIndexOf(':');
                return new NetworkLoggerEntry(parts[0], parts[1].Substring(0, colon), int.Parse(parts[1].Substring(colon + 1)));
            });
            return new NetworkLoggerList(version, A, why, entries);
        }

        private static readonly NetworkLink Logger83 = new NetworkLink(NetworkLink.SourceDatabase, "31-83", null, "10.3.3.43", 3490);
        private static readonly NetworkLink Bench = new NetworkLink(NetworkLink.SourceConfig, null, "Bench DMM", "10.3.3.50", 5025);

        private static List<JObject> Events(SessionJournal j, string type = null)
        {
            var all = j.ReadEvents(0, null, 10000, 16 * 1024 * 1024, out _, out _, out _);
            return all.Where(e => type == null || (string)e["type"] == type).ToList();
        }

        private static JObject Data(JObject evt) => (JObject)evt["data"];

        // ---- the list ----

        [TestMethod]
        public void AListLoadedBeforeAnySessionIsWrittenWhenTheSessionStarts()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                Assert.IsNull(j.SessionId, "the list opens no session");

                j.EnsureSession("scan");

                var events = Events(j);
                Assert.AreEqual("SessionStarted", (string)events[0]["type"]);
                Assert.AreEqual("NetworkLoggers", (string)events[1]["type"]);
                var data = Data(events[1]);
                Assert.AreEqual("sessionStart", (string)data["why"]);
                Assert.AreEqual(A, (string)data["calibrator"]);
                var logger = (JObject)((JArray)data["loggers"]).Single();
                Assert.AreEqual("31-83", (string)logger["mabaId"]);
                Assert.AreEqual("10.3.3.43", (string)logger["host"]);
                Assert.AreEqual(3490, (int)logger["port"]);
                Assert.IsFalse((bool)logger["connected"]);
                Assert.IsNull(data["leftList"], "a session start lists the loggers, not the change");
            }
        }

        [TestMethod]
        public void NothingKnownWritesNothingAtTheSessionStart()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");

                Assert.AreEqual(0, Events(j, "NetworkLoggers").Count);
            }
        }

        [TestMethod]
        public void AChangeWhileASessionIsOpenIsWrittenAtOnceWithTheLoggersThatLeft()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490", "31-80 10.3.3.42:3490"));
                j.EnsureSession("scan");
                j.RecordNetworkLinkOpened(Logger83, 0);

                j.RecordNetworkLoggers(new NetworkLoggerList(2, A, NetworkLoggerList.WhyList,
                    new[] { new NetworkLoggerEntry("31-80", "10.3.3.42", 3490) },
                    new[] { "logger 31-81: address 'x' is not host:port - not dialled" }, new[] { "31-83" }));

                var last = Events(j, "NetworkLoggers").Last();
                var data = Data(last);
                Assert.AreEqual("list", (string)data["why"]);
                Assert.AreEqual("31-80", (string)((JArray)data["loggers"]).Single()["mabaId"]);
                var left = (JObject)((JArray)data["leftList"]).Single();
                Assert.AreEqual("31-83", (string)left["mabaId"]);
                Assert.IsTrue((bool)left["connected"], "its link stays open until it drops");
                StringAssert.Contains((string)((JArray)data["skipped"]).Single(), "31-81");
                var other = (JObject)((JArray)data["otherLinks"]).Single();
                Assert.AreEqual("31-83", (string)other["mabaId"]);
            }
        }

        [TestMethod]
        public void AFailedLoadIsWrittenWithItsError()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");

                j.RecordNetworkLoggers(new NetworkLoggerList(1, A, NetworkLoggerList.WhyLoadFailed, null, null, new[] { "31-83" }, "timeout"));

                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.AreEqual("loadFailed", (string)data["why"]);
                Assert.AreEqual("timeout", (string)data["error"]);
                Assert.AreEqual(0, ((JArray)data["loggers"]).Count);
                Assert.IsFalse((bool)((JArray)data["leftList"]).Single()["connected"]);
            }
        }

        [TestMethod]
        public void AnOlderOrTheSameListIsIgnored()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");
                j.RecordNetworkLoggers(List(2, NetworkLoggerList.WhyList, "31-80 10.3.3.42:3490"));

                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                j.RecordNetworkLoggers(List(2, NetworkLoggerList.WhyList, "31-80 10.3.3.42:3490"));
                j.RecordNetworkLoggers(null);

                Assert.AreEqual(1, Events(j, "NetworkLoggers").Count);
            }
        }

        [TestMethod]
        public void ASessionResumedAfterARestartRecordsThisRunsList()
        {
            string id;
            using (var j = NewJournal())
            {
                id = j.EnsureSession("scan");
            }

            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));

                Assert.AreEqual(id, j.OpenLatest());

                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.AreEqual("resumed", (string)data["why"]);
            }
        }

        [TestMethod]
        public void TheNextSessionAfterACarriedCloseStartsWithTheList()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                var first = j.EnsureSession("scan");

                j.CloseSession("all reports sent", carryLoggers: true);

                Assert.AreNotEqual(first, j.SessionId);
                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.AreEqual("sessionStart", (string)data["why"]);
            }
        }

        // ---- the links ----

        [TestMethod]
        public void ALinkOpenedBeforeAnySessionShowsAsConnectedWhenItStarts()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                j.RecordNetworkLinkOpened(Logger83, 0);
                j.RecordNetworkLinkOpened(Bench, 0);
                Assert.IsNull(j.SessionId);

                j.EnsureSession("scan");

                Assert.AreEqual(0, Events(j, "NetworkLoggerConnected").Count, "only the session start records it");
                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.IsTrue((bool)((JArray)data["loggers"]).Single()["connected"]);
                var other = (JObject)((JArray)data["otherLinks"]).Single();
                Assert.AreEqual("config", (string)other["source"]);
                Assert.AreEqual("Bench DMM", (string)other["name"]);
                Assert.IsNull(other["mabaId"]);
            }
        }

        [TestMethod]
        public void OnlyOpenLinksAreWrittenWhenNoListWasLoaded()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLinkOpened(Bench, 0);

                j.EnsureSession("scan");

                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.AreEqual(JTokenType.Null, data["calibrator"].Type);
                Assert.AreEqual(0, ((JArray)data["loggers"]).Count);
                Assert.AreEqual(1, ((JArray)data["otherLinks"]).Count);
            }
        }

        [TestMethod]
        public void AnOpenAndADropInASessionAreWrittenWithTheFailuresBeforeAndTheTimeUp()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");

                j.RecordNetworkLinkOpened(Logger83, 3);
                _clock.Now = _clock.Now.AddMinutes(5);
                j.RecordNetworkLinkClosed(Logger83, "closed");

                var opened = Data(Events(j, "NetworkLoggerConnected").Single());
                Assert.AreEqual("db", (string)opened["source"]);
                Assert.AreEqual("31-83", (string)opened["mabaId"]);
                Assert.AreEqual("10.3.3.43", (string)opened["host"]);
                Assert.AreEqual(3490, (int)opened["port"]);
                Assert.AreEqual(3, (int)opened["afterFailures"]);

                var dropped = Data(Events(j, "NetworkLoggerDropped").Single());
                Assert.AreEqual("closed", (string)dropped["reason"]);
                Assert.AreEqual(300L, (long)dropped["upSeconds"]);
            }
        }

        [TestMethod]
        public void AFirstOpenHasNoFailureCountAndADropOfAnUnknownLinkNoTimeUp()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");

                j.RecordNetworkLinkOpened(Bench, 0);
                j.RecordNetworkLinkClosed(Logger83, "closed");

                Assert.IsNull(Data(Events(j, "NetworkLoggerConnected").Single())["afterFailures"]);
                Assert.IsNull(Data(Events(j, "NetworkLoggerDropped").Single())["upSeconds"]);
            }
        }

        [TestMethod]
        public void ALinkThatDroppedBeforeTheSessionIsNotListedAsConnected()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                j.RecordNetworkLinkOpened(Logger83, 0);
                j.RecordNetworkLinkClosed(Logger83, "closed");

                j.EnsureSession("scan");

                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.IsFalse((bool)((JArray)data["loggers"]).Single()["connected"]);
                Assert.IsNull(data["otherLinks"]);
                Assert.AreEqual(0, Events(j, "NetworkLoggerDropped").Count);
            }
        }

        [TestMethod]
        public void AnUnreachableLoggerIsWrittenOnlyInAnOpenSession()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLinkUnreachable(Logger83, "no answer");
                j.EnsureSession("scan");
                j.RecordNetworkLinkUnreachable(Logger83, "no answer within 3000 ms");

                var data = Data(Events(j, "NetworkLoggerUnreachable").Single());
                Assert.AreEqual("31-83", (string)data["mabaId"]);
                Assert.AreEqual("no answer within 3000 ms", (string)data["error"]);
            }
        }

        [TestMethod]
        public void AFailureBeforeAnySessionIsListedAtTheSessionStartUntilTheLinkOpens()
        {
            // review of #147: a logger off since start-up fails before any session is open
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                j.RecordNetworkLinkUnreachable(Logger83, "no answer");
                j.RecordNetworkLinkUnreachable(Bench, "refused");

                j.EnsureSession("scan");

                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.AreEqual("no answer", (string)((JArray)data["loggers"]).Single()["unreachable"]);
                var bench = (JObject)((JArray)data["unreachableLinks"]).Single();
                Assert.AreEqual("Bench DMM", (string)bench["name"]);
                Assert.AreEqual("refused", (string)bench["error"]);

                j.RecordNetworkLinkOpened(Logger83, 4);
                j.RecordNetworkLoggers(List(2, NetworkLoggerList.WhyList, "31-83 10.3.3.43:3490"));

                var after = Data(Events(j, "NetworkLoggers").Last());
                Assert.IsNull(((JArray)after["loggers"]).Single()["unreachable"], "it opened since");
                Assert.IsTrue((bool)((JArray)after["loggers"]).Single()["connected"]);
            }
        }

        [TestMethod]
        public void AnUnreachableLoggerThatLeftTheListIsForgotten()
        {
            // review of #147 (round 2): it is no longer dialled, so it never opens to clear itself
            using (var j = NewJournal())
            {
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                j.RecordNetworkLinkUnreachable(Logger83, "no answer");
                j.RecordNetworkLinkUnreachable(Bench, "refused");

                j.RecordNetworkLoggers(List(2, NetworkLoggerList.WhyCalibrator, "31-80 10.3.3.42:3490"));
                j.EnsureSession("scan");

                var data = Data(Events(j, "NetworkLoggers").Single());
                Assert.IsNull(((JArray)data["loggers"]).Single()["unreachable"]);
                var still = (JObject)((JArray)data["unreachableLinks"]).Single();
                Assert.AreEqual("config", (string)still["source"], "a VCT.json tunnel is still dialled");
            }
        }

        [TestMethod]
        public void AFailureOfALoggerNoLongerListedIsNeitherKeptNorWritten()
        {
            // review of #147 (round 3): a dial taken before the list changed fails after it
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");
                j.RecordNetworkLoggers(List(1, NetworkLoggerList.WhyCalibrator, "31-80 10.3.3.42:3490"));

                j.RecordNetworkLinkUnreachable(Logger83, "no answer");
                j.RecordNetworkLinkUnreachable(Bench, "refused"); // a VCT.json tunnel is always dialled

                Assert.AreEqual("Bench DMM", (string)Data(Events(j, "NetworkLoggerUnreachable").Single())["name"]);
                j.RecordNetworkLoggers(List(2, NetworkLoggerList.WhyList, "31-80 10.3.3.42:3490", "31-81 10.3.3.40:3490"));
                var data = Data(Events(j, "NetworkLoggers").Last());
                Assert.AreEqual("Bench DMM", (string)((JArray)data["unreachableLinks"]).Single()["name"], "31-83 was never kept");
            }
        }

        [TestMethod]
        public void OnlyAFailureIsEnoughToWriteAtTheSessionStart()
        {
            using (var j = NewJournal())
            {
                j.RecordNetworkLinkUnreachable(Bench, "refused");

                j.EnsureSession("scan");

                Assert.AreEqual(1, Events(j, "NetworkLoggers").Count);
            }
        }

        [TestMethod]
        public void NoLinkIsNothing()
        {
            using (var j = NewJournal())
            {
                j.EnsureSession("scan");

                j.RecordNetworkLinkOpened(null, 0);
                j.RecordNetworkLinkClosed(null, "closed");
                j.RecordNetworkLinkUnreachable(null, "x");

                Assert.AreEqual(1, Events(j).Count, "SessionStarted only");
            }
        }

        [TestMethod]
        public void ABrowserCannotWriteTheNetworkEvents()
        {
            foreach (var type in new[] { "NetworkLoggers", "NetworkLoggerConnected", "NetworkLoggerDropped", "NetworkLoggerUnreachable" })
            {
                Assert.IsTrue(SessionJournal.VctEventTypes.Contains(type), type);
            }
        }

        // ---- NetworkLink ----

        [TestMethod]
        public void ALinkKnowsADatabaseLoggerFromAHandWrittenTunnel()
        {
            var db = DatabaseTunnels.Replace(null, new[] { new KeyValuePair<string, string>("31-83", "10.3.3.43:3490") }).Single();
            var link = NetworkLink.Of(db);
            Assert.AreEqual(NetworkLink.SourceDatabase, link.Source);
            Assert.AreEqual("31-83", link.MabaId);
            Assert.IsNull(link.Name);
            Assert.AreEqual("10.3.3.43:3490", link.Endpoint);

            var config = NetworkLink.Of(new Tunnel { Name = "DB lookalike", TcpClientAddress = " 10.3.3.50 ", TcpClientPort = 5025 });
            Assert.AreEqual(NetworkLink.SourceConfig, config.Source);
            Assert.IsNull(config.MabaId);
            Assert.AreEqual("DB lookalike", config.Name);
            Assert.AreEqual("10.3.3.50:5025", config.Endpoint);

            Assert.IsNull(NetworkLink.Of(new Tunnel { Name = "COM", SerialPortName = "COM3" }), "not a network tunnel");
            Assert.IsNull(NetworkLink.Of(null));
        }

        [TestMethod]
        public void ADatabaseTunnelWhoseNameLostThePrefixDoesNotBreakTheList()
        {
            // review of #147: a DB tunnel is known by the object, so its name may not start with "DB "
            var db = DatabaseTunnels.Replace(null, new[] { new KeyValuePair<string, string>("31-83", "10.3.3.43:3490") }).Single();
            db.Name = "renamed";
            Assert.AreEqual("renamed", NetworkLink.Of(db).MabaId);

            db.Name = null;
            Assert.AreEqual("", DatabaseTunnels.MabaIdOf(db));
            Assert.AreEqual("", NetworkLink.Of(db).MabaId);
            Assert.AreEqual("", DatabaseTunnels.MabaIdOf(null));

            var signedIn = A;
            var loads = new NetworkLoggerLoads(() => signedIn, null);
            var settings = new VCTSettings { Tunnels = new[] { db } };
            Assert.IsTrue(loads.Loaded(settings, A, new[] { new KeyValuePair<string, string>("31-80", "10.3.3.42:3490") }));
            Assert.AreEqual("31-80", loads.Current.Loggers.Single().MabaId);
        }

        // ---- ServerCore ----

        [TestMethod]
        public void TheServerKeepsTheNewestListAndHandsItToTheJournal()
        {
            var server = new ServerCore();
            try
            {
                server.NetworkLoggersChanged(List(2, NetworkLoggerList.WhyList, "31-80 10.3.3.42:3490"));
                server.NetworkLoggersChanged(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                server.NetworkLoggersChanged(null);
                Assert.AreEqual(2L, server.NetworkLoggers.Version, "an older list handed over late is ignored");

                var journal = server.StartJournal(_root);
                journal.EnsureSession("scan");
                var started = Data(Events(journal, "NetworkLoggers").Single());
                Assert.AreEqual("31-80", (string)((JArray)started["loggers"]).Single()["mabaId"]);

                server.NetworkLoggersChanged(List(3, NetworkLoggerList.WhyList));
                Assert.AreEqual("list", (string)Data(Events(journal, "NetworkLoggers").Last())["why"]);
            }
            finally
            {
                server.Stop();
            }
        }

        [TestMethod]
        public void ALoggerThatLeftTheListStartsItsFailureCountAgain()
        {
            // review of #147 (round 2): back in the list and still off, its first failure is journaled again
            var server = new ServerCore();
            var failures = (System.Collections.Concurrent.ConcurrentDictionary<string, int>)new PrivateObject(server).GetField("_tcpConnectFailures");
            failures["10.3.3.43:3490"] = 7;
            failures["10.3.3.42:3490"] = 2;

            server.NetworkLoggersChanged(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490", "31-80 10.3.3.42:3490"));
            Assert.AreEqual(2, failures.Count, "the first list removes nothing");

            server.NetworkLoggersChanged(List(2, NetworkLoggerList.WhyList, "31-80 10.3.3.42:3490"));

            Assert.IsFalse(failures.ContainsKey("10.3.3.43:3490"));
            Assert.AreEqual(2, failures["10.3.3.42:3490"], "a logger still listed keeps its run");
        }

        [TestMethod]
        public void AFailedDialOfALoggerThatLeftTheListIsNeitherCountedNorJournaled()
        {
            // review of #147 (round 3): the rediscovery pass took 31-83's tunnel, the list dropped it during the connect
            // timeout, then the connect failed
            var server = new ServerCore();
            try
            {
                var journal = server.StartJournal(_root);
                journal.EnsureSession("scan");
                var tunnel = DatabaseTunnels.Replace(null, new[] { new KeyValuePair<string, string>("31-83", "10.3.3.43:3490") }).Single();
                server.NetworkLoggersChanged(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
                server.NetworkLoggersChanged(List(2, NetworkLoggerList.WhyList, "31-80 10.3.3.42:3490"));
                var failures = (System.Collections.Concurrent.ConcurrentDictionary<string, int>)new PrivateObject(server).GetField("_tcpConnectFailures");
                failures["10.3.3.43:3490"] = 1; // what OpenTcpInstrument counted just before

                Assert.IsFalse(server.NetworkTunnelStillListed(tunnel));
                server.NetworkLinkFailed(tunnel, 1, "no answer");

                Assert.AreEqual(0, Events(journal, "NetworkLoggerUnreachable").Count);
                Assert.IsFalse(failures.ContainsKey("10.3.3.43:3490"), "if it comes back still off, its first failure is journaled");

                var config = new Tunnel { Name = "Bench DMM", TcpClientAddress = "10.3.3.50", TcpClientPort = 5025 };
                Assert.IsTrue(server.NetworkTunnelStillListed(config), "a VCT.json tunnel is always dialled");
                Assert.IsTrue(server.NetworkTunnelStillListed(null));
                server.NetworkLoggersChanged(List(3, NetworkLoggerList.WhyList, "31-83 10.3.3.43:3490"));
                Assert.IsTrue(server.NetworkTunnelStillListed(tunnel));
            }
            finally
            {
                server.Stop();
            }
        }

        [TestMethod]
        public void BeforeAnyListEveryTunnelCountsAsListed()
        {
            var tunnel = DatabaseTunnels.Replace(null, new[] { new KeyValuePair<string, string>("31-83", "10.3.3.43:3490") }).Single();
            Assert.IsTrue(new ServerCore().NetworkTunnelStillListed(tunnel));
        }

        [TestMethod]
        public void TheServerJournalsALinkAndItsClose()
        {
            var server = new ServerCore();
            try
            {
                var journal = server.StartJournal(_root);
                journal.EnsureSession("scan");
                var tunnel = DatabaseTunnels.Replace(null, new[] { new KeyValuePair<string, string>("31-83", "10.3.3.43:3490") }).Single();
                var link = new TcpInstrumentCom(tunnel.TcpClientAddress, tunnel.TcpClientPort, tunnel);

                server.NetworkLinkOpened(tunnel, link, 2);
                link.Close();
                link.Close(); // a second close raises nothing

                Assert.AreEqual(2, (int)Data(Events(journal, "NetworkLoggerConnected").Single())["afterFailures"]);
                Assert.AreEqual("closed by VCT", (string)Data(Events(journal, "NetworkLoggerDropped").Single())["reason"]);
            }
            finally
            {
                server.Stop();
            }
        }

        [TestMethod]
        public void ALinkClosedByTheStopSaysSo()
        {
            var server = new ServerCore();
            try
            {
                var journal = server.StartJournal(_root);
                journal.EnsureSession("scan");
                var tunnel = new Tunnel { Name = "Bench DMM", TcpClientAddress = "10.3.3.50", TcpClientPort = 5025 };
                var link = new TcpInstrumentCom(tunnel.TcpClientAddress, tunnel.TcpClientPort, tunnel);
                server.NetworkLinkOpened(tunnel, link, 0);

                new PrivateObject(server).SetField("_stopping", true);
                link.Close("link lost: reset");

                Assert.AreEqual("server stopping", (string)Data(Events(journal, "NetworkLoggerDropped").Single())["reason"]);
            }
            finally
            {
                server.Stop();
            }
        }

        [TestMethod]
        public void ADropCarriesTheLinksOwnReason()
        {
            var server = new ServerCore();
            try
            {
                var journal = server.StartJournal(_root);
                journal.EnsureSession("scan");
                var tunnel = new Tunnel { Name = "Bench DMM", TcpClientAddress = "10.3.3.50", TcpClientPort = 5025 };
                var dropped = new TcpInstrumentCom(tunnel.TcpClientAddress, tunnel.TcpClientPort, tunnel);
                server.NetworkLinkOpened(tunnel, dropped, 0);

                dropped.Close("closed by the instrument");
                dropped.Close("link lost: later"); // the first reason stays

                Assert.AreEqual("closed by the instrument", dropped.CloseReason);
                Assert.AreEqual("closed by the instrument", (string)Data(Events(journal, "NetworkLoggerDropped").Single())["reason"]);
            }
            finally
            {
                server.Stop();
            }
        }

        [TestMethod]
        public void TheServerJournalsOnlyTheFirstFailureOfARun()
        {
            var server = new ServerCore();
            try
            {
                var journal = server.StartJournal(_root);
                journal.EnsureSession("scan");
                var tunnel = new Tunnel { Name = "Bench DMM", TcpClientAddress = "10.3.3.50", TcpClientPort = 5025 };

                server.NetworkLinkFailed(tunnel, 1, "no answer");
                server.NetworkLinkFailed(tunnel, 2, "no answer");
                server.NetworkLinkFailed(tunnel, 10, "no answer");
                server.NetworkLinkFailed(new Tunnel { Name = "COM", SerialPortName = "COM3" }, 1, "x");

                Assert.AreEqual(1, Events(journal, "NetworkLoggerUnreachable").Count);
            }
            finally
            {
                server.Stop();
            }
        }

        [TestMethod]
        public void WithNoJournalOrNoNetworkTunnelTheServerDoesNothing()
        {
            var server = new ServerCore();
            server.NetworkLoggersChanged(List(1, NetworkLoggerList.WhyCalibrator, "31-83 10.3.3.43:3490"));
            var tunnel = new Tunnel { Name = "Bench DMM", TcpClientAddress = "10.3.3.50", TcpClientPort = 5025 };
            var link = new TcpInstrumentCom(tunnel.TcpClientAddress, tunnel.TcpClientPort, tunnel);

            server.NetworkLinkOpened(tunnel, link, 0);
            link.Close();
            server.NetworkLinkOpened(tunnel, null, 0);
            server.NetworkLinkOpened(new Tunnel { Name = "COM", SerialPortName = "COM3" }, link, 0);
            server.NetworkLinkFailed(tunnel, 1, "x");

            Assert.AreEqual(1L, server.NetworkLoggers.Version);
        }
    }
}
