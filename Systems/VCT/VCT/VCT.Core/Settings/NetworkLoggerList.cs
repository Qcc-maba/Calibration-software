using System;
using System.Collections.Generic;
using System.Linq;
using Maba.VCT.ComLayer;

namespace Maba.VCT.Core.Settings
{
    /// <summary>
    /// MBA-1096: the network loggers this station dials from the database, as one load left them - what the session
    /// journal records (<see cref="Journal.SessionJournal.RecordNetworkLoggers"/>). Immutable: a new load makes a new one.
    /// </summary>
    public sealed class NetworkLoggerList
    {
        /// <summary>The calibrator was signed in for the first time in this run, or another one signed in.</summary>
        public const string WhyCalibrator = "calibrator";
        /// <summary>The same calibrator's list changed (a logger saved or removed in the app).</summary>
        public const string WhyList = "list";
        /// <summary>The load failed and the previous calibrator's loggers were dropped.</summary>
        public const string WhyLoadFailed = "loadFailed";

        public NetworkLoggerList(long version, string calibrator, string why, IEnumerable<NetworkLoggerEntry> loggers,
            IEnumerable<string> skipped = null, IEnumerable<string> leftList = null, string error = null)
        {
            Version = version;
            Calibrator = calibrator;
            Why = why;
            Loggers = (loggers ?? Enumerable.Empty<NetworkLoggerEntry>()).ToList().AsReadOnly();
            Skipped = (skipped ?? Enumerable.Empty<string>()).ToList().AsReadOnly();
            LeftList = (leftList ?? Enumerable.Empty<string>()).ToList().AsReadOnly();
            Error = error;
        }

        /// <summary>Grows with each change in one run, so an older list handed over late never replaces a newer one.</summary>
        public long Version { get; }

        /// <summary>The calibrator the list was read for.</summary>
        public string Calibrator { get; }

        /// <summary><see cref="WhyCalibrator"/>, <see cref="WhyList"/> or <see cref="WhyLoadFailed"/>.</summary>
        public string Why { get; }

        /// <summary>The loggers dialled, in the order of the load.</summary>
        public IList<NetworkLoggerEntry> Loggers { get; }

        /// <summary>Loggers not dialled, with the reason (an address that is not host:port, one already dialled).</summary>
        public IList<string> Skipped { get; }

        /// <summary>MABA numbers in the previous list and not in this one: an open link to one stays until it drops.</summary>
        public IList<string> LeftList { get; }

        /// <summary>Why the load failed (<see cref="WhyLoadFailed"/> only).</summary>
        public string Error { get; }

        /// <summary>The database tunnels in <paramref name="tunnels"/>, as entries.</summary>
        internal static List<NetworkLoggerEntry> EntriesOf(Tunnel[] tunnels)
        {
            return (tunnels ?? new Tunnel[0]).Where(DatabaseTunnels.IsFromDatabase)
                .Select(t => new NetworkLoggerEntry(t.Name.Substring(DatabaseTunnels.NamePrefix.Length), t.TcpClientAddress, t.TcpClientPort))
                .ToList();
        }
    }

    /// <summary>MBA-1096: one network logger from the database: its MABA number and address.</summary>
    public sealed class NetworkLoggerEntry
    {
        public NetworkLoggerEntry(string mabaId, string host, int port)
        {
            MabaId = mabaId;
            Host = host;
            Port = port;
        }

        public string MabaId { get; }
        public string Host { get; }
        public int Port { get; }

        /// <summary>"host:port", as <see cref="ServerCore.TcpEndpointKey"/> forms it.</summary>
        public string Endpoint
        {
            get { return (Host ?? "").Trim() + ":" + Port.ToString(System.Globalization.CultureInfo.InvariantCulture); }
        }
    }
}
