using System;
using System.Collections.Generic;
using System.Linq;
using Maba.VCT.ComLayer;

namespace Maba.VCT.Core.Settings
{
    /// <summary>
    /// MBA-1071: decides what a network-logger load does to <see cref="VCTSettings.Tunnels"/>. The ComServer reads the
    /// network loggers at startup, at sign-in and on a refresh timer - two threads - and hands each result (or failure)
    /// here; this class owns the "whose loggers are these" state so the decisions can be tested.
    ///
    /// Every result carries the owner key it was read for, and a result for anyone but the current owner is stale and
    /// ignored, success or failure. Since 2026-12-24 the owner is the station (its computer name): a logger belongs to
    /// the computer it was set up on, not to the signed-in calibrator, because one calibrator account is often on several
    /// stations (Nofar, Jira 39310). A station's name does not change while it runs, so the owner-change paths (a stale
    /// result, another owner's loggers dropped on a failed load) no longer happen in practice; they are kept, with their
    /// tests, rather than rewriting the publication rules MBA-1096 was reviewed on.
    /// </summary>
    public sealed class NetworkLoggerLoads
    {
        private readonly object gate = new object();
        private readonly Func<string> currentOwner;
        private readonly Action<string> log;

        private string loadedFor; // the owner (station) whose loggers the DB tunnels are now; null = none loaded
        private bool failing;     // keeps a database outage from logging on every refresh
        private bool closed;      // the server stopped: later results change nothing
        private long version;     // MBA-1096: of the last list published
        private NetworkLoggerList published;

        /// <summary>
        /// MBA-1096: raised so the session journal can record which network loggers this station dials, in three cases:
        /// the DB tunnels change (where a change is logged); a load fails (once per owner); and a load succeeds with the
        /// tunnels unchanged while the last list raised was not the owner's own successful one - another owner's failed
        /// load, or its own failed load (review of #147, rounds 2 and 3) - which is raised as <see cref="NetworkLoggerList.WhyStation"/> with the tunnels and links kept. Raised after this class's lock is left (review of
        /// #147: a sign-in must not wait on the journal's disk, and no lock order is created), so two loads on two threads
        /// may be seen out of order: a receiver keeps the list with the highest <see cref="NetworkLoggerList.Version"/>.
        /// A handler that throws is logged and does not stop the change.
        /// </summary>
        public event Action<NetworkLoggerList> Changed;

        /// <summary>MBA-1096: the list as the last change left it, or null before the first one.</summary>
        public NetworkLoggerList Current
        {
            get { lock (gate) return published; }
        }

        /// <param name="currentOwner">Whose loggers are loaded now: the station's computer name in the ComServer.</param>
        /// <param name="log">Where the decisions are reported, one line each.</param>
        public NetworkLoggerLoads(Func<string> currentOwner, Action<string> log)
        {
            this.currentOwner = currentOwner ?? throw new ArgumentNullException(nameof(currentOwner));
            this.log = log ?? (_ => { });
        }

        /// <summary>
        /// The server stopped. From now on every result and failure is ignored without a word, so a load still running
        /// (a sign-in or a refresh that started before the stop) cannot change the tunnels or log after it. Nothing to
        /// wait for: the decision and the write happen under the same lock as this flag.
        /// </summary>
        public void Close()
        {
            lock (gate) closed = true;
        }

        /// <summary>True once <see cref="Close"/> ran.</summary>
        public bool IsClosed
        {
            get { lock (gate) return closed; }
        }

        /// <summary>The owner (station) whose network loggers the DB tunnels belong to, or null.</summary>
        public string LoadedFor
        {
            get { lock (gate) return loadedFor; }
        }

        /// <summary>
        /// The network loggers (MABA number, address) were read for <paramref name="owner"/>. Replaces the DB tunnels
        /// unless the result is stale or nothing changed. Logs only when the list or the owner changed.
        /// Returns false when the result was ignored (stale, or the server stopped).
        /// </summary>
        public bool Loaded(VCTSettings settings, string owner, IEnumerable<KeyValuePair<string, string>> loggers)
        {
            NetworkLoggerList changed;
            bool applied;
            lock (gate)
            {
                applied = LoadedLocked(settings, owner, loggers, out changed);
            }
            Raise(changed);
            return applied;
        }

