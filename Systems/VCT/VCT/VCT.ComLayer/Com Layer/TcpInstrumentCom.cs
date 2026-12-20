using Maba.VCT.Libs.Trace;
using System;
using System.Net.Sockets;
using System.Text;

namespace Maba.VCT.ComLayer
{
    /// <summary>
    /// MBA-1058: an instrument on the network, reached by connecting OUT to its raw SCPI socket. LAN instruments are
    /// servers, so the PC has to dial them; the other TCP transport (<see cref="SocketCom"/> behind the listening
    /// tunnel) only waits for a device to dial in. Verified live 2026-11-26 against a GW Instek DAQ-9600 at
    /// 10.3.3.43:3490 (its "TCP port number" setting; the manual's 5025 is not what the unit ships with).
    /// <para>
    /// A TCP stream has no message boundaries: one reply can arrive in two reads, or two replies in one. Replies are
    /// cut on '\n' by <see cref="ScpiLineFramer"/>, and each is handed on ending "\r\n" - the shared Hydra parser only
    /// cuts a packet on "=>" or "\r\n", and SCPI over a socket ends a reply with a bare '\n' (the same normalisation
    /// <see cref="VisaCom"/> and <see cref="GpibCom"/> do). Commands go out ending '\n'.
    /// </para>
    /// <para>
    /// A dead link is noticed in two ways: the instrument closing the connection (a zero-byte read), and TCP
    /// keep-alive for a cable pulled or an instrument switched off, which never says goodbye. Either closes the
    /// layer, <see cref="IsConnected"/> turns false, and ServerCore's dead-link release and reconnect take it from there.
    /// </para>
    /// </summary>
    public class TcpInstrumentCom : IComLayer
    {
        #region properties

        public string Title { get; set; }
        public Tunnel ParentTunnel { get; private set; }
        public DateTime CreationTime { get; set; }
        public DateTime? LastRX_Time { get; private set; }
        public DateTime? LastTX_Time { get; private set; }

        public string Host { get; private set; }
        public int Port { get; private set; }

        /// <summary>How long a connect may take. Bounded, because the reconnect runs on the rediscovery timer.</summary>
        public int ConnectTimeoutMs { get; set; } = DefaultConnectTimeoutMs;

        internal const int DefaultConnectTimeoutMs = 3000;

        /// <summary>
        /// How long one write may block. Socket.Send has no limit of its own, and an instrument that stops reading (a
        /// zero TCP window) would hold the device tick for good; keep-alive does not fire while data is unacknowledged.
        /// </summary>
        internal const int SendTimeoutMs = 5000;

        public bool IsConnected
        {
            get
            {
                var s = _socket;
                return s != null && s.Connected;
            }
        }

        #endregion

        #region members

        private Socket _socket;
        private readonly byte[] _rx = new byte[8192];
        private readonly ScpiLineFramer _framer = new ScpiLineFramer();
        private readonly object _sendLock = new object();
        private int _closed;

        /// <summary>Keep-alive: first probe after 10 s of silence, then every 2 s. Windows gives up after 10 failed probes (~30 s in all).</summary>
        private const uint KeepAliveIdleMs = 10000;
        private const uint KeepAliveIntervalMs = 2000;

        #endregion

        #region events

        public event DataReceivedDelegate DataReceived;
        public event LayerDestroyedDelegate LayerClosed;

        #endregion

        #region ctor

        public TcpInstrumentCom(string host, int port, Tunnel parentTunnel = null)
        {
            Host = (host ?? "").Trim();
            Port = port;
            ParentTunnel = parentTunnel;
            CreationTime = DateTime.UtcNow;
            Title = Endpoint(Host, Port);
        }

        #endregion

        #region IComLayer

