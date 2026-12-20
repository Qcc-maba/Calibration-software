using System.Collections.Generic;
using System.Linq;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Maba.VCT.ComLayer;
using Maba.VCT.Core.Settings;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1071: the network-logger list is loaded at sign-in and by a refresh timer, on two threads. These are the
    /// decisions on each result, including the races from the review of #129: a result read for a calibrator who is
    /// no longer signed in must change nothing.
    /// </summary>
    [TestClass]
    public class NetworkLoggerLoadsTests
    {
        private const string A = "a@mba.co.il";
        private const string B = "b@mba.co.il";

        private string signedIn;
        private List<string> logged;
        private NetworkLoggerLoads loads;
        private VCTSettings settings;

        [TestInitialize]
        public void Init()
        {
            signedIn = A;
            logged = new List<string>();
            loads = new NetworkLoggerLoads(() => signedIn, logged.Add);
            settings = new VCTSettings { Tunnels = new[] { new Tunnel { Name = "TCP", Address = "0.0.0.0", Ports = new[] { 6000 } } } };
        }

        private static KeyValuePair<string, string>[] Loggers(params string[] mabaAndAddress)
        {
            return mabaAndAddress.Select(x => x.Split(' ')).Select(p => new KeyValuePair<string, string>(p[0], p[1])).ToArray();
        }

        private List<string> Dialled()
        {
            return settings.Tunnels.Where(DatabaseTunnels.IsFromDatabase).Select(t => t.Name).ToList();
        }

        [TestMethod]
        public void ALoadForTheSignedInCalibratorIsApplied()
        {
            Assert.IsTrue(loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490")));

            CollectionAssert.AreEqual(new[] { "DB 31-83" }, Dialled());
            Assert.AreEqual(A, loads.LoadedFor);
        }

        [TestMethod]
        public void ALateRefreshForThePreviousCalibratorDoesNotPutTheirLoggersBack()
        {
            // review of #129: a refresh read A's list, B signed in and B's list was applied, then A's result arrives
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            signedIn = B;
            loads.Loaded(settings, B, Loggers("31-80 10.3.3.42:3490"));

            Assert.IsFalse(loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490")));

            CollectionAssert.AreEqual(new[] { "DB 31-80" }, Dialled());
            Assert.AreEqual(B, loads.LoadedFor);
            StringAssert.Contains(logged.Last(), "Ignored");
        }

        [TestMethod]
        public void ALateFailureForThePreviousCalibratorDoesNotDropTheNewOnesLoggers()
        {
            // review of #129: a refresh for A fails after B signed in and B's list was applied
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            signedIn = B;
            loads.Loaded(settings, B, Loggers("31-80 10.3.3.42:3490"));

            Assert.IsFalse(loads.Failed(settings, A, "timeout"));

            CollectionAssert.AreEqual(new[] { "DB 31-80" }, Dialled());
            Assert.AreEqual(B, loads.LoadedFor);
        }

        [TestMethod]
        public void AFailedLoadAtSignInDropsThePreviousCalibratorsLoggers()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            signedIn = B;

            Assert.IsTrue(loads.Failed(settings, B, "timeout"));

            Assert.AreEqual(0, Dialled().Count);
            CollectionAssert.AreEqual(new[] { "TCP" }, settings.Tunnels.Select(t => t.Name).ToList(), "VCT.json tunnels stay");
            Assert.IsNull(loads.LoadedFor);
            StringAssert.Contains(logged.Last(), "no longer dialled");
        }

        [TestMethod]
        public void AFailedRefreshForTheSameCalibratorKeepsTheirLoggersAndLogsOnce()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var before = logged.Count;

            loads.Failed(settings, A, "timeout");
            loads.Failed(settings, A, "timeout");
            loads.Failed(settings, A, "timeout");

            CollectionAssert.AreEqual(new[] { "DB 31-83" }, Dialled());
            Assert.AreEqual(before + 1, logged.Count, "an outage is reported once, not on every refresh");
        }

        [TestMethod]
        public void AnUnchangedRefreshKeepsTheTunnelsAndIsQuiet()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var tunnels = settings.Tunnels;
            var before = logged.Count;

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));

            Assert.AreSame(tunnels, settings.Tunnels);
            Assert.AreEqual(before, logged.Count);
        }

        [TestMethod]
        public void ALoggerSavedAfterSignInIsAddedByTheRefresh()
        {
            loads.Loaded(settings, A, Loggers());
            Assert.AreEqual(0, Dialled().Count);

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));

            CollectionAssert.AreEqual(new[] { "DB 31-83" }, Dialled());
        }

        [TestMethod]
        public void ARefreshThatWorksAgainAfterAnOutageSaysSoOnce()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            loads.Failed(settings, A, "timeout");
            var before = logged.Count;

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));

            Assert.AreEqual(before + 1, logged.Count);
            StringAssert.Contains(logged.Last(), "read again; unchanged");
            CollectionAssert.AreEqual(new[] { "DB 31-83" }, Dialled());
        }

        [TestMethod]
        public void AfterCloseNoResultOrFailureChangesTheTunnelsOrLogs()
        {
            // review of #129: a sign-in or refresh still running when the server stops
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var tunnels = settings.Tunnels;
            var before = logged.Count;

            loads.Close();

            Assert.IsTrue(loads.IsClosed);
            Assert.IsFalse(loads.Loaded(settings, A, Loggers("31-80 10.3.3.42:3490")));
            signedIn = B;
            Assert.IsFalse(loads.Failed(settings, B, "timeout"));
            Assert.AreSame(tunnels, settings.Tunnels);
            Assert.AreEqual(before, logged.Count);
        }

        [TestMethod]
        public void ANewInstanceStartsClean()
        {
            // one per server start: an outage before a stop must not silence the first failure after the start
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            loads.Failed(settings, A, "timeout");
            loads.Close();

            var restarted = new NetworkLoggerLoads(() => signedIn, logged.Add);
            var before = logged.Count;

            Assert.IsFalse(restarted.IsClosed);
            Assert.IsNull(restarted.LoadedFor);
            restarted.Failed(new VCTSettings(), A, "timeout");
            Assert.AreEqual(before + 1, logged.Count);
        }

        [TestMethod]
        public void NoLogIsAllowed()
        {
            var quiet = new NetworkLoggerLoads(() => A, null);

            Assert.IsTrue(quiet.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490")));
            Assert.IsTrue(quiet.Failed(settings, A, "timeout"));
        }

        [TestMethod]
        [ExpectedException(typeof(System.ArgumentNullException))]
        public void TheSignedInCalibratorSourceIsRequired()
        {
            new NetworkLoggerLoads(null, logged.Add);
        }

        [TestMethod]
        public void TheSignedInEmailIsComparedWithoutCase()
        {
            signedIn = "A@MBA.CO.IL";

            Assert.IsTrue(loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490")));
        }

        // ---- MBA-1096: the list is published for the station journal ----

        private List<NetworkLoggerList> Published()
        {
            var published = new List<NetworkLoggerList>();
            loads.Changed += published.Add;
            return published;
        }

        [TestMethod]
        public void TheFirstLoadIsPublishedAsTheCalibratorsList()
        {
            var published = Published();
            Assert.IsNull(loads.Current);

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490", "31-80 bad-address"));

            Assert.AreEqual(1, published.Count);
            var list = published[0];
            Assert.AreSame(list, loads.Current);
            Assert.AreEqual(1L, list.Version);
            Assert.AreEqual(A, list.Calibrator);
            Assert.AreEqual(NetworkLoggerList.WhyCalibrator, list.Why);
            Assert.AreEqual(1, list.Loggers.Count);
            Assert.AreEqual("31-83", list.Loggers[0].MabaId);
            Assert.AreEqual("10.3.3.43", list.Loggers[0].Host);
            Assert.AreEqual(3490, list.Loggers[0].Port);
            Assert.AreEqual("10.3.3.43:3490", list.Loggers[0].Endpoint);
            Assert.AreEqual(1, list.Skipped.Count);
            StringAssert.Contains(list.Skipped[0], "31-80");
            Assert.AreEqual(0, list.LeftList.Count);
            Assert.IsNull(list.Error);
        }

        [TestMethod]
        public void AnUnchangedRefreshPublishesNothing()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var published = Published();

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));

            Assert.AreEqual(0, published.Count);
            Assert.AreEqual(1L, loads.Current.Version);
        }

        [TestMethod]
        public void AChangedListIsPublishedWithTheLoggersThatLeftIt()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490", "31-80 10.3.3.42:3490"));
            var published = Published();

            loads.Loaded(settings, A, Loggers("31-80 10.3.3.42:3490"));

            Assert.AreEqual(1, published.Count);
            Assert.AreEqual(2L, published[0].Version);
            Assert.AreEqual(NetworkLoggerList.WhyList, published[0].Why);
            CollectionAssert.AreEqual(new[] { "31-80" }, published[0].Loggers.Select(l => l.MabaId).ToList());
            CollectionAssert.AreEqual(new[] { "31-83" }, published[0].LeftList.ToList());
        }

        [TestMethod]
        public void AnotherCalibratorsListIsPublishedAsACalibratorChange()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var published = Published();
            signedIn = B;

            loads.Loaded(settings, B, Loggers("31-80 10.3.3.42:3490"));

            Assert.AreEqual(NetworkLoggerList.WhyCalibrator, published.Single().Why);
            Assert.AreEqual(B, published.Single().Calibrator);
        }

        [TestMethod]
        public void AFailedLoadThatDropsTheColleaguesLoggersIsPublished()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var published = Published();
            signedIn = B;

            loads.Failed(settings, B, "timeout");

            var list = published.Single();
            Assert.AreEqual(NetworkLoggerList.WhyLoadFailed, list.Why);
            Assert.AreEqual(B, list.Calibrator);
            Assert.AreEqual(0, list.Loggers.Count);
            CollectionAssert.AreEqual(new[] { "31-83" }, list.LeftList.ToList());
            Assert.AreEqual("timeout", list.Error);
        }

        [TestMethod]
        public void AFailedRefreshOfTheOwnListPublishesNothing()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var published = Published();

            loads.Failed(settings, A, "timeout");

            Assert.AreEqual(0, published.Count);
        }

        [TestMethod]
        public void AFailedFirstLoadIsPublishedOnceForTheSignedInCalibrator()
        {
            // review of #147: with nothing to drop, the journal still has to name who is signed in
            var published = Published();

            loads.Failed(settings, A, "timeout");
            loads.Failed(settings, A, "timeout again");

            var list = published.Single();
            Assert.AreEqual(NetworkLoggerList.WhyLoadFailed, list.Why);
            Assert.AreEqual(A, list.Calibrator);
            Assert.AreEqual("timeout", list.Error);
            Assert.AreEqual(0, list.Loggers.Count);
            Assert.AreEqual(0, list.LeftList.Count);
            Assert.IsTrue(logged.Any(l => l.Contains("Could not read")), "the server log still says so");
        }

        [TestMethod]
        public void ASignInWhoseLoadFailsIsPublishedWhenThePreviousCalibratorHadNoLoggers()
        {
            loads.Loaded(settings, A, Loggers());
            var published = Published();
            signedIn = B;

            loads.Failed(settings, B, "timeout");

            Assert.AreEqual(B, published.Single().Calibrator);
            Assert.AreEqual(NetworkLoggerList.WhyLoadFailed, published.Single().Why);
            Assert.AreSame(published.Single(), loads.Current);
        }

        [TestMethod]
        public void TheCalibratorWhoComesBackAfterAFailedSignInIsPublishedAgain()
        {
            // review of #147 (round 2): A (no loggers), B whose read fails, A again with the same empty list
            loads.Loaded(settings, A, Loggers());
            signedIn = B;
            loads.Failed(settings, B, "timeout");
            var published = Published();
            signedIn = A;

            Assert.IsTrue(loads.Loaded(settings, A, Loggers()));

            var list = published.Single();
            Assert.AreEqual(A, list.Calibrator);
            Assert.AreEqual(NetworkLoggerList.WhyCalibrator, list.Why);
            Assert.AreSame(list, loads.Current);

            loads.Loaded(settings, A, Loggers());
            Assert.AreEqual(1, published.Count, "the next refresh is quiet again");
        }

        [TestMethod]
        public void TheCalibratorWhoComesBackKeepsTheirTunnels()
        {
            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            var tunnel = settings.Tunnels.Single(DatabaseTunnels.IsFromDatabase);
            // a failure published for A itself (the first read after a restart could fail, then succeed)
            new PrivateObject(loads).SetField("published",
                new NetworkLoggerList(9, A, NetworkLoggerList.WhyLoadFailed, null, null, null, "timeout"));
            var published = Published();

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));

            Assert.AreSame(tunnel, settings.Tunnels.Single(DatabaseTunnels.IsFromDatabase), "unchanged: the link stays");
            Assert.AreEqual("31-83", published.Single().Loggers.Single().MabaId);
            Assert.AreEqual(NetworkLoggerList.WhyCalibrator, published.Single().Why);
        }

        [TestMethod]
        public void ChangedIsRaisedAfterTheLockIsLeft()
        {
            // review of #147: a handler (the journal, on its disk) must not hold up the sign-in thread's lock
            var readFromAnotherThread = false;
            loads.Changed += _ =>
            {
                var other = System.Threading.Tasks.Task.Run(() => loads.LoadedFor);
                readFromAnotherThread = other.Wait(System.TimeSpan.FromSeconds(5));
            };

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));

            Assert.IsTrue(readFromAnotherThread);
        }

        [TestMethod]
        public void AStaleResultPublishesNothing()
        {
            var published = Published();
            signedIn = B;

            loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490"));
            loads.Failed(settings, A, "timeout");

            Assert.AreEqual(0, published.Count);
            Assert.IsNull(loads.Current);
        }

        [TestMethod]
        public void AHandlerThatThrowsIsLoggedAndTheTunnelsAreStillReplaced()
        {
            loads.Changed += _ => throw new System.InvalidOperationException("disk full");

            Assert.IsTrue(loads.Loaded(settings, A, Loggers("31-83 10.3.3.43:3490")));

            CollectionAssert.AreEqual(new[] { "DB 31-83" }, Dialled());
            Assert.IsTrue(logged.Any(l => l.Contains("disk full")));
            Assert.IsNotNull(loads.Current);
        }
    }
}
