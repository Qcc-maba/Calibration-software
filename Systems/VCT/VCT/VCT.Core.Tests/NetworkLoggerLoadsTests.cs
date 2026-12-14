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
    }
}
