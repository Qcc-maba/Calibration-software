using System.Collections.Generic;
using System.Linq;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Maba.VCT.ComLayer;
using Maba.VCT.Core.Settings;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1071: network loggers dialled from their database address (MeasurementDevices.IP) instead of a hand-written
    /// VCT.json tunnel. The addresses are the real ones on MABA's list (all 10.3.3.x:3490).
    /// </summary>
    [TestClass]
    public class DatabaseTunnelsTests
    {
        private static KeyValuePair<string, string> L(string mabaId, string ip) => new KeyValuePair<string, string>(mabaId, ip);

        private static Tunnel Listener() => new Tunnel { Name = "TCP", Address = "0.0.0.0", Ports = new[] { 6000 } };

        #region TryParseEndpoint

        [TestMethod]
        public void AStoredAddressGivesHostAndPort()
        {
            Assert.IsTrue(DatabaseTunnels.TryParseEndpoint(" 10.3.3.43:3490 ", out var host, out var port));
            Assert.AreEqual("10.3.3.43", host);
            Assert.AreEqual(3490, port);
        }

        [TestMethod]
        public void AHostNameIsAccepted()
        {
            Assert.IsTrue(DatabaseTunnels.TryParseEndpoint("daq-31-83.lab:5025", out var host, out var port));
            Assert.AreEqual("daq-31-83.lab", host);
            Assert.AreEqual(5025, port);
        }

        [DataTestMethod]
        [DataRow(null)]
        [DataRow("")]
        [DataRow("10.3.3.43")]          // no port: never guessed
        [DataRow("10.3.3.43:")]
        [DataRow(":3490")]
        [DataRow("10.3.3.43:0")]
        [DataRow("10.3.3.43:70000")]
        [DataRow("10.3.3.43:34a0")]
        [DataRow("10.3.3.43:-1")]
        [DataRow("COM1")]               // what the app's logger setup used to write over the address
        [DataRow("10.3.3 .43:3490")]
        public void AnythingButHostColonPortIsRefused(string value)
        {
            Assert.IsFalse(DatabaseTunnels.TryParseEndpoint(value, out _, out _));
        }

        #endregion

        #region Replace

        [TestMethod]
        public void EachLoggerBecomesANamedNetworkTunnelBesideTheVctJsonOnes()
        {
            var result = DatabaseTunnels.Replace(new[] { Listener() }, new[] { L("31-83", "10.3.3.43:3490"), L("21-431", "10.3.3.46:3490") });

            Assert.AreEqual(3, result.Length);
            Assert.AreEqual("TCP", result[0].Name);
            var db = result.Where(DatabaseTunnels.IsFromDatabase).ToList();
            CollectionAssert.AreEqual(new[] { "DB 31-83", "DB 21-431" }, db.Select(t => t.Name).ToList());
            Assert.IsTrue(db.All(t => t.IsTcpClient()));
            Assert.AreEqual("10.3.3.46", db[1].TcpClientAddress);
            Assert.AreEqual(3490, db[1].TcpClientPort);
        }

        [TestMethod]
        public void ANewLoadReplacesTheEarlierCalibratorsLoggers()
        {
            var first = DatabaseTunnels.Replace(new[] { Listener() }, new[] { L("31-83", "10.3.3.43:3490") });
            var second = DatabaseTunnels.Replace(first, new[] { L("31-80", "10.3.3.42:3490") });

            CollectionAssert.AreEqual(new[] { "TCP", "DB 31-80" }, second.Select(t => t.Name).ToList());
        }

        [TestMethod]
        public void NoLoggersLeavesOnlyTheVctJsonTunnels()
        {
            var first = DatabaseTunnels.Replace(new[] { Listener() }, new[] { L("31-83", "10.3.3.43:3490") });

            CollectionAssert.AreEqual(new[] { "TCP" }, DatabaseTunnels.Replace(first, null).Select(t => t.Name).ToList());
        }

        [TestMethod]
        public void AnAddressVctJsonAlreadyDialsIsNotAddedAgain()
        {
            var handWritten = new Tunnel { Name = "DAQ9600_P2P", TcpClientAddress = "10.3.3.43", TcpClientPort = 3490 };
            var logged = new List<string>();

            var result = DatabaseTunnels.Replace(new[] { Listener(), handWritten }, new[] { L("31-83", "10.3.3.43:3490") }, logged.Add);

            CollectionAssert.AreEqual(new[] { "TCP", "DAQ9600_P2P" }, result.Select(t => t.Name).ToList());
            Assert.AreEqual(1, logged.Count);
            StringAssert.Contains(logged[0], "31-83");
        }

        [TestMethod]
        public void TwoLoggersOnOneAddressAreDialledOnce()
        {
            var result = DatabaseTunnels.Replace(null, new[] { L("31-83", "10.3.3.43:3490"), L("31-84", "10.3.3.43:3490") });

            CollectionAssert.AreEqual(new[] { "DB 31-83" }, result.Select(t => t.Name).ToList());
        }

        [TestMethod]
        public void ALoggerWithABadAddressIsSkippedAndReported()
        {
            var logged = new List<string>();

            var result = DatabaseTunnels.Replace(new[] { Listener() }, new[] { L("31-81", "COM1"), L("31-83", "10.3.3.43:3490") }, logged.Add);

            CollectionAssert.AreEqual(new[] { "TCP", "DB 31-83" }, result.Select(t => t.Name).ToList());
            Assert.AreEqual(1, logged.Count);
            StringAssert.Contains(logged[0], "31-81");
            StringAssert.Contains(logged[0], "COM1");
        }

        [TestMethod]
        public void AVctJsonTunnelNamedLikeADatabaseOneIsKept()
        {
            // review of #129: database tunnels are recognised by the object, not by the user-editable name
            var handWritten = new Tunnel { Name = "DB logger bench", TcpClientAddress = "10.3.3.99", TcpClientPort = 5025 };

            var result = DatabaseTunnels.Replace(new[] { Listener(), handWritten }, new[] { L("31-83", "10.3.3.43:3490") });

            CollectionAssert.AreEqual(new[] { "TCP", "DB logger bench", "DB 31-83" }, result.Select(t => t.Name).ToList());
            Assert.IsFalse(DatabaseTunnels.IsFromDatabase(handWritten));
            Assert.IsTrue(DatabaseTunnels.IsFromDatabase(result[2]));
            CollectionAssert.AreEqual(new[] { "TCP", "DB logger bench" }, DatabaseTunnels.Replace(result, null).Select(t => t.Name).ToList());
        }

        #endregion
    }
}