        private bool LoadedLocked(VCTSettings settings, string owner, IEnumerable<KeyValuePair<string, string>> loggers,
            out NetworkLoggerList changed)
        {
            changed = null;
            if (closed) return false;
            if (IsStale(owner))
            {
                log(string.Format("Ignored the network loggers read for {0}: the owner is {1} now.", owner, currentOwner()));
                return false;
            }

            var sameOwner = string.Equals(loadedFor, owner, StringComparison.OrdinalIgnoreCase);
            var before = Describe(settings.Tunnels);
            var skipped = new List<string>();
            var replaced = DatabaseTunnels.Replace(settings.Tunnels, loggers, skipped.Add);
            var after = Describe(replaced);

            var wasFailing = failing;
            failing = false;
            // review of #147 (round 2): what was published last is this owner's own list, read successfully - not another
            // owner's failed load (A, then B whose read failed with nothing to drop, then A again)
            var publishedIsTheirs = published != null && published.Why != NetworkLoggerList.WhyLoadFailed
                && string.Equals(published.Station, owner, StringComparison.OrdinalIgnoreCase);
            if (sameOwner && before.SequenceEqual(after))
            {
                if (wasFailing) log(string.Format("Network loggers set up on {0} read again; unchanged.", owner));
                if (!publishedIsTheirs)
                {
                    // the tunnels are already theirs - keep them (and their links); the journal is told the list again
                    changed = Publish(new NetworkLoggerList(++version, owner, NetworkLoggerList.WhyStation,
                        NetworkLoggerList.EntriesOf(settings.Tunnels), skipped));
                }
                return true; // the usual refresh: nothing changed, keep the tunnels (and their links) as they are
            }

            settings.Tunnels = replaced;
            loadedFor = owner;

            foreach (var msg in skipped) log("Network " + msg + ".");
            log(string.Format("Network loggers set up on {0}: {1}", owner, after.Count == 0 ? "none" : string.Join(", ", after)));

            var dropped = before.Select(MabaIdOf).Except(after.Select(MabaIdOf)).ToList();
            if (dropped.Count > 0)
            {
                log(string.Format(
                    "No longer set up on this station: {0}. An open link to one is closed on the next rediscovery pass.",
                    string.Join(", ", dropped)));
            }

            changed = Publish(new NetworkLoggerList(++version, owner,
                sameOwner && publishedIsTheirs ? NetworkLoggerList.WhyList : NetworkLoggerList.WhyStation,
                NetworkLoggerList.EntriesOf(replaced), skipped, dropped));
            return true;
        }

        /// <summary>
        /// The network loggers could not be read for <paramref name="owner"/>. If the DB tunnels belong to another owner
        /// they are dropped, so this station stops dialling loggers that are not its own; a link already open to one is
        /// closed on the next rediscovery pass. If they are the owner's own (a database blip on a refresh) they are kept. A stale failure is ignored. Returns false when it was ignored (stale, or the server stopped).
        /// </summary>
        public bool Failed(VCTSettings settings, string owner, string reason)
        {
            NetworkLoggerList changed;
            bool handled;
            lock (gate)
            {
                handled = FailedLocked(settings, owner, reason, out changed);
            }
            Raise(changed);
            return handled;
        }

        private bool FailedLocked(VCTSettings settings, string owner, string reason, out NetworkLoggerList changed)
        {
            changed = null;
            if (closed) return false;
            if (IsStale(owner))
            {
                log(string.Format("Ignored a failed network-logger read for {0} ({1}): the owner is {2} now.", owner, reason, currentOwner()));
                return false;
            }

            var current = Describe(settings.Tunnels);
            var ownedByOther = current.Count > 0 && !string.Equals(loadedFor, owner, StringComparison.OrdinalIgnoreCase);
            if (ownedByOther)
            {
                settings.Tunnels = DatabaseTunnels.Replace(settings.Tunnels, null);
                log(string.Format(
                    "Could not read the network loggers set up on {0} ({1}). {2}'s network loggers are no longer dialled: {3}. Retrying on the next refresh.",
                    owner, reason, loadedFor, string.Join(", ", current.Select(MabaIdOf))));
                loadedFor = null;
                changed = Publish(new NetworkLoggerList(++version, owner, NetworkLoggerList.WhyLoadFailed, null, null,
                    current.Select(MabaIdOf), reason));
            }
            else
            {
                if (!failing)
                {
                    log(string.Format(
                        "Could not read the network loggers set up on {0} ({1}); {2}. Retrying on the next refresh.",
                        owner, reason, current.Count == 0 ? "none dialled" : "keeping " + string.Join(", ", current.Select(MabaIdOf))));
                }
                if (published == null || !string.Equals(published.Station, owner, StringComparison.OrdinalIgnoreCase))
                {
                    // review of #147: the first load of the run (or another owner's) whose read failed with nothing to
                    // drop - the journal must name the owner and say its list could not be read. Once: the next failures
                    // for the same owner find it named already.
                    changed = Publish(new NetworkLoggerList(++version, owner, NetworkLoggerList.WhyLoadFailed,
                        NetworkLoggerList.EntriesOf(settings.Tunnels), null, null, reason));
                }
            }

            failing = true;
            return true;
        }

        /// <summary>MBA-1096: keeps <paramref name="list"/> as <see cref="Current"/>, to be raised once gate is left. Under gate.</summary>
        private NetworkLoggerList Publish(NetworkLoggerList list)
        {
            published = list;
            return list;
        }

        /// <summary>MBA-1096: raises <see cref="Changed"/> for <paramref name="list"/>, if any. Outside gate.</summary>
        private void Raise(NetworkLoggerList list)
        {
            if (list == null) return;
            var handler = Changed;
            if (handler == null) return;
            try
            {
                handler(list);
            }
            catch (Exception ex)
            {
                log("Recording the network-logger list failed: " + ex.Message);
            }
        }

        private bool IsStale(string owner)
        {
            return !string.Equals(owner, currentOwner(), StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>"MABA-no host:port" for each database tunnel, in order.</summary>
        private static List<string> Describe(Tunnel[] tunnels)
        {
            return (tunnels ?? new Tunnel[0]).Where(DatabaseTunnels.IsFromDatabase)
                .Select(t => DatabaseTunnels.MabaIdOf(t) + " " + t.TcpClientAddress + ":" + t.TcpClientPort)
                .ToList();
        }

        private static string MabaIdOf(string described)
        {
            var space = described.IndexOf(' ');
            return space < 0 ? described : described.Substring(0, space);
        }
    }
}