        /// <summary>Connects within <see cref="ConnectTimeoutMs"/> and starts reading. Throws when the instrument does not answer.</summary>
        public void Open()
        {
            if (_socket != null) throw new InvalidOperationException("Already Open");
            if (string.IsNullOrWhiteSpace(Host)) throw new InvalidOperationException("No address configured for the TCP instrument tunnel");
            if (Port <= 0 || Port > 65535) throw new InvalidOperationException("Invalid TCP port " + Port + " for " + Host);

            var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true, SendTimeout = SendTimeoutMs };
            var timeout = EffectiveConnectTimeout(ConnectTimeoutMs);
            try
            {
                var connect = socket.BeginConnect(Host, Port, null, null);
                if (!connect.AsyncWaitHandle.WaitOne(timeout))
                    throw new TimeoutException(string.Format("no answer from {0} within {1} ms", Title, timeout));
                socket.EndConnect(connect);
                EnableKeepAlive(socket);
            }
            catch
            {
                try { socket.Close(); } catch { }
                throw;
            }

            _socket = socket;
            _closed = 0;
            Title = Endpoint(Host, Port);
            BeginReceive(socket);
        }

        /// <summary>
        /// MBA-1096: why the link closed - the first reason given to <see cref="Close(string)"/> (the instrument closed
        /// it, a read or a send failed, or a caller's own), or null when it was closed with <see cref="Close()"/>.
        /// Set before LayerClosed is raised.
        /// </summary>
        public string CloseReason { get { return _closeReason; } }
        private string _closeReason;

        /// <summary>MBA-1096: <see cref="Close()"/>, keeping <paramref name="reason"/> as <see cref="CloseReason"/> unless one was given first.</summary>
        public void Close(string reason)
        {
            if (_closed == 0) System.Threading.Interlocked.CompareExchange(ref _closeReason, reason, null);
            Close();
        }

        public void Close()
        {
            if (System.Threading.Interlocked.Exchange(ref _closed, 1) != 0) return;

            var s = _socket;
            _socket = null;
            if (s != null)
            {
                try { s.Shutdown(SocketShutdown.Both); } catch { }
                try { s.Close(); } catch (Exception ex) { Tracer.Info("[TCP] Close {0}: {1}", Title, ex.Message); }
            }

            try { LayerClosed?.Invoke(this, new DestroyedEventArgs()); }
            catch (Exception ex) { Tracer.Info("[TCP] LayerClosed {0}: {1}", Title, ex.Message); }
        }

        /// <summary>A SCPI command, terminated with '\n' when the caller did not terminate it.</summary>
        public void SendString(string s)
        {
            if (s == null) return;
            SendBytes(Encoding.ASCII.GetBytes(s.EndsWith("\n") ? s : s + "\n"));
        }

        public void SendBytes(byte[] b)
        {
            if (b == null) return;
            SendBytes(b, 0, b.Length);
        }

        public void SendBytes(byte[] b, int offset, int count)
        {
            var s = _socket;
            if (b == null || s == null) return;
            try
            {
                lock (_sendLock)
                {
                    s.Send(b, offset, count, SocketFlags.None);
                    LastTX_Time = DateTime.UtcNow;
                }
            }
            catch (Exception ex)
            {
                Tracer.Info("[TCP] write to {0} failed - closing the link: {1}", Title, ex.Message);
                Close("send failed: " + ex.Message);
            }
        }

        public void Dispose()
        {
            Close();
            LayerClosed = null;
            DataReceived = null;
        }

        #endregion

        #region receive

        private void BeginReceive(Socket s)
        {
            try
            {
                s.BeginReceive(_rx, 0, _rx.Length, SocketFlags.None, OnReceived, s);
            }
            catch (Exception ex)
            {
                if (_closed == 0) Tracer.Info("[TCP] {0}: read failed - closing the link: {1}", Title, ex.Message);
                Close("read failed: " + ex.Message);
            }
        }

