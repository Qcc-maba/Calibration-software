using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net.WebSockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Maba.VCT.ComLayer.Com_Layer;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Maba.VCT.Core.Tests
{
    /// <summary>
    /// MBA-1012 PR 1: the WebSocket transport the journal feed will run on. Three defects found
    /// while checking the design against the code:
    /// - sends overlapped (async void per line, HttpListener allows one SendAsync at a time);
    /// - a message split across 8 KB receive chunks was decoded chunk by chunk, so a Hebrew
    ///   character on the edge was corrupted;
    /// - an exception from the message handler ended the receive loop and closed the socket.
    /// </summary>
    [TestClass]
    public class WebSocketComTransportTests
    {
        /// <summary>
        /// A WebSocket that behaves like HttpListener's: a second SendAsync while one is in flight
        /// throws. Receives are scripted chunks.
        /// </summary>
        private sealed class FakeWebSocket : WebSocket
        {
            private int _sendsInFlight;
            private readonly Queue<Tuple<byte[], WebSocketMessageType, bool>> _toReceive = new Queue<Tuple<byte[], WebSocketMessageType, bool>>();
            private WebSocketState _state = WebSocketState.Open;

            public readonly ConcurrentQueue<string> Sent = new ConcurrentQueue<string>();
            public int OverlappingSends;
            public TimeSpan SendDelay = TimeSpan.FromMilliseconds(5);
            public Func<string, bool> FailSend = _ => false;

            public void EnqueueReceive(byte[] chunk, bool endOfMessage, WebSocketMessageType type = WebSocketMessageType.Text)
            {
                _toReceive.Enqueue(Tuple.Create(chunk, type, endOfMessage));
            }

            public override WebSocketCloseStatus? CloseStatus => null;
            public override string CloseStatusDescription => null;
            public override WebSocketState State => _state;
            public override string SubProtocol => null;

            public override void Abort() => _state = WebSocketState.Aborted;

            public override Task CloseAsync(WebSocketCloseStatus closeStatus, string statusDescription, CancellationToken cancellationToken)
            {
                _state = WebSocketState.Closed;
                return Task.CompletedTask;
            }

            public override Task CloseOutputAsync(WebSocketCloseStatus closeStatus, string statusDescription, CancellationToken cancellationToken)
            {
                _state = WebSocketState.CloseSent;
                return Task.CompletedTask;
            }

            public override void Dispose()
            {
            }

            public override Task<WebSocketReceiveResult> ReceiveAsync(ArraySegment<byte> buffer, CancellationToken cancellationToken)
            {
                if (_toReceive.Count == 0)
                {
                    _state = WebSocketState.CloseReceived;
                    return Task.FromResult(new WebSocketReceiveResult(0, WebSocketMessageType.Close, true));
                }
                var next = _toReceive.Dequeue();
                Array.Copy(next.Item1, 0, buffer.Array, buffer.Offset, next.Item1.Length);
                return Task.FromResult(new WebSocketReceiveResult(next.Item1.Length, next.Item2, next.Item3));
            }

            public override async Task SendAsync(ArraySegment<byte> buffer, WebSocketMessageType messageType, bool endOfMessage, CancellationToken cancellationToken)
            {
                if (Interlocked.Increment(ref _sendsInFlight) > 1)
                {
                    Interlocked.Increment(ref OverlappingSends);
                    Interlocked.Decrement(ref _sendsInFlight);
                    throw new InvalidOperationException("There is already one outstanding 'SendAsync' call for this WebSocket instance.");
                }
                try
                {
                    var text = Encoding.UTF8.GetString(buffer.Array, buffer.Offset, buffer.Count);
                    await Task.Delay(SendDelay, cancellationToken).ConfigureAwait(false);
                    if (FailSend(text))
                    {
                        throw new WebSocketException("simulated send failure");
                    }
                    Sent.Enqueue(text);
                }
                finally
                {
                    Interlocked.Decrement(ref _sendsInFlight);
                }
            }
        }

        private static async Task WaitIdle(WebSocketCom com)
        {
            // SendsIdle is the drain running when asked; a line queued after it started is picked
            // up by the same drain, so one wait after the last SendString is enough.
            var idle = com.SendsIdle;
            var finished = await Task.WhenAny(idle, Task.Delay(TimeSpan.FromSeconds(10))).ConfigureAwait(false);
            Assert.AreSame(idle, finished, "sends did not finish within 10 s");
        }

        [TestMethod]
        public async Task SendString_FromManyThreads_NeverOverlapsAndLosesNothing()
        {
            var socket = new FakeWebSocket { SendDelay = TimeSpan.FromMilliseconds(2) };
            var com = new WebSocketCom(socket);

            const int Threads = 8;
            const int PerThread = 25;
            var tasks = Enumerable.Range(0, Threads).Select(t => Task.Run(() =>
            {
                for (int i = 0; i < PerThread; i++)
                {
                    com.SendString("T" + t + "-" + i);
                }
            })).ToArray();
            await Task.WhenAll(tasks);
            await WaitIdle(com);

            Assert.AreEqual(0, socket.OverlappingSends, "two SendAsync calls were in flight at once");
            Assert.AreEqual(Threads * PerThread, socket.Sent.Count, "lines were lost");
        }

        [TestMethod]
        public async Task SendString_KeepsTheOrderOfOneSender()
        {
            var socket = new FakeWebSocket { SendDelay = TimeSpan.FromMilliseconds(1) };
            var com = new WebSocketCom(socket);

            for (int i = 0; i < 50; i++)
            {
                com.SendString("line " + i);
            }
            await WaitIdle(com);

            CollectionAssert.AreEqual(
                Enumerable.Range(0, 50).Select(i => "line " + i).ToList(),
                socket.Sent.ToList());
        }

        [TestMethod]
        public async Task SendString_OneFailedLineDoesNotStopTheNext()
        {
            var socket = new FakeWebSocket { FailSend = text => text == "bad" };
            var com = new WebSocketCom(socket);

            com.SendString("first");
            com.SendString("bad");
            com.SendString("after");
            await WaitIdle(com);

            CollectionAssert.AreEqual(new[] { "first", "after" }, socket.Sent.ToList());
        }

        [TestMethod]
        public async Task SendString_AfterTheSocketClosed_IsSkipped()
        {
            var socket = new FakeWebSocket();
            var com = new WebSocketCom(socket);
            await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "bye", CancellationToken.None);

            com.SendString("too late");
            await WaitIdle(com);

            Assert.AreEqual(0, socket.Sent.Count);
        }

        [TestMethod]
        public async Task SendString_SocketClosesWithLinesQueued_DropsTheRest()
        {
            var socket = new FakeWebSocket { SendDelay = TimeSpan.FromMilliseconds(20) };
            var com = new WebSocketCom(socket);
            socket.FailSend = text =>
            {
                if (text == "1")
                {
                    socket.Abort();
                    return true;
                }
                return false;
            };

            com.SendString("1");
            com.SendString("2");
            com.SendString("3");
            await WaitIdle(com);

            Assert.AreEqual(0, socket.Sent.Count, "nothing can be delivered after the socket aborted");
            com.SendString("4");
            await WaitIdle(com);
            Assert.AreEqual(0, socket.Sent.Count);
        }

        [TestMethod]
        public async Task Receive_HebrewSplitAcrossChunks_IsDecodedWhole()
        {
            const string Remark = "CMD:\"Event\", Remark:\"תנור נפתח\"";
            var bytes = Encoding.UTF8.GetBytes(Remark);
            // Cut inside the first Hebrew letter's two bytes.
            int hebrewStart = Encoding.UTF8.GetByteCount("CMD:\"Event\", Remark:\"");
            int cut = hebrewStart + 1;

            var socket = new FakeWebSocket();
            socket.EnqueueReceive(bytes.Take(cut).ToArray(), endOfMessage: false);
            socket.EnqueueReceive(bytes.Skip(cut).ToArray(), endOfMessage: true);
            var com = new WebSocketCom(socket);
            var received = new List<string>();
            com.DataReceived += (s, e) => received.Add(e.DataString);

            await com.RunReceiveLoopAsync();

            Assert.AreEqual(1, received.Count);
            Assert.AreEqual(Remark, received[0]);
        }

        [TestMethod]
        public async Task Receive_HandlerThrows_LoopKeepsReadingTheNextMessage()
        {
            var socket = new FakeWebSocket();
            socket.EnqueueReceive(Encoding.UTF8.GetBytes("garbage-without-colon"), endOfMessage: true);
            socket.EnqueueReceive(Encoding.UTF8.GetBytes("CMD:\"Status\", Value:\"Start\""), endOfMessage: true);
            var com = new WebSocketCom(socket);
            var handled = new List<string>();
            com.DataReceived += (s, e) =>
            {
                if (!e.DataString.Contains(":"))
                {
                    throw new IndexOutOfRangeException("parser");
                }
                handled.Add(e.DataString);
            };

            await com.RunReceiveLoopAsync();

            CollectionAssert.AreEqual(new[] { "CMD:\"Status\", Value:\"Start\"" }, handled);
        }
    }
}
