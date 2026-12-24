using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Maba.VCT.ComLayer;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1058: a network instrument reached by connecting out to its SCPI socket. The replies are the ones the DAQ-9600
    /// at 10.3.3.43:3490 gave on 2026-11-26; the link tests run against a listener on 127.0.0.1, not the instrument.
    /// </summary>
    [TestClass]
    public class TcpInstrumentTests
    {
        private const string Idn = "GWInstek,DAQ-9600,GEY150853,M1.07_S1.02";

        private static List<string> Push(ScpiLineFramer framer, string text)
        {
            var bytes = Encoding.ASCII.GetBytes(text);
            return framer.Push(bytes, 0, bytes.Length).Select(b => Encoding.ASCII.GetString(b)).ToList();
        }

        #region framing

        [TestMethod]
        public void ABareNewlineReplyIsHandedOnEndingCrLf()
        {
            CollectionAssert.AreEqual(new[] { Idn + "\r\n" }, Push(new ScpiLineFramer(), Idn + "\n"));
        }

        [TestMethod]
        public void AReplySplitAcrossReadsWaitsForTheRest()
        {
            var framer = new ScpiLineFramer();
            Assert.AreEqual(0, Push(framer, "+2.20686589E+01,+2.2246").Count);
            CollectionAssert.AreEqual(new[] { "+2.20686589E+01,+2.22467707E+01\r\n" }, Push(framer, "7707E+01\n"));
        }

        [TestMethod]
        public void TwoRepliesInOneReadAreTwoPackets()
        {
            CollectionAssert.AreEqual(new[] { Idn + "\r\n", "+0,\"No error\"\r\n" },
                Push(new ScpiLineFramer(), Idn + "\n+0,\"No error\"\n"));
        }

        [TestMethod]
        public void ACrLfReplyIsNotDoubled()
        {
            CollectionAssert.AreEqual(new[] { "+1.08123400E+02\r\n" }, Push(new ScpiLineFramer(), "+1.08123400E+02\r\n"));
        }

        [TestMethod]
        public void AnOversizedReplyIsDroppedWholeNotCutShort()
        {
            var framer = new ScpiLineFramer();
            var junk = new byte[ScpiLineFramer.MaxLine * 2];
            Assert.AreEqual(0, framer.Push(junk, 0, junk.Length).Count, "held memory stays bounded");
            Assert.AreEqual(0, framer.Push(new byte[] { 0x0A }, 0, 1).Count, "the reply is dropped, never handed on truncated");
            Assert.AreEqual(1, framer.DroppedLines);
            CollectionAssert.AreEqual(new[] { Idn + "\r\n" }, Push(framer, Idn + "\n"), "the next reply is framed normally");
        }

        [TestMethod]
        public void AReplyExactlyAtTheLimitIsKept()
        {
            var framer = new ScpiLineFramer();
            var body = Enumerable.Repeat((byte)'1', ScpiLineFramer.MaxLine).Concat(new byte[] { 0x0A }).ToArray();
            Assert.AreEqual(ScpiLineFramer.MaxLine + 2, framer.Push(body, 0, body.Length).Single().Length);
            Assert.AreEqual(0, framer.DroppedLines);
        }

        #endregion

        #region settings from VCT.json

        [TestMethod]
        public void AnOddConnectTimeoutFallsBackToTheDefault()
        {
            Assert.AreEqual(3000, TcpInstrumentCom.EffectiveConnectTimeout(0), "0 would fail every connect");
            Assert.AreEqual(3000, TcpInstrumentCom.EffectiveConnectTimeout(-1), "-1 would wait forever and stop the rediscovery timer");
            Assert.AreEqual(1500, TcpInstrumentCom.EffectiveConnectTimeout(1500));
        }

        [TestMethod]
        public void ATunnelWithNoNameGetsTheDefaultSettings()
        {
            var named = new Maba.VCT.Core.DeviceSettings();
            var settings = new Dictionary<string, Maba.VCT.Core.DeviceSettings> { ["DAQ9600_LAN"] = named };
            Assert.IsNotNull(ServerCore.LookupSettings(settings, null), "a null Name used to throw ArgumentNullException");
            Assert.AreSame(named, ServerCore.LookupSettings(settings, "DAQ9600_LAN"));
            Assert.AreNotSame(named, ServerCore.LookupSettings(settings, "other"));
        }

        #endregion

        #region which tunnels are reconnected

        private static Tunnel Tcp(string address, int port = 3490) => new Tunnel { Name = "DAQ", TcpClientAddress = address, TcpClientPort = port };

        [TestMethod]
        public void AConfiguredUnitWithNoLinkIsReconnected()
        {
            var daq = Tcp("10.3.3.43");
            var listening = new Tunnel { Name = "VCTTunnelSettings", Address = "127.0.0.1", Ports = new[] { 50000 } };
            var toOpen = ServerCore.TcpTunnelsToReconnect(new[] { listening, daq }, new Tunnel[0]);
            Assert.AreEqual(1, toOpen.Count, "only the network instrument tunnel, never the listening one");
            Assert.AreSame(daq, toOpen[0]);
        }

        [TestMethod]
        public void AUnitWhoseLinkIsHeldIsLeftAlone()
        {
            var daq = Tcp("10.3.3.43");
            Assert.AreEqual(0, ServerCore.TcpTunnelsToReconnect(new[] { daq }, new[] { daq }).Count);
            Assert.AreEqual(0, ServerCore.TcpTunnelsToReconnect(new[] { daq }, new[] { Tcp(" 10.3.3.43 ") }).Count, "matched by address and port");
            Assert.AreEqual(1, ServerCore.TcpTunnelsToReconnect(new[] { daq }, new[] { Tcp("10.3.3.43", 5025) }).Count, "another port is another link");
        }

        /// <summary>The DB tunnels of one load, as the ComServer makes them (DatabaseTunnels.Replace).</summary>
        private static Tunnel[] Loaded(Tunnel[] current, params string[] mabaAtAddress)
        {
            return Settings.DatabaseTunnels.Replace(current, mabaAtAddress.Select(x => x.Split(' '))
                .Select(p => new KeyValuePair<string, string>(p[0], p[1])));
        }

        [TestMethod]
        public void ALinkOfADbLoggerThatLeftTheListIsClosed()
        {
            // review of #166: the logger was set up on another station; its open link would keep the new one out
            var first = Loaded(null, "31-83 10.3.3.43:3490", "31-80 10.3.3.42:3490");
            var linkTo3183 = first.Single(t => t.TcpClientAddress == "10.3.3.43");
            var now = Loaded(first, "31-80 10.3.3.42:3490");

            Assert.IsTrue(ServerCore.IsUnlistedNetworkLink(linkTo3183, now));
            Assert.IsTrue(ServerCore.IsUnlistedNetworkLink(linkTo3183, Loaded(now)), "an empty list closes it too");
        }

        [TestMethod]
        public void ALinkOfADbLoggerStillListedIsKeptAlthoughTheTunnelObjectIsNew()
        {
            // a new load makes new tunnel objects for the loggers that stayed: compared by address, not by object
            var first = Loaded(null, "31-83 10.3.3.43:3490");
            var link = first.Single();
            var reloaded = Loaded(first, "31-83 10.3.3.43:3490", "31-80 10.3.3.42:3490");

            Assert.AreNotSame(link, reloaded.Single(t => t.TcpClientAddress == "10.3.3.43"));
            Assert.IsFalse(ServerCore.IsUnlistedNetworkLink(link, reloaded));
        }

        [TestMethod]
        public void AVctJsonLinkOrAnAddressVctJsonStillDialsIsNeverClosed()
        {
            var handWritten = Tcp("10.3.3.43");
            Assert.IsFalse(ServerCore.IsUnlistedNetworkLink(handWritten, new Tunnel[0]), "a VCT.json tunnel's link");

            var db = Loaded(null, "31-83 10.3.3.43:3490").Single();
            Assert.IsFalse(ServerCore.IsUnlistedNetworkLink(db, new[] { handWritten }), "its address is still configured");
            Assert.IsFalse(ServerCore.IsUnlistedNetworkLink(null, new Tunnel[0]));
            Assert.IsFalse(ServerCore.IsUnlistedNetworkLink(new Tunnel { Name = "COM", SerialPortName = "COM3" }, new Tunnel[0]), "not a network link");
        }

        [TestMethod]
        public void TheSameUnitConfiguredTwiceIsDialledOnce()
        {
            Assert.AreEqual(1, ServerCore.TcpTunnelsToReconnect(new[] { Tcp("10.3.3.43"), Tcp("10.3.3.43") }, null).Count);
        }

        [TestMethod]
        public void AFailedConnectIsLoggedFirstAndThenEveryTenth()
        {
            var logged = Enumerable.Range(1, 30).Where(ServerCore.LogTcpConnectFailure).ToList();
            CollectionAssert.AreEqual(new[] { 1, 10, 20, 30 }, logged);
        }

        [TestMethod]
        public void TheDefaultPortIsTheScpiConvention()
        {
            var t = new Tunnel { TcpClientAddress = "10.3.3.43" };
            Assert.AreEqual(5025, t.TcpClientPort);
            Assert.IsTrue(t.IsTcpClient());
            Assert.IsFalse(new Tunnel().IsTcpClient(), "a tunnel without an address is not a network instrument tunnel");
        }

        [TestMethod]
        public void VctJsonGetsTheSettingsButNotTheHelper()
        {
            // VCTSettings writes the tunnels back to VCT.json on every load, and Newtonsoft writes every public
            // property: the three settings belong in the file, IsTcpClient (seen there on 2026-12-03) does not.
            var names = typeof(Tunnel).GetProperties().Select(p => p.Name).ToList();
            CollectionAssert.IsSubsetOf(new[] { "TcpClientAddress", "TcpClientPort", "TcpConnectTimeoutMs" }, names);
            CollectionAssert.DoesNotContain(names, "IsTcpClient");
        }

        #endregion

        #region the link, against a local listener

        [TestMethod]
        public void ARepliesSplitByTheNetworkArriveWhole()
        {
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start();
            try
            {
                var port = ((IPEndPoint)listener.LocalEndpoint).Port;
                var received = new List<string>();
                var got = new ManualResetEventSlim();
                using (var com = new TcpInstrumentCom("127.0.0.1", port))
                {
                    com.DataReceived += (s, e) =>
                    {
                        lock (received) received.Add(Encoding.ASCII.GetString(e.Data, e.Offset, e.Count));
                        got.Set();
                    };
                    com.Open();
                    Assert.IsTrue(com.IsConnected);

                    using (var server = listener.AcceptTcpClient())
                    {
                        var stream = server.GetStream();
                        com.SendString("*IDN?");
                        var buf = new byte[64];
                        var n = stream.Read(buf, 0, buf.Length);
                        Assert.AreEqual("*IDN?\n", Encoding.ASCII.GetString(buf, 0, n), "commands go out ending '\\n'");

                        var reply = Encoding.ASCII.GetBytes(Idn + "\n");
                        stream.Write(reply, 0, 10);
                        stream.Flush();
                        Thread.Sleep(100);
                        stream.Write(reply, 10, reply.Length - 10);

                        Assert.IsTrue(got.Wait(3000), "the reply arrived");
                        lock (received) CollectionAssert.AreEqual(new[] { Idn + "\r\n" }, received);
                    }
                }
            }
            finally
            {
                listener.Stop();
            }
        }

        [TestMethod]
        public void TheInstrumentClosingTheLinkClosesTheLayer()
        {
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start();
            try
            {
                var port = ((IPEndPoint)listener.LocalEndpoint).Port;
                var closed = new ManualResetEventSlim();
                var com = new TcpInstrumentCom("127.0.0.1", port);
                com.LayerClosed += (s, e) => closed.Set();
                com.Open();
                listener.AcceptTcpClient().Close();

                Assert.IsTrue(closed.Wait(3000), "LayerClosed is raised");
                Assert.IsFalse(com.IsConnected, "so ServerCore releases the link and reconnects");
                com.Dispose();
            }
            finally
            {
                listener.Stop();
            }
        }

        [TestMethod]
        public void NothingListeningIsAnErrorFromOpen()
        {
            var probe = new TcpListener(IPAddress.Loopback, 0);
            probe.Start();
            var port = ((IPEndPoint)probe.LocalEndpoint).Port;
            probe.Stop(); // a port that was free a moment ago: nothing listens on it now

            // Refused (SocketException) or, as Windows retries a refused SYN for ~2 s, out of time (TimeoutException):
            // either way Open throws and nothing is held.
            var com = new TcpInstrumentCom("127.0.0.1", port) { ConnectTimeoutMs = 1000 };
            Exception thrown = null;
            try { com.Open(); } catch (Exception ex) { thrown = ex; }
            Assert.IsTrue(thrown is SocketException || thrown is TimeoutException, "got " + (thrown?.GetType().Name ?? "no exception"));
            Assert.IsFalse(com.IsConnected);
        }

        [TestMethod]
        public void AMissingAddressIsRefused()
        {
            Assert.ThrowsException<InvalidOperationException>(() => new TcpInstrumentCom("  ", 3490).Open());
            Assert.ThrowsException<InvalidOperationException>(() => new TcpInstrumentCom("10.3.3.43", 0).Open());
        }

        #endregion
    }
}
