using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using Maba.VCT.Accessories;
using Maba.VCT.Common.Protocol_Parser;
using Maba.VCT.CommServer.BL.HydraDevices.Device;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1129: two Hydra 2625A units on one station, 21-337 (serial 0021337) and 21-357 (serial 0021357). A Confirm
    /// or a Stop/Start for one logger reaches its unit only.
    /// </summary>
    [TestClass]
    public class MultiUnitRoutingTests
    {
        private const string Family = Hydra2DeviceBL.SETTINGS_FAMILY;
        private const string Unit1 = "FLUKE,2625A_0021337";
        private const string Unit2 = "FLUKE,2625A_0021357";

        private ServerCore _server;
        private HardwareDeviceHost _host1;
        private HardwareDeviceHost _host2;
        private MockDeviceBL _bl1;
        private MockDeviceBL _bl2;

        [TestInitialize]
        public void Setup()
        {
            Reset();
            HardwareBL_Settings._settings = HardwareBL_Settings.CreateDefaultSettings();
            HardwareBL_Settings._settings.Hydra2type.Channels = new List<int> { 1, 2 };

            _server = new ServerCore();
            _bl1 = ScanningBL();
            _bl2 = ScanningBL();
            _host1 = Logger("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0\r\n", _bl1);
            _host2 = Logger("FLUKE,2625A,0021357,M5.5 A4.7 D1.0\r\n", _bl2);
        }

        [TestCleanup]
        public void Cleanup()
        {
            Reset();
            HardwareBL_Settings._settings = null;
        }

        private static void Reset()
        {
            HardwareBL_Settings.UnregisterActiveFamily(Family);
            HardwareBL_Settings.ClearPendingWebSocketConfig();
            LoggerUnitBindings.Clear();
        }

        private static MockDeviceBL ScanningBL() => new MockDeviceBL { SettingsFamily = Family, CanStopScanning = true };

        private HardwareDeviceHost Logger(string idnReply, MockDeviceBL bl)
        {
            var host = new HardwareDeviceHost(_server.MainEventsBus, new MockComLayer(), new DeviceSettings());
            var idn = System.Text.Encoding.ASCII.GetBytes(idnReply);
            ((MockComLayer)host.InternalComLayer).SimulateDataReceived(idn, 0, idn.Length);
            host.InitSessions();
            host.BL = bl;
            var f = typeof(ServerCore).GetField("DeviceHost_Slim", BindingFlags.Instance | BindingFlags.NonPublic);
            ((MyReaderWriterLockSlim<ConcurrentDictionary<string, HardwareDeviceHost>>)f.GetValue(_server))
                .MyWriteLock(d => d.TryAdd(host.SN, host));
            HardwareBL_Settings.RegisterActiveUnit(Family, host.SN);
            return host;
        }

        private void Send(string wire)
        {
            Send(new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS"), wire);
        }

        private static void Send(WebSocketDeviceHost ws, string wire)
        {
            var parser = new PrivateObject(ws).GetField("ProtocolParser") as WebSocketProtocolParaser;
            parser.OnData(wire);
        }

        private const string Configure337 = "CMD:\"LoggerConfiguration\",LoggerID:\"21-337\",LoggerSerial:\"0021337\","
                                            + "Rate:\"slow\",Interval:\"10\",BatchID:\"B1\",BatchChannels:\"1 2\"";
        private const string Configure357 = "CMD:\"LoggerConfiguration\",LoggerID:\"21-357\",LoggerSerial:\"0021357\","
                                            + "Rate:\"slow\",Interval:\"10\",BatchID:\"B2\",BatchChannels:\"1 2\"";

        [TestMethod]
        public void AClientOfOneLoggerDoesNotNameTheOtherUnit()
        {
            Send(Configure357);
            var tab337 = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(tab337, Configure337);

            Assert.AreEqual("21-337", ServerCore.ResolveAndRememberLoggerId(tab337, _host1));
            Assert.AreEqual("21-357", ServerCore.ResolveAndRememberLoggerId(tab337, _host2), "bound by serial, not the tab's logger");
            Assert.AreEqual("21-357", _host2.LastKnownLoggerId);
        }

        [TestMethod]
        public void TheConfirmTeachesEachUnitItsLoggerBeforeItsNextScan()
        {
            Send(Configure337);
            Send(Configure357);

            _server.LearnLoggerIdFromClients(_host1, "test");
            _server.LearnLoggerIdFromClients(_host2, "test");

            Assert.AreEqual("21-337", _host1.LastKnownLoggerId);
            Assert.AreEqual("21-357", _host2.LastKnownLoggerId);
        }

        [TestMethod]
        public void ALoggerBoundToASerialNoLiveUnitReportsKeepsNamingItsUnit()
        {
            // review of #181: 21-297's database serial is 5145612; its unit reports serial 0
            var host = Logger("FLUKE,2625A,0,M5.5.1 A6.00 D1.0\r\n", ScanningBL());
            var tab = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(tab, "CMD:\"LoggerConfiguration\",LoggerID:\"21-297\",LoggerSerial:\"5145612\",Rate:\"slow\","
                      + "Interval:\"10\",BatchID:\"B\",BatchChannels:\"1\"");

            Assert.AreEqual("21-297", ServerCore.ResolveAndRememberLoggerId(tab, host));
        }

        [TestMethod]
        public void TwoLoggersOnTheSameChannelNumbersKeepTheirOwnLabels()
        {
            var ws = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(ws, Configure337);
            Send(ws, Configure357);
            Send(ws, "CMD:\"SensorsAssociation\",LoggerID:\"21-337\",LoggerSerial:\"0021337\",DeviceID:\"31-98\","
                     + "BatchID:\"B1\",BatchChannels:\"1\",Units:\"Celsius\",SendData:\"true\"");
            Send(ws, "CMD:\"SensorsAssociation\",LoggerID:\"21-357\",LoggerSerial:\"0021357\",DeviceID:\"21-675\","
                     + "BatchID:\"B2\",BatchChannels:\"1\",Units:\"Celsius\",SendData:\"true\"");

            ServerCore.SelectLabels(ws, _host1, out var labels1, out var fallback1);
            ServerCore.SelectLabels(ws, _host2, out var labels2, out var fallback2);

            Assert.AreEqual("31-98", labels1[1].DeviceId);
            Assert.AreEqual("21-675", labels2[1].DeviceId);
            Assert.AreEqual("31-98", fallback1.DeviceId, "a channel no association named: its own logger's last sensor");
            Assert.AreEqual("21-675", fallback2.DeviceId);
        }

        [TestMethod]
        public void AConfirmClearsOnlyThatLoggersLabels()
        {
            var ws = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(ws, Configure337);
            Send(ws, "CMD:\"SensorsAssociation\",LoggerID:\"21-337\",LoggerSerial:\"0021337\",DeviceID:\"31-98\","
                     + "BatchID:\"B1\",BatchChannels:\"1\",SendData:\"true\"");

            Send(ws, Configure357);

            Assert.AreEqual("31-98", ws.ChannelLabelsFor("21-337")[1].DeviceId);
            Assert.AreEqual(0, ws.ChannelLabelsFor("21-357").Count);
        }

        private void Tick()
        {
            typeof(ServerCore).GetMethod("CheckDataTimeouts", BindingFlags.Instance | BindingFlags.NonPublic)
                              .Invoke(_server, new object[] { DateTime.UtcNow });
        }

        #region GetDevices

        [TestMethod]
        public void GetDevices_ListsEachUnitWithItsSerialBindingAndSetup()
        {
            Send(Configure357);

            var devices = _server.DescribeDevices();
            var unit2 = devices.Single(d => (string)d["sn"] == Unit2);
            var unit1 = devices.Single(d => (string)d["sn"] == Unit1);

            Assert.AreEqual("0021357", (string)unit2["serial"]);
            Assert.AreEqual("FLUKE,2625A", (string)unit2["model"]);
            Assert.AreEqual(true, (bool)unit2["identified"]);
            Assert.AreEqual("21-357", (string)unit2["boundLoggerId"]);
            Assert.AreEqual("unit", (string)unit2["config"]);
            Assert.AreEqual("unit", (string)unit1["config"], "split: both units have their own copy");
            Assert.IsNull((string)unit1["boundLoggerId"]);
            Assert.IsNull((string)unit1["conflictLink"]);
        }

        [TestMethod]
        public void GetDevices_ListsAUnitDiscoveryHeardButNotIdentifiedYet()
        {
            _server.ListPresentSerialPorts = () => new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "COM9", "COM12" };
            _server.RememberDiscoveredIdentity("COM9", "FLUKE,2638A,33570008,1.03+1.02+20130618");
            _server.RememberDiscoveredIdentity("COM11", "FLUKE,2625A,0021399,M5.5");

            var pending = _server.DescribeDevices().Where(d => (bool)d["identified"] == false).ToList();

            Assert.AreEqual(1, pending.Count, "COM11 is gone");
            Assert.AreEqual("FLUKE,2638A_33570008", (string)pending[0]["sn"]);
            Assert.AreEqual("33570008", (string)pending[0]["serial"]);
            Assert.AreEqual("Hydra3", (string)pending[0]["family"]);
            Assert.AreEqual("COM9", (string)pending[0]["link"]);
        }

        [TestMethod]
        public void GetDevices_ListsANetworkLoggerDialledButNotIdentifiedYetByItsMabaId()
        {
            // before the first Start on a station with tunnels: the DAQ's link is up, *IDN? not sent yet
            var tunnel = Maba.VCT.Core.Settings.DatabaseTunnels.Replace(new Maba.VCT.ComLayer.Tunnel[0],
                new[] { new KeyValuePair<string, string>("31-83", "10.3.3.43:3490") }).Single();
            var com = new MockComLayer { Title = "10.3.3.43:3490" };
            new PrivateObject(com).SetProperty("ParentTunnel", tunnel);
            com.IsConnected = true;
            var host = new HardwareDeviceHost(_server.MainEventsBus, com, new DeviceSettings());
            var f = typeof(ServerCore).GetField("DeviceHost_Pending_Slim", BindingFlags.Instance | BindingFlags.NonPublic);
            ((MyReaderWriterLockSlim<List<DeviceHostPending>>)f.GetValue(_server))
                .MyWriteLock(list => list.Add(new DeviceHostPending { D = host }));

            var pending = _server.DescribeDevices().Single(d => (string)d["link"] == "10.3.3.43:3490");

            Assert.AreEqual(false, (bool)pending["identified"]);
            Assert.AreEqual("31-83", (string)pending["loggerId"]);
            Assert.AreEqual("DB 31-83", (string)pending["tunnel"]);
            Assert.IsNull((string)pending["sn"]);
        }

        [TestMethod]
        public void SnFromIdentification_AsIdentificationWouldNameIt()
        {
            Assert.AreEqual("FLUKE,2625A_0021337", ServerCore.SnFromIdentification("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0"));
            Assert.AreEqual("FLUKE,2625A", ServerCore.SnFromIdentification("FLUKE,2625A,0,M5.5.1"));
            Assert.AreEqual("DAQ-9600_GEY150853", ServerCore.SnFromIdentification("GWInstek,DAQ-9600,GEY150853,M1.07_S1.02"));
            Assert.AreEqual("34401A", ServerCore.SnFromIdentification("HEWLETT-PACKARD,34401A,0,11-5-2"));
            Assert.IsNull(ServerCore.SnFromIdentification(" "));
        }

        [TestMethod]
        public void SnFromIdentification_34401aTakesItsSerialFromTheCalibrationMessage()
        {
            // MBA-1149: port discovery also reads CAL:STR? from a 34401A, so the dialog sees the unit before identification
            const string idn = "HEWLETT-PACKARD,34401A,0,11-5-2";
            Assert.AreEqual("34401A_MY41052233", ServerCore.SnFromIdentification(idn, "\"MY41052233\""));
            Assert.AreEqual("34401A", ServerCore.SnFromIdentification(idn, "\" 9 JUN 2004 23.9C\""), "a lab's note");
            Assert.AreEqual("34401A", ServerCore.SnFromIdentification(idn, null), "no reply");
            // another instrument ignores a unit reply
            Assert.AreEqual("FLUKE,2625A_0021337", ServerCore.SnFromIdentification("FLUKE,2625A,0021337,M5.5.1", "\"MY41052233\""));
        }

        [TestMethod]
        public void GetDevices_ListsAnUnidentified34401aWithItsCalibrationMessageSerial()
        {
            _server.ListPresentSerialPorts = () => new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "COM4" };
            _server.RememberDiscoveredIdentity("COM4", "HEWLETT-PACKARD,34401A,0,11-5-2", "\"MY41052233\"");

            var unit = _server.DescribeDevices().Single(d => (string)d["link"] == "COM4");

            Assert.AreEqual("34401A_MY41052233", (string)unit["sn"]);
            Assert.AreEqual("34401A", (string)unit["model"]);
            Assert.AreEqual("MY41052233", (string)unit["serial"]);
            Assert.AreEqual("Agilent", (string)unit["family"]);
            Assert.IsFalse((bool)unit["identified"]);

            // a later probe that read no serial (message rewritten as a note) is model-only again
            _server.RememberDiscoveredIdentity("COM4", "HEWLETT-PACKARD,34401A,0,11-5-2", null);
            Assert.AreEqual("34401A", (string)_server.DescribeDevices().Single(d => (string)d["link"] == "COM4")["sn"]);
        }

        #endregion

        [TestMethod]
        public void TheUnitsHaveTheirOwnSns()
        {
            Assert.AreEqual(Unit1, _host1.SN);
            Assert.AreEqual(Unit2, _host2.SN);
        }

        [TestMethod]
        public void AConfirmForOneLoggerSetsUpItsUnitOnly()
        {
            Send("CMD:\"LoggerConfiguration\",LoggerID:\"21-357\",LoggerSerial:\"0021357\",IP:\"\",Rate:\"fast\","
                 + "Interval:\"20\",BatchID:\"B\",BatchChannels:\"5 6\"");

            Assert.IsNotNull(_host2.TakePendingReconfigureReason(), "its unit is set up again");
            Assert.IsNull(_host1.TakePendingReconfigureReason(), "the other unit keeps running");

            var settings = HardwareBL_Settings.Read();
            CollectionAssert.AreEqual(new[] { 5, 6 }, settings.ConfigFor(Family, Unit2).Channels);
            CollectionAssert.AreEqual(new[] { 1, 2 }, settings.ConfigFor(Family, Unit1).Channels);
        }

        [TestMethod]
        public void AConfirmWithoutSerialSetsUpEveryUnitAsBefore()
        {
            Send("CMD:LoggerConfiguration,LoggerID:21-357,Rate:fast,Interval:20,BatchID:B,BatchChannels:5 6");

            Assert.IsNotNull(_host1.TakePendingReconfigureReason());
            Assert.IsNotNull(_host2.TakePendingReconfigureReason());
        }

        [TestMethod]
        public void AStopWithTheSerialStopsItsUnitOnly()
        {
            Send("{\"CMD\":\"Status\",\"Value\":\"Stop\",\"LoggerSerial\":\"0021357\",\"DeviceID\":\"21-357\"}");
            Tick();

            Assert.AreEqual(1, _bl2.StopScanningCallCount);
            Assert.AreEqual(0, _bl1.StopScanningCallCount);
            Assert.IsFalse(_host1.ScanStopped);
        }

        [TestMethod]
        public void AStopWithoutSerialFollowsTheLoggersBinding()
        {
            Send("CMD:\"LoggerConfiguration\",LoggerID:\"21-337\",LoggerSerial:\"0021337\",Rate:\"slow\","
                 + "Interval:\"10\",BatchID:\"B\",BatchChannels:\"1 2\"");

            Send("CMD:Status,Value:Stop,DeviceID:21-337");
            Tick();

            Assert.AreEqual(1, _bl1.StopScanningCallCount);
            Assert.AreEqual(0, _bl2.StopScanningCallCount);
        }

        [TestMethod]
        public void AStopForAnUnboundLoggerSkipsAUnitBoundToAnother()
        {
            LoggerUnitBindings.Bind("21-337", "0021337");

            Send("CMD:Status,Value:Stop,DeviceID:21-888");
            Tick();

            Assert.AreEqual(0, _bl1.StopScanningCallCount, "21-337's unit");
            Assert.AreEqual(1, _bl2.StopScanningCallCount);
        }

        [TestMethod]
        public void AStopForAnUnpluggedUnitDoesNotStopTheOther()
        {
            Send(Configure357);
            HardwareBL_Settings.UnregisterActiveUnit(Family, Unit2);

            Send("{\"CMD\":\"Status\",\"Value\":\"Stop\",\"LoggerSerial\":\"0021357\",\"DeviceID\":\"21-357\"}");
            Tick();

            Assert.AreEqual(0, _bl1.StopScanningCallCount);
            Assert.IsFalse(_host1.ScanStopped);
        }

        [TestMethod]
        public void AnUnpluggedLoggersIdIsNotGivenToAnotherUnit()
        {
            var serialLess = Logger("FLUKE,2625A,0,M5.5.1 A6.00 D1.0\r\n", ScanningBL());
            var tab = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(tab, Configure357);
            HardwareBL_Settings.UnregisterActiveUnit(Family, Unit2);

            Assert.IsNull(ServerCore.ResolveAndRememberLoggerId(tab, serialLess));
        }

        private const string Configure888 = "CMD:\"LoggerConfiguration\",LoggerID:\"21-888\",LoggerSerial:\"0021888\","
                                            + "Rate:\"slow\",Interval:\"10\",BatchID:\"B9\",BatchChannels:\"1\"";

        [TestMethod]
        public void ALoggerWhoseUnitIsNotConnectedDoesNotNameAUnitWithAnotherSerial()
        {
            // review round 3: 21-888's unit (0021888) was never seen; the units here report other serials
            var tab = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(tab, Configure888);

            Assert.IsNull(ServerCore.ResolveAndRememberLoggerId(tab, _host1));
            Assert.IsNull(_host1.LastKnownLoggerId);
        }

        [TestMethod]
        public void ALoggerWhoseUnitIsNotConnectedDoesNotLabelAUnitWithAnotherSerial()
        {
            var tab = new WebSocketDeviceHost(_server.MainEventsBus, new MockComLayer(), "WS");
            Send(tab, Configure888);
            Send(tab, "CMD:\"SensorsAssociation\",LoggerID:\"21-888\",LoggerSerial:\"0021888\",DeviceID:\"31-98\","
                      + "BatchID:\"B9\",BatchChannels:\"1\",SendData:\"true\"");

            ServerCore.SelectLabels(tab, _host1, out var labels, out var fallback);

            Assert.IsFalse(labels.ContainsKey(1), "31-98 is 21-888's sensor, not this unit's");
            Assert.IsNull(fallback.DeviceId);
            Assert.IsNull(fallback.LoggerId);
        }

        [TestMethod]
        public void AStopForALoggerWhoseUnitIsNotConnectedStopsNoUnitWithAnotherSerial()
        {
            Send("{\"CMD\":\"Status\",\"Value\":\"Stop\",\"LoggerSerial\":\"0021888\",\"DeviceID\":\"21-888\"}");
            Tick();

            Assert.AreEqual(0, _bl1.StopScanningCallCount);
            Assert.AreEqual(0, _bl2.StopScanningCallCount);
        }

        [TestMethod]
        public void AStartResumesOnlyTheStoppedUnitOfThatLogger()
        {
            Send("{\"CMD\":\"Status\",\"Value\":\"Stop\",\"LoggerSerial\":\"0021337\",\"DeviceID\":\"21-337\"}");
            Send("{\"CMD\":\"Status\",\"Value\":\"Stop\",\"LoggerSerial\":\"0021357\",\"DeviceID\":\"21-357\"}");
            Tick();

            Send("{\"CMD\":\"Status\",\"Value\":\"Start\",\"LoggerSerial\":\"0021357\",\"DeviceID\":\"21-357\"}");

            Assert.IsTrue(_host1.ScanStopped, "21-337 stays stopped");
            Assert.IsFalse(_host2.ScanStopped);
        }
    }
}