        private void OnReceived(IAsyncResult ar)
        {
            var s = (Socket)ar.AsyncState;
            int read;
            try
            {
                read = s.EndReceive(ar);
            }
            catch (Exception ex)
            {
                if (_closed == 0) Tracer.Info("[TCP] {0}: link lost - {1}", Title, ex.Message);
                Close("link lost: " + ex.Message);
                return;
            }

            if (read <= 0)
            {
                if (_closed == 0) Tracer.Info("[TCP] {0} closed the connection", Title);
                Close("closed by the instrument");
                return;
            }

            LastRX_Time = DateTime.UtcNow;
            var dropped = _framer.DroppedLines;
            var lines = _framer.Push(_rx, 0, read);
            if (_framer.DroppedLines != dropped)
                Tracer.Info("[TCP] {0}: a reply longer than {1} bytes was dropped (never handed on cut short)", Title, ScpiLineFramer.MaxLine);
            foreach (var line in lines)
            {
                try { DataReceived?.Invoke(this, new DataReceivedEventArgs(line, 0, line.Length)); }
                catch (Exception ex) { Tracer.Info("[TCP] {0}: reply handler threw: {1}", Title, ex.Message); }
            }

            if (_closed == 0) BeginReceive(s);
        }

        #endregion

        #region helpers

        /// <summary>
        /// The connect timeout actually used: a value from VCT.json of 0 or less would fail every connect (0) or wait
        /// forever (-1) and stop the rediscovery timer with it (PR #87 review), so it falls back to the default.
        /// </summary>
        internal static int EffectiveConnectTimeout(int configuredMs)
        {
            return configuredMs > 0 ? configuredMs : DefaultConnectTimeoutMs;
        }

        internal static string Endpoint(string host, int port)
        {
            return "TCP " + host + ":" + port.ToString(System.Globalization.CultureInfo.InvariantCulture);
        }

        private static void EnableKeepAlive(Socket socket)
        {
            socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
            // SIO_KEEPALIVE_VALS: on/off, idle time, interval - the .NET Framework has no option for the timings
            var values = new byte[12];
            BitConverter.GetBytes(1u).CopyTo(values, 0);
            BitConverter.GetBytes(KeepAliveIdleMs).CopyTo(values, 4);
            BitConverter.GetBytes(KeepAliveIntervalMs).CopyTo(values, 8);
            try { socket.IOControl(IOControlCode.KeepAliveValues, values, null); }
            catch (Exception ex) { Tracer.Info("[TCP] keep-alive timings not set ({0}); the system default applies", ex.Message); }
        }

        #endregion
    }

    /// <summary>
    /// Cuts a SCPI byte stream into replies on '\n' and hands each one on ending "\r\n" (a "\r\n" already there is
    /// kept, not doubled). A partial reply waits for the rest. A reply longer than <see cref="MaxLine"/> is dropped
    /// whole when its '\n' arrives and counted in <see cref="DroppedLines"/>: handing it on cut short would let the
    /// parser read a value short with nothing to say so (PR #87 review).
    /// </summary>
    internal sealed class ScpiLineFramer
    {
        internal const int MaxLine = 64 * 1024;

        private readonly System.IO.MemoryStream _pending = new System.IO.MemoryStream();
        private bool _overflow;

        /// <summary>Replies dropped for being longer than <see cref="MaxLine"/>.</summary>
        public int DroppedLines { get; private set; }

        public System.Collections.Generic.List<byte[]> Push(byte[] buffer, int offset, int count)
        {
            var lines = new System.Collections.Generic.List<byte[]>();
            for (int i = offset; i < offset + count; i++)
            {
                var b = buffer[i];
                if (b != 0x0A)
                {
                    if (_pending.Length < MaxLine) _pending.WriteByte(b);
                    else _overflow = true;
                    continue;
                }

                var body = _pending.ToArray();
                _pending.SetLength(0);
                if (_overflow)
                {
                    _overflow = false;
                    DroppedLines++;
                    continue;
                }
                int length = body.Length;
                if (length > 0 && body[length - 1] == 0x0D) length--;
                var line = new byte[length + 2];
                Buffer.BlockCopy(body, 0, line, 0, length);
                line[length] = 0x0D;
                line[length + 1] = 0x0A;
                lines.Add(line);
            }
            return lines;
        }
    }
}
