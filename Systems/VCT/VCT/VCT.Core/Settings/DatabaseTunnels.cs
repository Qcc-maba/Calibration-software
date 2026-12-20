using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Runtime.CompilerServices;
using Maba.VCT.ComLayer;

namespace Maba.VCT.Core.Settings
{
    /// <summary>
    /// MBA-1071: network loggers whose address comes from the database (MeasurementDevices.IP) instead of a
    /// hand-written tunnel in VCT.json. The ComServer reads the network loggers the signed-in calibrator owns and
    /// hands them here; the rediscovery pass then dials them like any configured network instrument (MBA-1058).
    ///
    /// These tunnels live in memory only. They are named "DB " + MABA number for the log, but recognised by the object
    /// itself (the ones <see cref="Replace"/> made), so that the next load can replace them without touching the
    /// tunnels from VCT.json - even one whose hand-written name happens to start with "DB ".
    /// </summary>
    public static class DatabaseTunnels
    {
        public const string NamePrefix = "DB ";

        // the tunnels Replace made; weak, so a tunnel dropped by a later load is not kept alive here
        private static readonly ConditionalWeakTable<Tunnel, object> Made = new ConditionalWeakTable<Tunnel, object>();

        /// <summary>The logger's address as stored in MeasurementDevices.IP: "host:port", e.g. "10.3.3.43:3490".</summary>
        public static bool TryParseEndpoint(string value, out string host, out int port)
        {
            host = null;
            port = 0;
            if (string.IsNullOrWhiteSpace(value)) return false;

            var v = value.Trim();
            var colon = v.LastIndexOf(':');
            if (colon <= 0 || colon == v.Length - 1) return false;

            var h = v.Substring(0, colon).Trim();
            if (h.Length == 0 || h.Any(char.IsWhiteSpace) || h.Contains(":")) return false;

            if (!int.TryParse(v.Substring(colon + 1).Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out var p)
                || p < 1 || p > 65535)
                return false;

            host = h;
            port = p;
            return true;
        }

        public static bool IsFromDatabase(Tunnel t)
        {
            return t != null && Made.TryGetValue(t, out _);
        }

        /// <summary>
        /// MBA-1096: the MABA number of a database tunnel: its name without <see cref="NamePrefix"/>. A tunnel is
        /// recognised by the object, not the name, so a name without the prefix is returned whole, and none as "".
        /// </summary>
        public static string MabaIdOf(Tunnel t)
        {
            var name = t?.Name ?? "";
            return name.StartsWith(NamePrefix, StringComparison.Ordinal) ? name.Substring(NamePrefix.Length) : name;
        }

        /// <summary>
        /// Returns <paramref name="current"/> with its database tunnels replaced by one tunnel per logger in
        /// <paramref name="loggers"/> (MABA number, address). The tunnels from VCT.json are kept as they are, and a
        /// logger whose address one of them already dials is not added again. A logger with an address that is not
        /// "host:port" is skipped and reported through <paramref name="log"/>.
        /// </summary>
        public static Tunnel[] Replace(Tunnel[] current, IEnumerable<KeyValuePair<string, string>> loggers, Action<string> log = null)
        {
            var kept = (current ?? new Tunnel[0]).Where(t => t != null && !IsFromDatabase(t)).ToList();
            var dialled = new HashSet<string>(
                kept.Where(t => t.IsTcpClient()).Select(EndpointKey), StringComparer.OrdinalIgnoreCase);

            var result = new List<Tunnel>(kept);
            foreach (var logger in loggers ?? Enumerable.Empty<KeyValuePair<string, string>>())
            {
                if (!TryParseEndpoint(logger.Value, out var host, out var port))
                {
                    log?.Invoke(string.Format("logger {0}: address '{1}' is not host:port - not dialled", logger.Key, logger.Value));
                    continue;
                }

                var t = new Tunnel { Name = NamePrefix + logger.Key, TcpClientAddress = host, TcpClientPort = port };
                if (!dialled.Add(EndpointKey(t)))
                {
                    log?.Invoke(string.Format("logger {0}: {1}:{2} is already dialled - not added again", logger.Key, host, port));
                    continue;
                }

                Made.Add(t, null);
                result.Add(t);
            }

            return result.ToArray();
        }

        private static string EndpointKey(Tunnel t)
        {
            return t.TcpClientAddress.Trim() + ":" + t.TcpClientPort.ToString(CultureInfo.InvariantCulture);
        }
    }
}
