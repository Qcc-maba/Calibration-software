using System;
using System.Collections.Generic;
using System.Linq;
using Maba.VCT.ComLayer;

namespace Maba.VCT.Core.Settings
{
    /// <summary>
    /// MBA-1071: decides what a network-logger load does to <see cref="VCTSettings.Tunnels"/>. The ComServer reads the
    /// signed-in calibrator's network loggers at sign-in and on a refresh timer - two threads - and hands each result
    /// (or failure) here; this class owns the "whose loggers are these" state so the decisions can be tested.
    ///
    /// Every result carries the e-mail it was read for. A result for anyone but the calibrator signed in now is stale
    /// (another calibrator signed in while the query ran) and is ignored, success or failure; the sign-in load and the
    /// next refresh are for the right calibrator.
    /// </summary>
    public sealed class NetworkLoggerLoads
    {
        private readonly object gate = new object();
        private readonly Func<string> currentEmail;
        private readonly Action<string> log;

        private string loadedFor; // the calibrator whose loggers the DB tunnels are now; null = none loaded
        private bool failing;     // keeps a database outage from logging on every refresh
        private bool closed;      // the server stopped: later results change nothing
        private long version;     // MBA-1096: of the last list published
        private NetworkLoggerList published;

        /// <summary>
        /// MBA-1096: raised so the session journal can record which calibrator's network loggers are dialled, in three
        /// cases: the DB tunnels change (where a change is logged); a sign-in's load fails (once per calibrator); and a
        /// calibrator's load succeeds with their tunnels unchanged while the last list raised was not their own successful
        /// one - another calibrator's failed sign-in, or their own failed load (review of #147, rounds 2 and 3) - which is
        /// raised as <see cref="NetworkLoggerList.WhyCalibrator"/> with the tunnels and links kept. Raised after this class's lock is left (review of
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

