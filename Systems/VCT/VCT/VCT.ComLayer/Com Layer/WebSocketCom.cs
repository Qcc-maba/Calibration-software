using Maba.VCT.Libs.Trace;
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Maba.VCT.ComLayer.Com_Layer
{
    public class WebSocketCom : IComLayer
    {
        #region properties
        public string Title { get; set; }
        public DateTime CreationTime { get; set; }
        #endregion

        #region WebSocket members

        public WebSocket WebSocket { get; private set; }
        private readonly CancellationTokenSource cancellationSource;
        private byte[] _Buffer = new byte[8192];

        /// <summary>Cancels <see cref="RunReceiveLoopAsync"/> when <see cref="Close"/> is called.</summary>
        public CancellationToken ReadLoopCancellation => cancellationSource.Token;

        #endregion

        #region Events

        public event DataReceivedDelegate DataReceived;
        public event LayerDestroyedDelegate LayerClosed;

        #endregion

        #region ctor
        //Server
        public WebSocketCom(WebSocket websocketClient)
        {
            this.WebSocket = websocketClient;
            this.CreationTime = DateTime.UtcNow;
            this.cancellationSource = new CancellationTokenSource();
            Console.WriteLine($"[WS] WebSocketCom created at {CreationTime:yyyy-MM-dd HH:mm:ss}");
        }

        #endregion

        #region IComLayer members

        public DateTime? LastRX_Time { get; private set; }

        public DateTime? LastTX_Time { get; private set; }

        public bool IsConnected
        {
            get { return (WebSocket != null && WebSocket.State == WebSocketState.Open); }
        }

        public Tunnel ParentTunnel { get; private set; }

        public void SendBytes(byte[] b)
        {
            SendBytes(b, 0, b.Length);
        }
        /*  MBA-1012: every send goes through one queue per socket, drained by one task at a time.
            The WebSocket from HttpListener allows ONE outstanding SendAsync; this used to be an
            async void that started a new SendAsync per call, so a second LoggerData line for the
            same scan (one per sensor), or an alert arriving with a reading, threw
            InvalidOperationException. The exception went only to the console and the line was lost.
            The queue also keeps lines in the order they were sent, which the journal feed relies on. */
        private readonly Queue<byte[]> _sendQueue = new Queue<byte[]>();
        private readonly object _sendQueueLock = new object();
        private Task _sendDrain = Task.CompletedTask;
        private bool _sendDraining;
        private int _layerClosedRaised;

        /// <summary>
        /// How long one SendAsync may take. Expiry is a DISCONNECT, not a skipped line: cancelling a
        /// pending SendAsync aborts the HttpListener socket, so the client is closed and
        /// <see cref="LayerClosed"/> raised. A browser that reads nothing for this long is gone or
        /// hung; it reconnects and the journal feed resumes from its last seq.
        /// </summary>
        internal TimeSpan SendTimeout { get; set; } = TimeSpan.FromSeconds(30);

        /// <summary>
        /// Lines waiting for one client. Above this the client is not keeping up (each send finishes,
        /// but slower than lines arrive) and is disconnected instead of growing memory and falling
        /// further behind live.
        /// </summary>
        internal int MaxQueuedSends { get; set; } = 5000;

        /// <summary>Largest incoming message accepted; a longer one closes the socket with MessageTooBig.</summary>
        internal int MaxMessageBytes { get; set; } = 1024 * 1024;

        /// <summary>MBA-1012: lines waiting to be sent. The journal feed's catch-up waits while this is high.</summary>
        public int PendingSends
        {
            get { lock (_sendQueueLock) { return _sendQueue.Count; } }
        }

        /// <summary>Completes when every send queued so far has been attempted. For tests and shutdown.</summary>
        internal Task SendsIdle
        {
            get { lock (_sendQueueLock) { return _sendDrain; } }
        }

        public void SendBytes(byte[] b, int offset, int count)
        {
            if (WebSocket == null || WebSocket.State != WebSocketState.Open)
            {
                LogLine("[WS Send] SKIP - socket not open (state=" + WebSocket?.State + ")");
                return;
            }

            // Copied: the send now happens later, and a caller may reuse its buffer once this returns.
            var copy = new byte[count];
            Buffer.BlockCopy(b, offset, copy, 0, count);

            bool overflow = false;
            lock (_sendQueueLock)
            {
                if (_sendQueue.Count >= MaxQueuedSends)
                {
                    overflow = true;
                }
                else
                {
                    _sendQueue.Enqueue(copy);
                    if (!_sendDraining)
                    {
                        _sendDraining = true;
                        _sendDrain = Task.Run(DrainSendQueueAsync);
                    }
                }
            }

            if (overflow)
            {
                Disconnect("client is not keeping up (" + MaxQueuedSends + " lines queued)");
            }
        }

        private async Task DrainSendQueueAsync()
        {
            while (true)
            {
                byte[] next;
                lock (_sendQueueLock)
                {
                    if (_sendQueue.Count == 0)
                    {
                        _sendDraining = false;
                        return;
                    }
                    next = _sendQueue.Dequeue();
                }

                if (WebSocket == null || WebSocket.State != WebSocketState.Open)
                {
                    DropQueuedSends(1, "socket not open (state=" + WebSocket?.State + ")");
                    continue;
                }

                /*  Every frame the server sends is printed, the mirror of the [WS RX] line in
                    RunReceiveLoopAsync. Without this only one direction was visible, so a
                    silent graph could not be told apart from a graph that was never sent
                    anything - the first question asked whenever readings do not appear.
                    Logged here, by the one drain, so the log order is the wire order. */
                LogFrame("TX", Encoding.UTF8.GetString(next));

                try
                {
                    using (var timeout = new CancellationTokenSource(SendTimeout))
                    {
                        await WebSocket.SendAsync(new ArraySegment<byte>(next), WebSocketMessageType.Text, true, timeout.Token)
                            .ConfigureAwait(false);
                    }
                    LastTX_Time = DateTime.Now;
                }
                catch (Exception ex)
                {
                    LogLine("[WS Send] ERROR: " + ex.GetType().Name + ": " + ex.Message);
                    if (WebSocket == null || WebSocket.State != WebSocketState.Open)
                    {
                        // A cancelled (timed-out) send aborts the socket; tell the host now.
                        Disconnect("send failed and the socket is " + WebSocket?.State);
                    }
                }
            }
        }

        /// <summary>Aborts the socket, drops what is queued and raises <see cref="LayerClosed"/> once.</summary>
        private void Disconnect(string reason)
        {
            LogLine("[WS] Disconnecting client - " + reason);
            try
            {
                WebSocket?.Abort();
            }
            catch (Exception ex)
            {
                Tracer.Info("[WS] Abort: {0}", ex.Message);
            }
            DropQueuedSends(0, reason);
            Close();
        }

        /// <summary>Empties the queue once the socket is gone; nothing queued can be delivered any more.</summary>
        private void DropQueuedSends(int alreadyTaken, string reason)
        {
            int dropped;
            lock (_sendQueueLock)
            {
                dropped = _sendQueue.Count + alreadyTaken;
                _sendQueue.Clear();
            }
            LogLine("[WS Send] DROP " + dropped + " queued line(s) - " + reason);
        }

        private static void LogLine(string line)
        {
            Console.WriteLine(line);
            try
            {
                Tracer.Info("{0}", line);
            }
            catch
            {
                // never let logging break the socket
            }
        }
        /// <summary>
        /// Prints one WebSocket frame to the console AND to server.log, so the two directions can
        /// be read together after the fact. Long frames are truncated in the log line only - what
        /// is sent or received is untouched.
        /// </summary>
        private static void LogFrame(string direction, string message)
        {
            if (string.IsNullOrEmpty(message))
            {
                return;
            }

            var flat = message.Replace("\r", " ").Replace("\n", " ").Trim();
            var shown = flat.Length > 400
                ? flat.Substring(0, 400) + " ...(" + flat.Length + " chars)"
                : flat;

            Console.WriteLine("[WS " + direction + "] " + shown);
            try
            {
                Tracer.Info("[WS {0}] {1}", direction, shown);
            }
            catch
            {
                // never let logging break the socket
            }
        }

        public void SendString(string s)
        {
            if (!string.IsNullOrEmpty(s))
            {
                byte[] b = Encoding.UTF8.GetBytes(s);
                SendBytes(b, 0, b.Length);
            }
        }


        public void Open()
        {

        }


        /// <summary>Reads WebSocket text frames until close/cancel and raises <see cref="DataReceived"/> for each message.</summary>
        public async Task RunReceiveLoopAsync(CancellationToken cancellationToken = default)
        {
            try
            {
                while (WebSocket != null && WebSocket.State == WebSocketState.Open)
                {
                    WebSocketReceiveResult result;
                    try
                    {
                        result = await WebSocket
                            .ReceiveAsync(new ArraySegment<byte>(_Buffer), cancellationToken)
                            .ConfigureAwait(false);
                    }
                    catch (ObjectDisposedException)
                    {
                        break;
                    }
                    catch (OperationCanceledException)
                    {
                        break;
                    }
                    catch (WebSocketException wsex)
                    {
                        Console.WriteLine($"[WS RX] WebSocketException: {wsex.Message}");
                        break;
                    }

                    LastRX_Time = DateTime.Now;

                    if (result.MessageType == WebSocketMessageType.Close)
                    {
                        Console.WriteLine("[WS RX] Client requested close");
                        try
                        {
                            if (WebSocket.State == WebSocketState.Open || WebSocket.State == WebSocketState.CloseReceived)
                            {
                                await WebSocket.CloseAsync(
                                    WebSocketCloseStatus.NormalClosure,
                                    "Closing",
                                    CancellationToken.None).ConfigureAwait(false);
                            }
                        }
                        catch (Exception ex)
                        {
                            Tracer.Info("[WS] CloseAsync after client close: {0}", ex.Message);
                        }

                        Close();
                        break;
                    }

                    if (result.MessageType == WebSocketMessageType.Text)
                    {
                        /*  One logical message may span multiple frames until EndOfMessage. The BYTES
                            are collected and decoded once (MBA-1012): decoding each 8 KB chunk on its
                            own split a multi-byte UTF-8 character (any Hebrew remark) at the chunk
                            edge into two replacement characters. */
                        var bytes = new MemoryStream();
                        WebSocketReceiveResult r = result;
                        bool incomplete = false;
                        while (true)
                        {
                            if (r.Count > 0)
                            {
                                if (bytes.Length + r.Count > MaxMessageBytes)
                                {
                                    LogLine("[WS RX] Message over " + MaxMessageBytes + " bytes - closing the socket (MessageTooBig).");
                                    try
                                    {
                                        await WebSocket.CloseAsync(
                                            WebSocketCloseStatus.MessageTooBig,
                                            "Message too big",
                                            CancellationToken.None).ConfigureAwait(false);
                                    }
                                    catch (Exception ex)
                                    {
                                        Tracer.Info("[WS] CloseAsync (too big): {0}", ex.Message);
                                    }
                                    Close();
                                    return;
                                }
                                bytes.Write(_Buffer, 0, r.Count);
                            }

                            if (r.EndOfMessage)
                            {
                                break;
                            }

                            r = await WebSocket
                                .ReceiveAsync(new ArraySegment<byte>(_Buffer), cancellationToken)
                                .ConfigureAwait(false);

                            if (r.MessageType == WebSocketMessageType.Close)
                            {
                                Console.WriteLine("[WS RX] Client requested close (mid-text)");
                                try
                                {
                                    if (WebSocket.State == WebSocketState.Open || WebSocket.State == WebSocketState.CloseReceived)
                                    {
                                        await WebSocket.CloseAsync(
                                            WebSocketCloseStatus.NormalClosure,
                                            "Closing",
                                            CancellationToken.None).ConfigureAwait(false);
                                    }
                                }
                                catch (Exception ex)
                                {
                                    Tracer.Info("[WS] CloseAsync (mid-text): {0}", ex.Message);
                                }

                                Close();
                                return;
                            }

                            if (r.MessageType != WebSocketMessageType.Text)
                            {
                                LogLine("[WS RX] Non-text continuation (type=" + r.MessageType + ") - dropping partial message.");
                                incomplete = true;
                                break;
                            }
                        }

                        if (incomplete)
                        {
                            continue;
                        }

                        var message = Encoding.UTF8.GetString(bytes.GetBuffer(), 0, (int)bytes.Length);
                        if (message.Length > 0)
                        {
                            LogFrame("RX", message);
                            RaiseDataReceived(message);
                        }
                    }
                }
            }
            catch (Exception e)
            {
                Console.WriteLine($"[WS RX] RunReceiveLoopAsync: {e.Message}");
            }
            finally
            {
                /*  Always: an Aborted socket (a timed-out send, a network drop) used to skip this,
                    so LayerClosed never fired and the host never ran OnDisconnection.
                    Close() raises LayerClosed only once. */
                try
                {
                    Close();
                }
                catch (Exception ex)
                {
                    Tracer.Info("[WS] Close in RunReceiveLoopAsync finally: {0}", ex.Message);
                }
            }
        }

        /// <summary>
        /// Hands one message to the parser. A message the server cannot handle is logged and
        /// dropped (MBA-1012): before, the exception escaped into the receive loop, which ended
        /// and closed the socket - one malformed line cut that browser off.
        /// </summary>
        internal void RaiseDataReceived(string message)
        {
            try
            {
                DataReceived?.Invoke(this, new DataReceivedEventArgs(message));
            }
            catch (Exception ex)
            {
                var shown = message.Length > 200 ? message.Substring(0, 200) + "..." : message;
                LogLine("[WS RX] DROPPED a message the server could not handle (" + ex.GetType().Name + ": " + ex.Message + "): " + shown);
            }
        }

        public void Close()
        {
            Console.WriteLine($"[WS Close] Closing WebSocket (state={WebSocket?.State})");
            try
            {
                cancellationSource.Cancel();
                if (WebSocket?.State == WebSocketState.Open)
                {
                    WebSocket.CloseAsync(
                        WebSocketCloseStatus.NormalClosure,
                        "Server shutting down",
                        CancellationToken.None).Wait();
                }
                Console.WriteLine("[WS Close] WebSocket closed OK");
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[WS Close] ERROR: {ex.Message}");
            }
            if (Interlocked.Exchange(ref _layerClosedRaised, 1) != 0)
            {
                return;
            }
            try
            {
                if (LayerClosed != null)
                {
                    LayerClosed(this, new DestroyedEventArgs());
                }
            }
            catch (Exception ex)
            {
                Tracer.Info("[WS] LayerClosed handler: {0}", ex.Message);
            }
        }

        public void Dispose()
        {
            Close();
        }
        #endregion

    }
}
