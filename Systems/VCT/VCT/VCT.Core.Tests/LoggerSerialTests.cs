using Maba.VCT.Common.Protocol_Parser;
using Maba.VCT.Common.Protocol_Parser.WebSocketMessage;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1129: the web app names a logger's unit with LoggerSerial (MeasurementDevices.SerialNumber), and the
    /// station keeps which logger is which unit in <see cref="LoggerUnitBindings"/>.
    /// </summary>
    [TestClass]
    public class LoggerSerialTests
    {
        private WebSocketProtocolParaser _parser;
        private BaseMessage _parsed;

        [TestInitialize]
        public void Setup()
        {
            LoggerUnitBindings.Clear();
            _parser = new WebSocketProtocolParaser();
            _parser.OnPacket = (s, e) => _parsed = e.P as BaseMessage;
        }

        [TestCleanup]
        public void Cleanup()
        {
            LoggerUnitBindings.Clear();
        }

        #region Parser

        [TestMethod]
        public void LoggerConfiguration_SerialBeforeBatchChannelsBelongsToThatLogger()
        {
            _parser.OnData("{\"CMD\":\"LoggerConfiguration\",\"LoggerID\":\"21-337\",\"LoggerSerial\":\"0021337\",\"IP\":\"\","
                           + "\"Rate\":\"1\",\"Interval\":\"10\",\"BatchID\":\"B1\",\"BatchChannels\":\"1,2\","
                           + "\"LoggerID\":\"21-357\",\"LoggerSerial\":\"0021357\",\"IP\":\"\",\"Rate\":\"2\",\"Interval\":\"20\","
                           + "\"BatchID\":\"B2\",\"BatchChannels\":\"3\"}");

            var msg = (LoggerConfigurationMessage)_parsed;
            Assert.AreEqual(2, msg.Loggers.Count);
            Assert.AreEqual("0021337", msg.Loggers[0].LoggerSerial);
            Assert.AreEqual("0021357", msg.Loggers[1].LoggerSerial);
        }

        [TestMethod]
        public void LoggerConfiguration_SerialAfterBatchChannelsGoesToTheNextEntry()
        {
            // BatchChannels closes an entry; a serial sent after it is not the closed logger's
            _parser.OnData("CMD:LoggerConfiguration,LoggerID:21-337,Rate:1,Interval:10,BatchID:B1,BatchChannels:1,LoggerSerial:0021337");

            var msg = (LoggerConfigurationMessage)_parsed;
            Assert.AreEqual(1, msg.Loggers.Count);
            Assert.IsNull(msg.Loggers[0].LoggerSerial);
        }

        [TestMethod]
        public void LoggerConfiguration_WithoutSerialLeavesItNull()
        {
            _parser.OnData("CMD:LoggerConfiguration,LoggerID:21-337,Rate:1,Interval:10,BatchID:B1,BatchChannels:1");

            Assert.IsNull(((LoggerConfigurationMessage)_parsed).Loggers[0].LoggerSerial);
        }

        [TestMethod]
        public void LoggerConfiguration_ZerosOrBlankMeanNoSerial()
        {
            _parser.OnData("CMD:LoggerConfiguration,LoggerID:21-337,LoggerSerial:0,Rate:1,BatchChannels:1,"
                           + "LoggerID:21-357,LoggerSerial: ,Rate:1,BatchChannels:2");

            var msg = (LoggerConfigurationMessage)_parsed;
            Assert.IsNull(msg.Loggers[0].LoggerSerial, "serial 0");
            Assert.IsNull(msg.Loggers[1].LoggerSerial, "blank");
        }

        [TestMethod]
        public void SensorsAssociation_ParsesTheSerial()
        {
            _parser.OnData("{\"CMD\":\"SensorsAssociation\",\"LoggerID\":\"21-357\",\"LoggerSerial\":\"0021357\",\"DeviceID\":\"S1\","
                           + "\"BatchChannels\":\"1\",\"SendData\":\"true\"}");

            Assert.AreEqual("0021357", ((SensorsAssociationMessage)_parsed).LoggerSerial);
        }

        [TestMethod]
        public void Status_ParsesTheSerialEvenAsTheLastField()
        {
            _parser.OnData("{\"CMD\":\"Status\",\"Value\":\"Stop\",\"DeviceID\":\"21-357\",\"LoggerSerial\":\"0021357\"}");

            var msg = (StatusMessage)_parsed;
            Assert.AreEqual("0021357", msg.LoggerSerial, "the closing brace is not part of the serial");
            Assert.AreEqual("Stop", msg.Value);
        }

        [TestMethod]
        public void Serial_KeepsLettersAndDigitsOnly()
        {
            _parser.OnData("CMD:Status,Value:Stop,LoggerSerial:GEY 150853,DeviceID:31-80");

            Assert.AreEqual("GEY150853", ((StatusMessage)_parsed).LoggerSerial);
        }

        #endregion

        #region Bindings

        [TestMethod]
        public void Bind_BothDirections()
        {
            Assert.IsTrue(LoggerUnitBindings.Bind("21-337", "0021337"));

            Assert.AreEqual("21337", LoggerUnitBindings.SerialOf("21-337"));
            Assert.AreEqual("21-337", LoggerUnitBindings.LoggerIdOf("0021337"));
            Assert.AreEqual("21-337", LoggerUnitBindings.LoggerIdOf("21337"), "leading zeros");
            Assert.AreEqual("21-337", LoggerUnitBindings.LoggerIdOfDevice("FLUKE,2625A_0021337"));
            Assert.IsNull(LoggerUnitBindings.LoggerIdOfDevice("FLUKE,2625A"), "a model-only SN names no unit");
            Assert.IsTrue(LoggerUnitBindings.Any);
        }

        [TestMethod]
        public void Bind_SameAgainIsNoChange()
        {
            LoggerUnitBindings.Bind("21-337", "0021337");

            Assert.IsFalse(LoggerUnitBindings.Bind("21-337", "21337"));
        }

        [TestMethod]
        public void Bind_ALoggerMovedToAnotherUnitFreesTheOldOne()
        {
            LoggerUnitBindings.Bind("21-337", "0021337");
            LoggerUnitBindings.Bind("21-337", "0021357");

            Assert.IsNull(LoggerUnitBindings.LoggerIdOf("0021337"));
            Assert.AreEqual("21-337", LoggerUnitBindings.LoggerIdOf("0021357"));
        }

        [TestMethod]
        public void Bind_AUnitTakenByAnotherLoggerUnbindsTheFirst()
        {
            LoggerUnitBindings.Bind("21-337", "0021337");
            LoggerUnitBindings.Bind("21-999", "0021337");

            Assert.IsNull(LoggerUnitBindings.SerialOf("21-337"));
            Assert.AreEqual("21-999", LoggerUnitBindings.LoggerIdOf("0021337"));
        }

        [TestMethod]
        public void Bind_NoSerialOrNoIdBindsNothing()
        {
            Assert.IsFalse(LoggerUnitBindings.Bind("21-337", "0"));
            Assert.IsFalse(LoggerUnitBindings.Bind("21-337", ""));
            Assert.IsFalse(LoggerUnitBindings.Bind("21-337", null));
            Assert.IsFalse(LoggerUnitBindings.Bind(" ", "0021337"));
            Assert.IsFalse(LoggerUnitBindings.Any);
        }

        #endregion
    }
}