        /// <param name="currentEmail">The calibrator signed in now (or the configured fallback).</param>
        /// <param name="log">Where the decisions are reported, one line each.</param>
        public NetworkLoggerLoads(Func<string> currentEmail, Action<string> log)
        {
            this.currentEmail = currentEmail ?? throw new ArgumentNullException(nameof(currentEmail));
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

        /// <summary>The calibrator whose network loggers the DB tunnels belong to, or null.</summary>
        public string LoadedFor
        {
            get { lock (gate) return loadedFor; }
        }

        /// <summary>
        /// The network loggers (MABA number, address) were read for <paramref name="email"/>. Replaces the DB tunnels
        /// unless the result is stale or nothing changed. Logs only when the list or the calibrator changed.
        /// Returns false when the result was ignored (stale, or the server stopped).
        /// </summary>
        public bool Loaded(VCTSettings settings, string email, IEnumerable<KeyValuePair<string, string>> loggers)
        {
            NetworkLoggerList changed;
            bool applied;
            lock (gate)
            {
                applied = LoadedLocked(settings, email, loggers, out changed);
            }
            Raise(changed);
            return applied;
        }

        private bool LoadedLocked(VCTSettings settings, string email, IEnumerable<KeyValuePair<string, string>> loggers,
            out NetworkLoggerList changed)
        {
            changed = null;
            if (closed) return false;
            if (IsStale(email))
            {
                log(string.Format("Ignored the network loggers read for {0}: {1} signed in meanwhile.", email, currentEmail()));
                return false;
            }

            var sameCalibrator = string.Equals(loadedFor, email, StringComparison.OrdinalIgnoreCase);
            var before = Describe(settings.Tunnels);
            var skipped = new List<string>();
            var replaced = DatabaseTunnels.Replace(settings.Tunnels, loggers, skipped.Add);
            var after = Describe(replaced);

            var wasFailing = failing;
            failing = false;
            // review of #147 (round 2): what was published last is this calibrator's own list, read successfully - not
            // another calibrator's failed sign-in (A, then B whose read failed with nothing to drop, then A again)
            var publishedIsTheirs = published != null && published.Why != NetworkLoggerList.WhyLoadFailed
                && string.Equals(published.Calibrator, email, StringComparison.OrdinalIgnoreCase);
            if (sameCalibrator && before.SequenceEqual(after))
            {
                if (wasFailing) log(string.Format("Network loggers for {0} read again; unchanged.", email));
                if (!publishedIsTheirs)
                {
                    // the tunnels are already theirs - keep them (and their links); the journal is told who is back
                    changed = Publish(new NetworkLoggerList(++version, email, NetworkLoggerList.WhyCalibrator,
                        NetworkLoggerList.EntriesOf(settings.Tunnels), skipped));
                }
                return true; // the usual refresh: nothing changed, keep the tunnels (and their links) as they are
            }

            settings.Tunnels = replaced;
            loadedFor = email;

            foreach (var msg in skipped) log("Network " + msg + ".");
            log(string.Format("Network loggers for {0}: {1}", email, after.Count == 0 ? "none" : string.Join(", ", after)));

            var dropped = before.Select(MabaIdOf).Except(after.Select(MabaIdOf)).ToList();
            if (dropped.Count > 0)
            {
                log(string.Format(
                    "No longer this calibrator's: {0}. An open link to them stays until it drops or the server restarts.",
                    string.Join(", ", dropped)));
            }

            changed = Publish(new NetworkLoggerList(++version, email,
                sameCalibrator && publishedIsTheirs ? NetworkLoggerList.WhyList : NetworkLoggerList.WhyCalibrator,
                NetworkLoggerList.EntriesOf(replaced), skipped, dropped));
            return true;
        }

        /// <summary>
        /// The network loggers could not be read for <paramref name="email"/>. If the DB tunnels belong to another
        /// calibrator (a sign-in whose load failed) they are dropped, so this station stops dialling a colleague's
        /// loggers; a link already open to one stays until it drops. If they are this calibrator's own (a database
        /// blip on a refresh) they are kept. A stale failure is ignored. Returns false when it was ignored (stale, or the server stopped).
        /// </summary>
        public bool Failed(VCTSettings settings, string email, string reason)
        {
            NetworkLoggerList changed;
            bool handled;
            lock (gate)
            {
                handled = FailedLocked(settings, email, reason, out changed);
            }
            Raise(changed);
            return handled;
        }

        private bool FailedLocked(VCTSettings settings, string email, string reason, out NetworkLoggerList changed)
        {
            changed = null;
            if (closed) return false;
            if (IsStale(email))
            {
                log(string.Format("Ignored a failed network-logger read for {0} ({1}): {2} signed in meanwhile.", email, reason, currentEmail()));
                return false;
            }

            var current = Describe(settings.Tunnels);
            var ownedByOther = current.Count > 0 && !string.Equals(loadedFor, email, StringComparison.OrdinalIgnoreCase);
            if (ownedByOther)
            {
                settings.Tunnels = DatabaseTunnels.Replace(settings.Tunnels, null);
                log(string.Format(
                    "Could not read the network loggers for {0} ({1}). {2}'s network loggers are no longer dialled: {3}. Retrying on the next refresh.",
                    email, reason, loadedFor, string.Join(", ", current.Select(MabaIdOf))));
                loadedFor = null;
                changed = Publish(new NetworkLoggerList(++version, email, NetworkLoggerList.WhyLoadFailed, null, null,
                    current.Select(MabaIdOf), reason));
            }
            else
            {
                if (!failing)
                {
                    log(string.Format(
                        "Could not read the network loggers for {0} ({1}); {2}. Retrying on the next refresh.",
                        email, reason, current.Count == 0 ? "none dialled" : "keeping " + string.Join(", ", current.Select(MabaIdOf))));
                }
                if (published == null || !string.Equals(published.Calibrator, email, StringComparison.OrdinalIgnoreCase))
                {
                    // review of #147: a sign-in (or the first load of the run) whose read failed with nothing to drop - the
                    // journal must name the calibrator signed in now, and say their list could not be read. Once: the
                    // next failures for the same calibrator find them named already.
                    changed = Publish(new NetworkLoggerList(++version, email, NetworkLoggerList.WhyLoadFailed,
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

        private bool IsStale(string email)
        {
            return !string.Equals(email, currentEmail(), StringComparison.OrdinalIgnoreCase);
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
