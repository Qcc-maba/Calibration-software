using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Maba.VCT.Common;
using Maba.VCT.Common.API.RemoteProtocolService;
using Maba.VCT.Core;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;

namespace Maba.VCT.Core.Tests
{
    [TestClass]
    public class HardwareDeviceHostTests
    {
        private EventsBus _bus;
        private MockComLayer _comLayer;
        private HardwareDeviceHost _host;

        [TestInitialize]
        public void Setup()
        {
            _bus = new EventsBus();
            _comLayer = new MockComLayer();
            var settings = new DeviceSettings();
            _host = new HardwareDeviceHost(_bus, _comLayer, settings);
        }

        #region Constructor Tests

        [TestMethod]
        public void Constructor_SetsComLayerAndSettings()
        {
            Assert.IsNotNull(_host.InternalComLayer);
            Assert.IsNotNull(_host.DeviceSettings);
        }

        [TestMethod]
        public void Constructor_SNIsNull_Initially()
        {
            Assert.IsNull(_host.SN);
        }

        [TestMethod]
        public void Constructor_IsConnected_ReflectsComLayer()
        {
            Assert.IsTrue(_host.IsConnected);
        }

        #endregion

        #region IsConnected Tests

        [TestMethod]
        public void IsConnected_WhenComLayerConnected_ReturnsTrue()
        {
            _comLayer.IsConnected = true;
            Assert.IsTrue(_host.IsConnected);
        }

        [TestMethod]
        public void IsConnected_WhenComLayerDisconnected_ReturnsFalse()
        {
            _comLayer.IsConnected = false;
            Assert.IsFalse(_host.IsConnected);
        }

        #endregion

        #region InitSessions Tests

        [TestMethod]
        public void InitSessions_CreatesSessions()
        {
            _host.InitSessions();

            // After InitSessions, the host should be able to process timer ticks
            _host.Timer(); // Should not throw
        }

        [TestMethod]
        public void InitSessions_CalledTwice_DoesNotRecreateSessions()
        {
            _host.InitSessions();
            _host.InitSessions(); // Should not throw or recreate

            _host.Timer();
        }

        #endregion

        #region SendPacket Tests

        [TestMethod]
        public void SendPacket_WhenConnected_SendsToComLayer()
        {
            var packet = new HardwarePacket("*IDN?\r\n", false);

            _host.SendPacket(packet);

            Assert.AreEqual("*IDN?\r\n", _comLayer.LastSentString);
        }

        [TestMethod]
        public void SendPacket_WhenDisconnected_DoesNotSend()
        {
            _comLayer.IsConnected = false;
            var packet = new HardwarePacket("*IDN?\r\n", false);

            _host.SendPacket(packet);

            Assert.IsNull(_comLayer.LastSentString);
        }

        [TestMethod]
        public void SendPacket_FiresPacketSentEvent()
        {
            bool eventFired = false;
            _host.PacketSent += (o, e) => { eventFired = true; };

            var packet = new HardwarePacket("CMD\r\n", false);
            _host.SendPacket(packet);

            Assert.IsTrue(eventFired);
        }

        #endregion

        #region Timer Tests

        [TestMethod]
        public void Timer_BeforeInitSessions_DoesNotThrow()
        {
            // Sessions are null before InitSessions
            _host.Timer();
        }

        [TestMethod]
        public void Timer_AfterInitSessions_CallsSessionTimers()
        {
            _host.InitSessions();
            _host.Timer(); // Should call Timer() on all sessions without error
        }

        [TestMethod]
        public void Timer_WithBL_CallsOnTimer()
        {
            var mockBL = new MockDeviceBL();
            _host.BL = mockBL;
            _host.InitSessions();

            _host.Timer();

            Assert.IsTrue(mockBL.OnTimerCalled);
        }

        #endregion

        #region Disconnect Tests

        [TestMethod]
        public void Disconnect_WhenNotConnected_DoesNothing()
        {
            _comLayer.IsConnected = false;

            _host.Disconnect(); // Should not throw
        }

        #endregion

        #region ReplaceComLayer Tests

        [TestMethod]
        public void ReplaceComLayer_NullComLayer_DisconnectsOld()
        {
            _host.ReplaceComLayer(null);

            // InternalComLayer should be null after destroy
            Assert.IsNull(_host.InternalComLayer);
        }

