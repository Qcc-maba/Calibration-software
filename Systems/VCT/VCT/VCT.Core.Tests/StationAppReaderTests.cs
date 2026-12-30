using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading.Tasks;
using Maba.DAL.BaseDAL;
using Maba.VCT.Core.Journal;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1079: a station in relay mode has no SQL connection string; VCT's reference reads go to the station's web
    /// app, which answers a typed table that must read back exactly as the SQL reader did.
    /// </summary>
    [TestClass]
    public class StationAppReaderTests
    {
        [TestMethod]
        public void RelayMode_IsTheAbsenceOfAConnectionString()
        {
            Assert.IsTrue(StationAppReader.IsActiveFor(new ConnectionStringSettingsCollection()));
            Assert.IsTrue(StationAppReader.IsActiveFor(new ConnectionStringSettingsCollection
            {
                new ConnectionStringSettings("REMOTE_DATABASE_URL", "  "),
            }), "a blank one is none");
            Assert.IsFalse(StationAppReader.IsActiveFor(new ConnectionStringSettingsCollection
            {
                new ConnectionStringSettings("REMOTE_DATABASE_URL", "Server=x;Database=CalibratorProd;"),
            }));
            Assert.IsFalse(StationAppReader.IsActiveFor(new ConnectionStringSettingsCollection
            {
                new ConnectionStringSettings("KyulanSyncDB", "Server=x;Database=Calibrator;"),
            }));
        }

        [TestMethod]
        public void ParseTable_TypesTheColumns_SoTheSqlReadersReadItUnchanged()
        {
            var table = StationAppReader.ParseTable(
                "{\"columns\":[{\"name\":\"ID\",\"type\":\"int\"},{\"name\":\"Value1\",\"type\":\"float\"},{\"name\":\"Model\",\"type\":\"string\"}," +
                "{\"name\":\"Live\",\"type\":\"bool\"},{\"name\":\"At\",\"type\":\"datetime\"}]," +
                "\"rows\":[[7,20,\"2625A\",true,\"2026-12-30T08:00:00.000Z\"],[8,20.25,null,false,null]]}");

            using (var r = table.CreateDataReader())
            {
                Assert.IsTrue(r.Read());
                Assert.AreEqual(7, r.GetInt32(0), "GetInt32 needs an int column (CalibratorDeviceConfigFromDb)");
                Assert.AreEqual(20d, Convert.ToDouble(r.GetValue(r.GetOrdinal("Value1"))));
                Assert.AreEqual("2625A", r.GetString(2));
                Assert.IsTrue(r.GetBoolean(3));
                Assert.AreEqual(new DateTime(2026, 12, 30, 8, 0, 0, DateTimeKind.Utc), r.GetDateTime(4).ToUniversalTime());

                Assert.IsTrue(r.Read());
                Assert.AreEqual(20.25, r.GetDouble(1));
                Assert.IsTrue(r.IsDBNull(2));
                Assert.IsTrue(r.IsDBNull(4));
                Assert.AreEqual(DBNull.Value, r["Model"], "a null cell is DBNull, as SQL gives it");
                Assert.IsFalse(r.Read());
            }
        }

        [TestMethod]
        public void ParseTable_AnEmptyResultKeepsItsColumns_SoNoRowsStaysAnAnswer()
        {
            var table = StationAppReader.ParseTable("{\"columns\":[{\"name\":\"Value1\",\"type\":\"string\"},{\"name\":\"Deviation\",\"type\":\"string\"}],\"rows\":[]}");

            using (var r = table.CreateDataReader())
            {
                // CalibrationRepository asks for the columns by name before reading: no certificate on file, not a failed read
                Assert.AreEqual(0, r.GetOrdinal("Value1"));
                Assert.AreEqual(1, r.GetOrdinal("Deviation"));
                Assert.IsFalse(r.Read());
            }
        }

        [TestMethod]
        public void ParseTable_RefusesWhatIsNotATable()
        {
            Assert.ThrowsException<FormatException>(() => StationAppReader.ParseTable("{\"error\":\"x\"}"));
            Assert.ThrowsException<FormatException>(() => StationAppReader.ParseTable("{\"columns\":[{\"type\":\"int\"}],\"rows\":[]}"));
            Assert.ThrowsException<FormatException>(() =>
                StationAppReader.ParseTable("{\"columns\":[{\"name\":\"a\",\"type\":\"int\"}],\"rows\":[[1,2]]}"));
        }

        [TestMethod]
        public async Task Read_PostsTheNamedRead_AndReturnsTheTable()
        {
            using (var server = new OneShotHttpServer(200, "{\"columns\":[{\"name\":\"MabaID\",\"type\":\"string\"},{\"name\":\"IP\",\"type\":\"string\"}],\"rows\":[[\"31-83\",\"10.3.3.5:3490\"]]}"))
            {
                using (var r = await StationAppReader.ReadAsync(
                    "stationNetworkLoggers",
                    new Dictionary<string, object> { ["workstationName"] = "STATION-7" },
                    TimeSpan.FromSeconds(10),
                    server.BaseUrl))
                {
                    Assert.IsTrue(r.Read());
                    Assert.AreEqual("31-83", r["MabaID"] as string);
                    Assert.AreEqual("10.3.3.5:3490", r["IP"] as string);
                }

                var request = await server.Request;
                StringAssert.StartsWith(request.RequestLine, "POST " + StationAppReader.ReadPath + " ");
                StringAssert.Contains(request.Body, "\"name\":\"stationNetworkLoggers\"");
                StringAssert.Contains(request.Body, "\"workstationName\":\"STATION-7\"");
            }
        }

        [TestMethod]
        public async Task Read_AnErrorAnswer_ThrowsWithItsStatusAndMessage()
        {
            using (var server = new OneShotHttpServer(503, "{\"error\":\"no session: nobody has signed in on this station since the app started\"}"))
            {
                var ex = await Assert.ThrowsExceptionAsync<StationAppReadException>(() =>
                    StationAppReader.ReadAsync("certificate", new Dictionary<string, object> { ["mabaId"] = "21-337" }, TimeSpan.FromSeconds(10), server.BaseUrl));

                Assert.AreEqual(503, ex.Status);
                Assert.AreEqual("certificate", ex.ReadName);
                StringAssert.Contains(ex.Message, "no session");
            }
        }

        [TestMethod]
        public async Task Read_NoAppListening_ThrowsWithStatusZero()
        {
            var port = FreePort();
            var ex = await Assert.ThrowsExceptionAsync<StationAppReadException>(() =>
                StationAppReader.ReadAsync("certificate", null, TimeSpan.FromSeconds(10), "http://127.0.0.1:" + port));

            Assert.AreEqual(0, ex.Status);
            StringAssert.Contains(ex.Message, "did not answer");
        }

        [TestMethod]
        public void StationDatabase_RelayMode_TakesTheTargetFromMabaDbTarget()
        {
            Func<string, string> asksStage = name => name == StationDatabase.TargetVariable ? "stage" : null;

            Assert.AreEqual(StationDatabase.Stage, StationDatabase.TargetWithoutConnection(asksStage));
            Assert.AreEqual(StationDatabase.Prod, StationDatabase.TargetWithoutConnection(_ => null), "as a PROD build");
            Assert.AreEqual(StationDatabase.Prod, StationDatabase.TargetWithoutConnection(_ => "prod"));

            var none = new ConnectionStringSettingsCollection();
            StringAssert.Contains(StationDatabase.Apply(none, asksStage), "STAGE through the station app");
            StringAssert.Contains(StationDatabase.Apply(none, _ => null), "PROD through the station app");

            // a test build that ships only the STAGE entry still switches to it, as before
            var stageOnly = new ConnectionStringSettingsCollection
            {
                new ConnectionStringSettings(StationDatabase.StageName, "Server=x;Database=Calibrator;"),
            };
            StringAssert.Contains(StationDatabase.Apply(stageOnly, asksStage), "STAGE (");
            Assert.IsNotNull(stageOnly[StationDatabase.MainName]);
        }

        private static int FreePort()
        {
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start();
            var port = ((IPEndPoint)listener.LocalEndpoint).Port;
            listener.Stop();
            return port;
        }

        /// <summary>Answers one HTTP request with a fixed status and JSON body, and keeps what was asked.</summary>
        private sealed class OneShotHttpServer : IDisposable
        {
            public sealed class Received
            {
                public string RequestLine;
                public string Body;
            }

            private readonly TcpListener _listener;
            public string BaseUrl { get; }
            public Task<Received> Request { get; }

            public OneShotHttpServer(int status, string json)
            {
                _listener = new TcpListener(IPAddress.Loopback, 0);
                _listener.Start();
                BaseUrl = "http://127.0.0.1:" + ((IPEndPoint)_listener.LocalEndpoint).Port;
                Request = Task.Run(() => Serve(status, json));
            }

            private async Task<Received> Serve(int status, string json)
            {
                using (var client = await _listener.AcceptTcpClientAsync())
                using (var stream = client.GetStream())
                {
                    var reader = new StreamReader(stream, Encoding.UTF8, false, 1024, leaveOpen: true);
                    var requestLine = await reader.ReadLineAsync();
                    var length = 0;
                    string line;
                    while (!string.IsNullOrEmpty(line = await reader.ReadLineAsync()))
                    {
                        if (line.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase))
                        {
                            length = int.Parse(line.Substring("Content-Length:".Length).Trim());
                        }
                    }
                    var buffer = new char[length];
                    var read = 0;
                    while (read < length)
                    {
                        var n = await reader.ReadAsync(buffer, read, length - read);
                        if (n == 0) break;
                        read += n;
                    }

                    var body = Encoding.UTF8.GetBytes(json);
                    var head = Encoding.ASCII.GetBytes(
                        "HTTP/1.1 " + status + " X\r\nContent-Type: application/json\r\nContent-Length: " + body.Length +
                        "\r\nConnection: close\r\n\r\n");
                    await stream.WriteAsync(head, 0, head.Length);
                    await stream.WriteAsync(body, 0, body.Length);
                    return new Received { RequestLine = requestLine, Body = new string(buffer, 0, read) };
                }
            }

            public void Dispose()
            {
                _listener.Stop();
            }
        }
    }
}
