using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Maba.VCT.ComLayer;
using Maba.VCT.Core.Settings;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Journal
{
    /// <summary>
    /// MBA-1096: one network link the station dials - a database logger ("DB &lt;MABA no.&gt;" tunnel, MBA-1071) or a
    /// hand-written network tunnel from VCT.json.
    /// </summary>
    public sealed class NetworkLink
    {
        public const string SourceDatabase = "db";
        public const string SourceConfig = "config";

        public NetworkLink(string source, string mabaId, string name, string host, int port)
        {
            Source = source;
            MabaId = mabaId;
            Name = name;
            Host = (host ?? "").Trim();
            Port = port;
        }

        /// <summary><see cref="SourceDatabase"/> or <see cref="SourceConfig"/>.</summary>
        public string Source { get; }

        /// <summary>The logger's MABA number (database loggers only), else null.</summary>
        public string MabaId { get; }

        /// <summary>The tunnel's name (VCT.json tunnels only), else null.</summary>
        public string Name { get; }

        public string Host { get; }
        public int Port { get; }

        /// <summary>"host:port", the key a link is known by (as <see cref="ServerCore.TcpEndpointKey"/>).</summary>
        public string Endpoint
        {
            get { return Host + ":" + Port.ToString(CultureInfo.InvariantCulture); }
        }

        /// <summary>The link a tunnel dials, or null when it is not a network tunnel.</summary>
        public static NetworkLink Of(Tunnel tunnel)
        {
            if (tunnel == null || !tunnel.IsTcpClient()) return null;
            if (DatabaseTunnels.IsFromDatabase(tunnel))
            {
                return new NetworkLink(SourceDatabase, DatabaseTunnels.MabaIdOf(tunnel), null, tunnel.TcpClientAddress, tunnel.TcpClientPort);
            }
            return new NetworkLink(SourceConfig, null, tunnel.Name, tunnel.TcpClientAddress, tunnel.TcpClientPort);
        }

        /// <summary>The event data that names this link: source, MABA no. or tunnel name, host, port.</summary>
        internal JObject ToJson()
        {
            var o = new JObject { ["source"] = Source };
            if (MabaId != null) o["mabaId"] = MabaId;
            if (Name != null) o["name"] = Name;
            o["host"] = Host;
            o["port"] = Port;
            return o;
        }
    }

    /// <summary>
    /// MBA-1096: what this run knows about its network loggers - the last list loaded from the database and which links
    /// are open now - so a session that opens later (a session opens with the first logger, after the list was loaded
    /// and the first links connected) starts with it. Per run: not recovered from a session's files and not carried.
    /// Not thread-safe; <see cref="SessionJournal"/> uses it under its lock.
    /// </summary>
    internal sealed class NetworkLoggerRecord
    {
        private NetworkLoggerList _list;
        private readonly Dictionary<string, KeyValuePair<NetworkLink, DateTimeOffset>> _open =
            new Dictionary<string, KeyValuePair<NetworkLink, DateTimeOffset>>(StringComparer.OrdinalIgnoreCase);

        /// <summary>Nothing loaded and no link open: there is nothing to write at a session start.</summary>
        public bool IsEmpty
        {
            get { return _list == null && _open.Count == 0 && _unreachable.Count == 0; }
        }

        /// <summary>Keeps <paramref name="list"/>. False when it is not newer than the one kept (a late hand-over).</summary>
        public bool SetList(NetworkLoggerList list)
        {
            if (list == null || (_list != null && list.Version <= _list.Version)) return false;
            _list = list;

            // review of #147 (round 2): a database logger that left the list is no longer dialled, so it never opens to
            // clear its failure - it is dropped here, or every later session would show it as unreachable
            var listed = new HashSet<string>(list.Loggers.Select(l => l.Endpoint), StringComparer.OrdinalIgnoreCase);
            foreach (var endpoint in _unreachable.Where(u => u.Value.Key.Source == NetworkLink.SourceDatabase && !listed.Contains(u.Key))
                         .Select(u => u.Key).ToList())
            {
                _unreachable.Remove(endpoint);
            }
            return true;
        }

        public void Opened(NetworkLink link, DateTimeOffset at)
        {
            _open[link.Endpoint] = new KeyValuePair<NetworkLink, DateTimeOffset>(link, at);
            _unreachable.Remove(link.Endpoint);
        }

        /// <summary>
        /// Review of #147: the first failure of a run of failed connects, kept until the link opens - a logger off since
        /// start-up fails before any session is open, and later failures are not journaled.
        /// </summary>
        /// <returns>
        /// False when a database link is not in the list kept (review of #147, round 3: a dial that failed after its logger
        /// left the list) - then it is not kept, and not journaled.
        /// </returns>
        public bool Unreachable(NetworkLink link, string error)
        {
            if (link.Source == NetworkLink.SourceDatabase && _list != null
                && !_list.Loggers.Any(l => string.Equals(l.Endpoint, link.Endpoint, StringComparison.OrdinalIgnoreCase)))
            {
                return false;
            }
            _unreachable[link.Endpoint] = new KeyValuePair<NetworkLink, string>(link, error);
            return true;
        }

        private readonly Dictionary<string, KeyValuePair<NetworkLink, string>> _unreachable =
            new Dictionary<string, KeyValuePair<NetworkLink, string>>(StringComparer.OrdinalIgnoreCase);

        /// <summary>Forgets an open link. Returns when it opened, or null when it was not known as open.</summary>
        public DateTimeOffset? Closed(NetworkLink link)
        {
            if (!_open.TryGetValue(link.Endpoint, out var kept)) return null;
            _open.Remove(link.Endpoint);
            return kept.Value;
        }

        /// <summary>
        /// The <c>NetworkLoggers</c> event data. <paramref name="why"/>: the list's own reason when it changed, or
        /// "sessionStart" / "resumed" when it is written at the start of a session.
        /// </summary>
        public JObject ToJson(string why, bool includeChange)
        {
            var listed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var loggers = new JArray();
            foreach (var entry in _list?.Loggers ?? Enumerable.Empty<NetworkLoggerEntry>())
            {
                listed.Add(entry.Endpoint);
                var logger = new JObject
                {
                    ["mabaId"] = entry.MabaId,
                    ["host"] = entry.Host,
                    ["port"] = entry.Port,
                    ["connected"] = _open.ContainsKey(entry.Endpoint),
                };
                if (_unreachable.TryGetValue(entry.Endpoint, out var failed)) logger["unreachable"] = failed.Value;
                loggers.Add(logger);
            }

            var data = new JObject
            {
                ["why"] = why,
                ["station"] = _list?.Station,
                ["loggers"] = loggers,
            };

            if (includeChange && _list != null)
            {
                if (_list.Skipped.Count > 0) data["skipped"] = new JArray(_list.Skipped);
                if (_list.LeftList.Count > 0)
                {
                    // an open link to a logger that left the list stays until the next rediscovery pass closes it (MBA-1071)
                    var stillOpen = new HashSet<string>(_open.Values.Where(v => v.Key.MabaId != null).Select(v => v.Key.MabaId),
                        StringComparer.OrdinalIgnoreCase);
                    data["leftList"] = new JArray(_list.LeftList.Select(id => new JObject
                    {
                        ["mabaId"] = id,
                        ["connected"] = stillOpen.Contains(id),
                    }));
                }
                if (_list.Error != null) data["error"] = _list.Error;
            }

            var others = _open.Values.Where(v => !listed.Contains(v.Key.Endpoint)).OrderBy(v => v.Key.Endpoint, StringComparer.OrdinalIgnoreCase)
                .Select(v => (JToken)v.Key.ToJson()).ToList();
            if (others.Count > 0) data["otherLinks"] = new JArray(others);

            // review of #147: links not in the list (a VCT.json tunnel) that could not be reached
            var unreachable = _unreachable.Values.Where(v => !listed.Contains(v.Key.Endpoint)).OrderBy(v => v.Key.Endpoint, StringComparer.OrdinalIgnoreCase)
                .Select(v =>
                {
                    var o = v.Key.ToJson();
                    o["error"] = v.Value;
                    return (JToken)o;
                }).ToList();
            if (unreachable.Count > 0) data["unreachableLinks"] = new JArray(unreachable);
            return data;
        }
    }
}
