using System;
using System.Linq;
using Maba.VCT.Core.Journal;
using Maba.VCT.Core.Settings;

namespace Maba.VCT.Core
{
    /// <summary>
    /// MBA-1096: the station journal records which network loggers this station dials and when their links open and
    /// drop. The list comes from the ComServer (<see cref="NetworkLoggerLoads.Changed"/>, MBA-1071); the links from
    /// the network instrument connects (<see cref="OpenTcpInstrument"/>). Both are handed to the open journal, which
    /// keeps them for the sessions that open later.
    /// </summary>
    public partial class ServerCore
    {
        private readonly object _networkLoggersGate = new object();
        private NetworkLoggerList _networkLoggers;
        private volatile bool _stopping;

        /// <summary>
        /// MBA-1096: the network-logger list changed (or, at wiring, the list as it stands). Kept for a journal started
        /// later, and handed to the journal now. An older list than the one kept is ignored, so a hand-over that races a
        /// change cannot put an old list back.
        /// </summary>
        public void NetworkLoggersChanged(NetworkLoggerList list)
        {
            if (list == null) return;
            NetworkLoggerList previous;
            lock (_networkLoggersGate)
            {
                if (_networkLoggers != null && list.Version <= _networkLoggers.Version) return;
                previous = _networkLoggers;
                _networkLoggers = list;
            }

            // review of #147 (round 2): a logger that left the list is no longer dialled. Its run of failed connects is
            // over: if it comes back still off, its first failure is journaled again (failures start from 1).
            if (previous != null)
            {
                var listed = new System.Collections.Generic.HashSet<string>(list.Loggers.Select(l => l.Endpoint), StringComparer.OrdinalIgnoreCase);
                foreach (var left in previous.Loggers.Where(l => !listed.Contains(l.Endpoint)))
                {
                    int count;
                    _tcpConnectFailures.TryRemove(left.Endpoint, out count);
                }
            }

            JournalNetwork(j => j.RecordNetworkLoggers(list));
        }

        /// <summary>MBA-1096: the list as last handed over, or null.</summary>
        internal NetworkLoggerList NetworkLoggers
        {
            get { lock (_networkLoggersGate) return _networkLoggers; }
        }

        /// <summary>
        /// MBA-1096: a network instrument link opened on <paramref name="tunnel"/>. Journals it, and its close when
        /// <paramref name="link"/> raises LayerClosed, with the reason: <c>server stopping</c>, the link's
        /// <see cref="ComLayer.TcpInstrumentCom.CloseReason"/>, or <c>closed by VCT</c> when it has none.
        /// </summary>
        internal void NetworkLinkOpened(ComLayer.Tunnel tunnel, ComLayer.IComLayer link, int afterFailures)
        {
            var network = NetworkLink.Of(tunnel);
            if (network == null) return;
            JournalNetwork(j => j.RecordNetworkLinkOpened(network, afterFailures));
            if (link == null) return;

            ComLayer.LayerDestroyedDelegate closed = null;
            closed = (sender, e) =>
            {
                link.LayerClosed -= closed;
                // review of #147: the link's own reason (the instrument closed it, a read or send failed, or VCT's) -
                // a stop wins, since everything closes then
                var reason = _stopping ? "server stopping" : ((link as ComLayer.TcpInstrumentCom)?.CloseReason ?? "closed by VCT");
                JournalNetwork(j => j.RecordNetworkLinkClosed(network, reason));
            };
            link.LayerClosed += closed;
        }

        /// <summary>
        /// MBA-1096: a network instrument on <paramref name="tunnel"/> did not answer. Journaled for the first failure of a
        /// run only (<paramref name="failuresInARow"/> 1): a unit left off is retried every pass.
        /// </summary>
        internal void NetworkLinkFailed(ComLayer.Tunnel tunnel, int failuresInARow, string error)
        {
            if (!NetworkTunnelStillListed(tunnel))
            {
                // review of #147 (round 3): a dial started before its logger left the list and failed after - the run of
                // failures ended when it left, so it is neither counted nor journaled (it would show as unreachable
                // in every later session, and a return still off would not be journaled)
                int counted;
                _tcpConnectFailures.TryRemove(TcpEndpointKey(tunnel), out counted);
                return;
            }
            if (failuresInARow != 1) return;
            var network = NetworkLink.Of(tunnel);
            if (network == null) return;
            JournalNetwork(j => j.RecordNetworkLinkUnreachable(network, error));
        }

        /// <summary>
        /// MBA-1096 (review of #147, round 3): false for a database tunnel whose logger is no longer in the list handed over
        /// (a dial taken from the tunnels before the list changed). A VCT.json tunnel, or no list handed over yet, is listed.
        /// </summary>
        internal bool NetworkTunnelStillListed(ComLayer.Tunnel tunnel)
        {
            if (tunnel == null || !DatabaseTunnels.IsFromDatabase(tunnel)) return true;
            var list = NetworkLoggers;
            if (list == null) return true;
            var endpoint = TcpEndpointKey(tunnel);
            return list.Loggers.Any(l => string.Equals(l.Endpoint, endpoint, StringComparison.OrdinalIgnoreCase));
        }

        /// <summary>Runs <paramref name="write"/> on the journal, if there is one. A journal failure never reaches the link.</summary>
        private void JournalNetwork(Action<SessionJournal> write)
        {
            var journal = MainEventsBus?.Journal;
            if (journal == null) return;
            try
            {
                write(journal);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] network loggers: {0}", ex.Message);
            }
        }
    }
}