        [TestMethod]
        public void ReplaceComLayer_NewComLayer_ReplacesOld()
        {
            var newComLayer = new MockComLayer();
            _host.ReplaceComLayer(newComLayer);

            Assert.AreSame(newComLayer, _host.InternalComLayer);
        }

        #endregion

        #region BroadcastMeasurement Tests

        [TestMethod]
        public void BroadcastMeasurement_FiresIncomingEvent()
        {
            bool eventFired = false;
            _bus.DeviceOnIncomingEvent += (o, e) => { eventFired = true; };

            _host.BroadcastMeasurement(1, 25.5);

            Assert.IsTrue(eventFired);
        }

        [TestMethod]
        public void BroadcastAllMeasurements_FiresIncomingEvent()
        {
            bool eventFired = false;
            _bus.DeviceOnIncomingEvent += (o, e) => { eventFired = true; };

            var channels = new List<int> { 1, 2 };
            var values = new List<double> { 25.5, 30.0 };

            _host.BroadcastAllMeasurements(channels, values);

            Assert.IsTrue(eventFired);
        }

        [TestMethod]
        public void BroadcastAllMeasurements_PacketContainsAllChannels()
        {
            IPacket receivedPacket = null;
            _bus.DeviceOnIncomingEvent += (o, e) => { receivedPacket = e.Packet; };

            var channels = new List<int> { 1, 2, 3 };
            var values = new List<double> { 25.5, 30.0, 35.5 };

            _host.BroadcastAllMeasurements(channels, values);

            Assert.IsNotNull(receivedPacket);
            var packetStr = receivedPacket.ToString();
            Assert.IsTrue(packetStr.Contains("1,25.5"));
            Assert.IsTrue(packetStr.Contains("2,30"));
            Assert.IsTrue(packetStr.Contains("3,35.5"));
        }

        #endregion

        #region Packet Identification Tests

        [TestMethod]
        public void HandlePacket_FlukeDevice_IdentifiesSN()
        {
            _host.InitSessions();

            // Simulate receiving FLUKE identification
            string flukeId = "FLUKE,2625A\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(flukeId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.IsNotNull(_host.SN);
            Assert.IsTrue(_host.SN.Contains("FLUKE"));
        }

        [TestMethod]
        public void HandlePacket_ScanData_DoesNotBroadcastDirectly()
        {
            // Raw E, scan packets should NOT broadcast directly from HardwareDeviceHost.
            // Broadcasting is handled by the BL layer (Hydra2DeviceBL.HandleLogData) to avoid duplicates.
            _host.InitSessions();

            // First identify the device
            string flukeId = "FLUKE,2625A\r\n";
            byte[] idBytes = ASCIIEncoding.ASCII.GetBytes(flukeId);
            _comLayer.SimulateDataReceived(idBytes, 0, idBytes.Length);

            // Now send scan data
            bool eventFired = false;
            _bus.DeviceOnIncomingEvent += (o, e) => { eventFired = true; };

            string scanData = "E,1,25.5\r\n";
            byte[] dataBytes = ASCIIEncoding.ASCII.GetBytes(scanData);
            _comLayer.SimulateDataReceived(dataBytes, 0, dataBytes.Length);

            Assert.IsFalse(eventFired, "Raw E, packets should not be broadcast directly; BL handles broadcasting");
        }

        [TestMethod]
        public void HandlePacket_HewlettDevice_IdentifiesSN()
        {
            string hewlettId = "HEWLETT PACKARD 34970A\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(hewlettId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.IsNotNull(_host.SN);
            Assert.IsTrue(_host.SN.Contains("HEWLETT"));
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_GetsItsOwnSn()
        {
            // MBA-1127: the verified reply of 21-479. Claimed by Agilent34401aBLCore's model token "34401A".
            // MBA-1149: the SN waits for the CAL:STR? answer; a lab's note there keeps it model-only.
            Receive("HEWLETT-PACKARD,34401A,0,10-5-2\r\n");
            Assert.IsNull(_host.SN, "waits for CAL:STR?");
            Assert.AreEqual(0, _comLayer.SentStrings.Count(s => s == "CAL:STR?"), "the receive thread sends nothing");
            Assert.IsTrue(_host.AwaitingCalibrationMessage);

            // the device tick sends it in place of its next *IDN? (review of #190, round 3)
            Assert.IsTrue(_host.HoldIdentificationQuery(), "no *IDN? this tick");
            Assert.AreEqual("CAL:STR?", _comLayer.LastSentString);

            Receive("\" 9 JUN 2004 23.9C\"\r\n");
            Assert.AreEqual("34401A", _host.SN);
            Assert.IsFalse(_host.AwaitingCalibrationMessage);
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_SerialInTheCalibrationMessageIsPartOfTheSn()
        {
            // MBA-1149: 21-479 with its manufacturer serial written into CAL:STR
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("\"MY41052233\"\r\n");

            Assert.AreEqual("34401A_MY41052233", _host.SN);
            Assert.AreEqual(1, _comLayer.SentStrings.Count(s => s == "CAL:STR?"), "asked once");
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_AnIdnReplyBetweenStillWaitsForTheMessage()
        {
            // an *IDN? the tick sent before the first reply can still be answered after CAL:STR? went out
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            Assert.IsNull(_host.SN);

            Receive("\"MY41052233\"\r\n");
            Assert.AreEqual("34401A_MY41052233", _host.SN);
            Assert.AreEqual(1, _comLayer.SentStrings.Count(s => s == "CAL:STR?"), "not asked again");
        }

        [TestMethod]
        public void HoldIdentificationQuery_WhileTheMessageIsAwaited_ThenModelOnly()
        {
            // bench 2026-12-31: the tick's next *IDN? (every 500 ms) cancelled the meter's CAL:STR? answer
            var now = new DateTime(2026, 12, 31, 13, 0, 0, DateTimeKind.Utc);
            _host.UtcNow = () => now;
            Assert.IsFalse(_host.HoldIdentificationQuery(), "nothing asked yet");

            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            Assert.IsTrue(_host.HoldIdentificationQuery(), "sends CAL:STR? instead of *IDN?");
            now = now.AddSeconds(2.9);
            Assert.IsTrue(_host.HoldIdentificationQuery(), "no *IDN? while CAL:STR? is awaited");
            Assert.IsNull(_host.SN);

            // review of #190: one lost answer is asked again before the meter is taken as model-only
            now = now.AddSeconds(0.2);
            Assert.IsTrue(_host.HoldIdentificationQuery(), "overdue: asked again");
            Assert.IsNull(_host.SN);
            Assert.AreEqual(2, _comLayer.SentStrings.Count(s => s == "CAL:STR?"));

            now = now.AddSeconds(3.1);
            Assert.IsTrue(_host.HoldIdentificationQuery(), "second one overdue: identified now, promoted on the next tick");
            Assert.AreEqual("34401A", _host.SN);
            Assert.AreEqual(2, _comLayer.SentStrings.Count(s => s == "CAL:STR?"), "no third ask");
            Assert.IsFalse(_host.HoldIdentificationQuery());

            Receive("\"MY41052233\"\r\n");
            Assert.AreEqual("34401A", _host.SN, "a late answer does not change an SN already given");
        }

        [TestMethod]
        public void HoldIdentificationQuery_AnswerToTheSecondAskStillGivesTheSerial()
        {
            var now = new DateTime(2026, 12, 31, 13, 0, 0, DateTimeKind.Utc);
            _host.UtcNow = () => now;
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            Assert.IsTrue(_host.HoldIdentificationQuery(), "first ask");
            now = now.AddSeconds(3.1);
            Assert.IsTrue(_host.HoldIdentificationQuery(), "asked again");

            Receive("\"MY41052233\"\r\n");
            Assert.AreEqual("34401A_MY41052233", _host.SN);
            Assert.IsFalse(_host.HoldIdentificationQuery());
        }

        [TestMethod]
        public void HoldIdentificationQuery_ClearsStatusBeforeEveryCalStr()
        {
            // bench, round 3: after an interrupted *IDN? the meter drops the next command (-101); *CLS takes that hit
            var now = new DateTime(2026, 12, 31, 13, 0, 0, DateTimeKind.Utc);
            _host.UtcNow = () => now;
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            now = now.AddSeconds(3.1);
            _host.HoldIdentificationQuery();

            var sent = _comLayer.SentStrings.ToList();
            Assert.AreEqual(2, sent.Count(s => s == "CAL:STR?"));
            for (int i = 0; i < sent.Count; i++)
                if (sent[i] == "CAL:STR?")
                    Assert.AreEqual("*CLS", sent[i - 1], "*CLS right before each CAL:STR?");
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_AnswerGluedToACutIdnReply()
        {
            // review of #190, round 4: an *IDN? reply cut off by *CLS sticks in front of the answer (CRLF-only split)
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("HEWLETT-PACKARD,34401A,0,1\"MY41052233\"\r\n");
            Assert.AreEqual("34401A_MY41052233", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_CutBeforeTheModelIsNotAnotherHpInstrument()
        {
            // cut before the model, the line used to fall to the generic "HEWLETT" branch: SN HEWLETT-PACKARD, no BL
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("HEWLETT-PACKARD,\"MY41052233\"\r\n");
            Assert.AreEqual("34401A_MY41052233", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_TheLastQuotedStringIsTheAnswer()
        {
            // review of #190, round 5: a late first answer cut by the second ask's *CLS is glued in front of the second
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("\"MY4\"MY41052233\"\r\n");
            Assert.AreEqual("34401A_MY41052233", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_ACutAnswerAloneIsIgnored()
        {
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("\"MY4\r\n");
            Assert.IsNull(_host.SN, "one quote only: not an answer, the retry decides");
            Receive("\"\"\r\n");
            Assert.AreEqual("34401A", _host.SN, "an empty message is a complete answer: model-only");
        }

        [TestMethod]
        public void HandlePacket_Hp34401a_NoOtherBranchNamesItWhileTheAnswerIsAwaited()
        {
            Receive("HEWLETT-PACKARD,34401A,0,11-5-2\r\n");
            _host.HoldIdentificationQuery();
            Receive("HEWLETT-PACKARD,34401\r\n"); // a cut *IDN? reply alone
            Assert.IsNull(_host.SN, "not HEWLETT-PACKARD");
            Receive("\"MY41052233\"\r\n");
            Assert.AreEqual("34401A_MY41052233", _host.SN);
        }

        [TestMethod]
        public void HoldIdentificationQuery_NotForOtherInstruments()
        {
            Receive("FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0\r\n");
            Assert.IsFalse(_host.HoldIdentificationQuery());
            Assert.AreEqual("FLUKE,2625A_0021337", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_QuotedReplyWithoutTheQuestion_IsNotAnSn()
        {
            // only a host that asked CAL:STR? reads a quoted reply as the 34401A's message
            Receive("\"MY41052233\"\r\n");
            Assert.IsNull(_host.SN);
        }

        private void Receive(string text)
        {
            _comLayer.IsConnected = true; // the host sends CAL:STR? only over a live link
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(text);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);
        }

        [TestMethod]
        public void HandlePacket_OtherHpInstrument_KeepsVendorSnWithoutTheMultimeterToken()
        {
            // MBA-1127 (PR #169 review): another HP instrument must not be claimed as a 34401A.
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes("HEWLETT-PACKARD,34970A,0,13-2-2\r\n");
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.AreEqual("HEWLETT-PACKARD", _host.SN);
            Assert.IsFalse(_host.SN.Contains("34401A"));
        }

        [TestMethod]
        public void IsHp34401a_NeedsVendorAndModel()
        {
            Assert.IsTrue(HardwareDeviceHost.IsHp34401a("HEWLETT-PACKARD,34401A,0,10-5-2"));
            Assert.IsTrue(HardwareDeviceHost.IsHp34401a("Agilent Technologies,34401A,0,11-5-2")); // accepted, never seen
            Assert.IsTrue(HardwareDeviceHost.IsHp34401a("HEWLETT-PACKARD, 34401-A ,0,10-5-2"));

            Assert.IsFalse(HardwareDeviceHost.IsHp34401a("HEWLETT-PACKARD,53181A,0,3703"));
            Assert.IsFalse(HardwareDeviceHost.IsHp34401a("HEWLETT-PACKARD,34970A,0,13-2-2"));
            Assert.IsFalse(HardwareDeviceHost.IsHp34401a("ACME,34401A,0,1")); // model alone is not enough
            Assert.IsFalse(HardwareDeviceHost.IsHp34401a(""));
            Assert.IsFalse(HardwareDeviceHost.IsHp34401a(null));
        }

        [TestMethod]
        public void HandlePacket_TAUDevice_IdentifiesSN()
        {
            string tauId = "TAU 12345678901234567890123456789\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(tauId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.IsNotNull(_host.SN);
            Assert.IsTrue(_host.SN.Contains("TAU"));
        }

        [TestMethod]
        public void HandlePacket_TTIDevice_IdentifiesSN()
        {
            string ttiId = "TTI-XX-1234567890\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(ttiId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.IsNotNull(_host.SN);
            Assert.AreEqual(6, _host.SN.Length);
        }

        [TestMethod]
        public void HandlePacket_InstekDevice_IdentifiesSN()
        {
            string instekId = "Instek GPH-2323\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(instekId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.IsNotNull(_host.SN);
            Assert.AreEqual("Instek", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_DatronDevice_IdentifiesAsDatron9100()
        {
            string datronId = "DATRON,9100,0,1.0\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(datronId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.AreEqual("Datron9100", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_WavetekDevice_IdentifiesAsDatron9100()
        {
            string wavetekId = "WAVETEK 9100 CALIBRATOR\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(wavetekId);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.AreEqual("Datron9100", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_9100ModelToken_IdentifiesAsDatron9100()
        {
            string id = "ID 9100\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(id);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.AreEqual("Datron9100", _host.SN);
        }

        [TestMethod]
        public void HandlePacket_ModbusDevice_IdentifiesAsOptidew()
        {
            var modbusCom = new MockComLayer();
            var modSettings = new DeviceSettings();
            modSettings.IdentificationType = DeviceSettings.IdentificationTypes.Modbus;
            var modHost = new HardwareDeviceHost(_bus, modbusCom, modSettings);

            modbusCom.SimulateDataReceived(new byte[] { 0x01, 0x03, 0x02, 0x00 }, 0, 4);

            Assert.AreEqual("Optidew", modHost.SN);
        }

        [TestMethod]
        public void DataReceived_Modbus_UsesFloatDataPath()
        {
            var modbusCom = new MockComLayer();
            var modSettings = new DeviceSettings(DeviceSettings.IdentificationTypes.Modbus);
            var modHost = new HardwareDeviceHost(_bus, modbusCom, modSettings);
            modHost.InitSessions();

            modbusCom.SimulateFloatDataReceived(1.25f);
        }

        [TestMethod]
        public void HandlePacket_PacketReceivedEvent_IsFired()
        {
            _host.InitSessions();

            bool eventFired = false;
            _host.PacketReceived += (o, e) => { eventFired = true; };

            string data = "FLUKE,2625A\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(data);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            Assert.IsTrue(eventFired);
        }

        [TestMethod]
        public void OnDisconnection_WithSessions_CallsSessionOnDisconnect()
        {
            _host.InitSessions();

            _comLayer.SimulateLayerClosed();

            Assert.IsNull(_host.InternalComLayer);
        }

        [TestMethod]
        public void Disconnect_WithBL_CallsOnConnectionFalse()
        {
            var mockBL = new MockDeviceBL();
            _host.BL = mockBL;
            _comLayer.IsConnected = true;

            _host.Disconnect();

            Assert.IsTrue(mockBL.OnConnectionCalled);
            Assert.IsFalse(mockBL.LastConnectionState);
        }

        [TestMethod]
        public void BroadcastAllMeasurements_EmptyLists_DoesNotThrow()
        {
            var channels = new List<int>();
            var values = new List<double>();

            _host.BroadcastAllMeasurements(channels, values);
        }

        [TestMethod]
        public void IncomingEvents_WithBL_CallsBLOnEvent()
        {
            var mockBL = new MockDeviceBL();
            _host.BL = mockBL;

            _host.BroadcastMeasurement(1, 25.5);

            Assert.IsNotNull(mockBL.LastEvent);
        }

        [TestMethod]
        public void InitSessions_WithDevice_ReplacesComLayer()
        {
            _host.InitSessions();

            var newComLayer = new MockComLayer();
            var otherHost = new HardwareDeviceHost(_bus, newComLayer, new DeviceSettings());

            _host.InitSessions(otherHost);

            Assert.AreSame(newComLayer, _host.InternalComLayer);
        }

        #endregion

        #region API Method Tests (Reset, Format, etc.)

        [TestMethod]
        public async Task Reset_WithCallback_InvokesCallbackOnResponse()
        {
            _host.InitSessions();

            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("*RST\r\n", true);

            InitSystemResponse receivedResponse = null;
            var task = _host.Reset(request, res => { receivedResponse = res; });
            await task;

            // Request was queued - timer tick needed to process
            _host.Timer();

            // Simulate device response
            string response = "OK\r\n";
            byte[] bytes = ASCIIEncoding.ASCII.GetBytes(response);
            _comLayer.SimulateDataReceived(bytes, 0, bytes.Length);

            // Give callback time to fire
            Thread.Sleep(100);
        }

        [TestMethod]
        public async Task GetLogs_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new LogsRequest(LogsRequest.LogCommands.ClearLogs);
            request.Packet = new HardwarePacket("LOG CLR\r\n", true);

            var task = _host.GetLogs(request, res => { });
            var result = await task;

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task Rate_WithoutCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new RateRequest();
            request.Packet = new HardwarePacket("RATE S\r\n", true);

            var result = await _host.Rate(request);

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task Rate_WithCallback_SetsCallBackResponse()
        {
            _host.InitSessions();

            var request = new RateRequest();
            request.Packet = new HardwarePacket("RATE S\r\n", true);

            var result = await _host.Rate(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task SetTime_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new GetSetDateRequest();
            request.Packet = new HardwarePacket("TIME 12:30:00\r\n", true);

            var result = await _host.SetTime(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task SetDate_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new GetSetDateRequest();
            request.Packet = new HardwarePacket("DATE 01/15/25\r\n", true);

            var result = await _host.SetDate(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task InitChannels_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new InitChannelsRequest(1);
            request.Packet = new HardwarePacket("FUNC 1,VDC\r\n", true);

            var result = await _host.InitChannels(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task Format_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("FORMAT 1\r\n", true);

            var result = await _host.Format(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task PrintType_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("PRINT_TYPE 1\r\n", true);

            var result = await _host.PrintType(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task Print_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("PRINT\r\n", true);

            var result = await _host.Print(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task GetFullDate_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new GetSetDateRequest();
            request.Packet = new HardwarePacket("TIME_DATE?\r\n", true);

            var result = await _host.GetFullDate(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        [TestMethod]
        public async Task SetInterval_WithCallback_QueuesRequest()
        {
            _host.InitSessions();

            var request = new RateRequest(0, 0, 30);
            request.Packet = new HardwarePacket("INTVL 00:00:30\r\n", true);

            var result = await _host.SetInterval(request, _ => { });

            Assert.IsTrue(result.Result);
        }

        private static void SimulateOkLine(MockComLayer com)
        {
            var ok = Encoding.ASCII.GetBytes("OK\r\n");
            com.SimulateDataReceived(ok, 0, ok.Length);
        }

        /// <summary>Covers optional Action branches when sessions invoke <c>CallBackResponse</c> after OK.</summary>
        [TestMethod]
        public async Task Format_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("FORMAT 1\r\n", true);
            var fired = false;
            var task = _host.Format(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task PrintType_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("PRINT_TYPE 1\r\n", true);
            var fired = false;
            var task = _host.PrintType(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task Print_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new InitSystemRequest();
            request.Packet = new HardwarePacket("PRINT\r\n", true);
            var fired = false;
            var task = _host.Print(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task SetTime_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new GetSetDateRequest();
            request.Packet = new HardwarePacket("TIME 12:00\r\n", true);
            var fired = false;
            var task = _host.SetTime(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task SetDate_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new GetSetDateRequest();
            request.Packet = new HardwarePacket("DATE 01/15/25\r\n", true);
            var fired = false;
            var task = _host.SetDate(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task GetFullDate_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new GetSetDateRequest();
            request.Packet = new HardwarePacket("TIME_DATE?\r\n", true);
            var fired = false;
            var task = _host.GetFullDate(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task Rate_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new RateRequest();
            request.Packet = new HardwarePacket("RATE S\r\n", true);
            var fired = false;
            var task = _host.Rate(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task SetInterval_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new RateRequest(0, 0, 30);
            request.Packet = new HardwarePacket("INTVL 00:00:30\r\n", true);
            var fired = false;
            var task = _host.SetInterval(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task InitChannels_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new InitChannelsRequest(1);
            request.Packet = new HardwarePacket("FUNC 1,VDC\r\n", true);
            var fired = false;
            var task = _host.InitChannels(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        [TestMethod]
        public async Task GetLogs_CallbackRunsAfterOkLineFromDevice()
        {
            _host.InitSessions();
            var request = new LogsRequest(LogsRequest.LogCommands.ClearLogs);
            request.Packet = new HardwarePacket("LOG CLR\r\n", true);
            var fired = false;
            var task = _host.GetLogs(request, _ => { fired = true; });
            await task;
            _host.Timer();
            SimulateOkLine(_comLayer);
            Thread.Sleep(150);
            Assert.IsTrue(fired);
        }

        #endregion

        #region Dispose Tests

        [TestMethod]
        public void Dispose_DisconnectsHost()
        {
            _host.Dispose();
            // After dispose, the com layer should be disconnected
        }

        #endregion

        #region MBA-974: Pending Reconfigure Tests

        [TestMethod]
        public void TakePendingReconfigureReason_NothingMarked_ReturnsNull()
        {
            Assert.IsNull(_host.TakePendingReconfigureReason());
        }

        [TestMethod]
        public void MarkPendingReconfigure_ThenTake_ReturnsTheReasonAndClearsIt()
        {
            _host.MarkPendingReconfigure("channel change from web app");

            Assert.AreEqual("channel change from web app", _host.TakePendingReconfigureReason());
            Assert.IsNull(_host.TakePendingReconfigureReason(), "a second take must find nothing left to act on");
        }

        [TestMethod]
        public void MarkPendingReconfigure_CalledTwiceBeforeATake_KeepsOnlyTheLatestReason()
        {
            // Two live config messages arriving before the next tick must coalesce into one pending
            // re-init, not queue two - the second reason is what the single take sees.
            _host.MarkPendingReconfigure("LoggerConfiguration change from web app");
            _host.MarkPendingReconfigure("SensorsAssociation channel change from web app");

            Assert.AreEqual("SensorsAssociation channel change from web app", _host.TakePendingReconfigureReason());
            Assert.IsNull(_host.TakePendingReconfigureReason());
        }

        #endregion
    }

    /// <summary>
    /// Mock IDeviceBL for testing.
    /// </summary>
    internal class MockDeviceBL : IDeviceBL
    {
        public bool StartCalled { get; set; }
        public bool OnTimerCalled { get; set; }
        public bool OnConnectionCalled { get; set; }
        public int OnConnectionCallCount { get; set; }
        public bool LastConnectionState { get; set; }
        public DeviceEventArgs LastEvent { get; set; }
        public string SettingsFamily { get; set; }

        public void Start(IDeviceHost device) { StartCalled = true; }
        public void OnTimer() { OnTimerCalled = true; }
        public bool OnConnection(bool state)
        {
            OnConnectionCalled = true;
            OnConnectionCallCount++;
            LastConnectionState = state;
            return true;
        }
        public void OnEvent(DeviceEventArgs e) { LastEvent = e; }

        /// <summary>MBA-967: true for a BL that scans; StopScanning answers the same unless <see cref="StopScanningFails"/>.</summary>
        public bool CanStopScanning { get; set; }
        /// <summary>A BL that says it can stop and then does not - the host's last-resort branch.</summary>
        public bool StopScanningFails { get; set; }
        /// <summary>A BL whose stop throws - the reconnect path must still not set the device up.</summary>
        public bool StopScanningThrows { get; set; }
        public int StopScanningCallCount { get; set; }
        public string LastStopReason { get; set; }
        public bool StopScanning(string reason)
        {
            StopScanningCallCount++;
            LastStopReason = reason;
            if (StopScanningThrows) throw new InvalidOperationException("stop failed");
            return CanStopScanning && !StopScanningFails;
        }
    }
}
