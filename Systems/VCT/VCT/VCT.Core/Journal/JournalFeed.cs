using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Journal
{
    /// <summary>What a subscriber is handed, in seq order.</summary>
    public interface IJournalFeedSink
    {
        /// <summary>The subscription now follows <paramref name="sessionId"/> from <paramref name="afterSeq"/> (a new session starts at 0).</summary>
        void SessionStarted(string sessionId, long afterSeq, bool resumed);

        /// <summary>One reading. Called from the subscription's own thread, never from the writer's.</summary>
        void Reading(FeedReading reading);

        /// <summary>
        /// MBA-1012 PR 5: one event a browser saved (it carries <c>eventId</c>), as written - so every tab
        /// shows the change, and the tab that made it sees it come back from the journal. Same thread as
        /// <see cref="Reading"/>.
        /// </summary>
        void BrowserEvent(string sessionId, long seq, JObject line);

        /// <summary>
        /// MBA-1012 5d: a subscription made from a time has sent everything that was written when it was
        /// made, up to <paramref name="seq"/>; every line after it is live. Exactly once per such subscription,
        /// before its first live line. When no session was open, or the session changed before the catch-up
        /// ended, it comes right after that session's <see cref="SessionStarted"/> with seq 0: a newer session
        /// holds nothing from before the start time. Same thread as <see cref="Reading"/>.
        /// </summary>
        void CaughtUp(string sessionId, long seq);

        /// <summary>How many lines are still waiting to be sent to this client; the catch-up waits while it is high.</summary>
        int PendingSends { get; }
    }

    /// <summary>
    /// MBA-1012 PR 3: the consumer side of the journal. Every subscribed browser is fed from the
    /// journal only - live, after a reconnect and after a reload alike - through its own cursor:
    /// "everything after seq N", then each line as VCT writes it.
    /// <list type="bullet">
    /// <item>The journal's <see cref="SessionJournal.Appended"/> runs inside the writer: the handler
    /// only parses the line, keeps it in memory and wakes the subscribers. It never reads the disk
    /// and never sends.</item>
    /// <item>Recent lines (<see cref="RecentLimit"/>) are served from memory, so the live graph does not
    /// wait on the disk; a cursor older than that is caught up from the files
    /// (<see cref="SessionJournal.ReadSince(long, out long, out string)"/>, gap-free by its cap).</item>
    /// <item>A catch-up waits while the client still has many lines queued, so a long session replayed
    /// to a reconnecting browser never overflows its send queue.</item>
    /// <item>A new session restarts every cursor at 0 and tells the subscriber.</item>
    /// </list>
    /// </summary>
    public sealed class JournalFeed : IDisposable
    {
        internal const int RecentLimit = 20000;
        internal const int PendingSendsHigh = 1000;

        private struct Recent
        {
            public long Seq;
            public JToken Line;
            /// <summary>
            /// When this scan was held while no session was open, just before it went out on the plain broadcast
            /// (<see cref="JournalAppendedEventArgs.HeldAt"/>), else 0.
            /// </summary>
            public long HeldAt;
        }

        private readonly SessionJournal _journal;
        private readonly object _lock = new object();
        private readonly List<Recent> _recent = new List<Recent>();
        private readonly List<Subscription> _subscriptions = new List<Subscription>();
        private JournalReadingBuilder _builder = new JournalReadingBuilder();
        private string _sessionId;
        /// <summary>The last seq of the session when it was loaded from its files; later lines arrive through Appended.</summary>
        private long _loadedUpTo;
        /// <summary>The session changed and its files are being read on a worker; nothing is built until then.</summary>
        private bool _reloadPending;
        private int _reloadGeneration;
        private bool _disposed;

        private readonly int _recentLimit;

        public JournalFeed(SessionJournal journal) : this(journal, RecentLimit)
        {
        }

        /// <param name="recentLimit">How many recent lines are kept in memory (tests use a few).</param>
        internal JournalFeed(SessionJournal journal, int recentLimit)
        {
            _journal = journal ?? throw new ArgumentNullException(nameof(journal));
            _recentLimit = Math.Max(1, recentLimit);
            // Not subscribed to Appended yet, so reading the files here cannot hold up the writer.
            var loaded = Load(out var upTo, out var sessionId);
            lock (_lock)
            {
                _builder = loaded;
                _sessionId = sessionId;
                _loadedUpTo = upTo;
            }
            _journal.Appended += OnAppended;
        }

        /// <summary>The session the feed follows, or null.</summary>
        public string SessionId { get { lock (_lock) { return _sessionId; } } }

        /// <summary>
        /// Starts feeding <paramref name="sink"/>. A cursor for another session than the open one
        /// (or none) starts at 0, so a browser that held seq 500 of yesterday's session is not skipped
        /// past the start of today's. A negative <paramref name="afterSeq"/> means "from now": a page
        /// just opened wants the live readings, not the whole session replayed into its graph; it
        /// sends its own seq only when it reconnects. A cursor beyond what the open session holds - the
        /// journal lost its unflushed tail in a crash - is brought back to the session's last seq, so
        /// the readings written next are not skipped as already seen.
        /// </summary>
        public IDisposable Subscribe(string sessionId, long afterSeq, IJournalFeedSink sink)
        {
            return Subscribe(sessionId, afterSeq, sink, null);
        }

        /// <inheritdoc cref="Subscribe(string, long, IJournalFeedSink, Action{string, long}, long)"/>
        public IDisposable Subscribe(string sessionId, long afterSeq, IJournalFeedSink sink, Action<string, long> onStart)
        {
            return Subscribe(sessionId, afterSeq, sink, onStart, 0);
        }

        /// <inheritdoc cref="Subscribe(string, long, IJournalFeedSink)"/>
        /// <param name="onStart">Told the session the feed starts in (or null) and the seq it starts after -
        /// everything later in that session is sent. Called under the lock the writer takes to announce a
        /// line, so the caller can record the start point before any later line is announced: every line
        /// is then either at or before it (written before the subscription) or after it (the feed sends it).
        /// Must not block.</param>
        /// <param name="connectedAt">When the browser's connection opened (<see cref="SessionJournal.HoldStamp"/>):
        /// it has had the plain broadcast since, so a scan held and broadcast after that is not sent to it
        /// again. 0 = now.</param>
        public IDisposable Subscribe(string sessionId, long afterSeq, IJournalFeedSink sink, Action<string, long> onStart, long connectedAt)
        {
            return Subscribe(sessionId, afterSeq, sink, onStart, connectedAt, null);
        }

        /// <inheritdoc cref="Subscribe(string, long, IJournalFeedSink, Action{string, long}, long)"/>
        /// <param name="fromTime">MBA-1012 5d: when set, <paramref name="sessionId"/> and <paramref name="afterSeq"/>
        /// are not used. The open session is sent from its start, leaving out what was written before this
        /// time: readings measured earlier (on the station's clock, as the browser shows them) and events
        /// stamped earlier. Only what is written when the call is made is left out that way; then
        /// <see cref="IJournalFeedSink.CaughtUp"/>, and every line after it is sent. A reload refills its
        /// graph from the calibration's start, not from the start of a session that may be weeks old.</param>
        public IDisposable Subscribe(string sessionId, long afterSeq, IJournalFeedSink sink, Action<string, long> onStart, long connectedAt, DateTime? fromTime)
        {
            if (sink == null) throw new ArgumentNullException(nameof(sink));
            Subscription subscription;
            lock (_lock)
            {
                if (_disposed) throw new ObjectDisposedException(nameof(JournalFeed));
                long last = LastSeqLocked();
                bool resumed = fromTime == null && _sessionId != null && afterSeq >= 0 && string.Equals(sessionId, _sessionId, StringComparison.Ordinal);
                long cursor = _sessionId == null || fromTime != null ? 0 : afterSeq < 0 ? last : resumed ? Math.Min(afterSeq, last) : 0;
                subscription = new Subscription(this, sink, _sessionId, cursor, resumed, connectedAt != 0 ? connectedAt : SessionJournal.HoldStamp(),
                    fromTime, last);
                _subscriptions.Add(subscription);
                onStart?.Invoke(_sessionId, cursor);
            }
            subscription.Start();
            return subscription;
        }

        public void Dispose()
        {
            List<Subscription> subscriptions;
            lock (_lock)
            {
                if (_disposed) return;
                _disposed = true;
                subscriptions = _subscriptions.ToList();
                _subscriptions.Clear();
            }
            _journal.Appended -= OnAppended;
            foreach (var s in subscriptions) s.Stop();
        }

        /// <summary>Completes when every subscription has caught up with what is written now. For tests.</summary>
        internal bool WaitIdle(TimeSpan timeout)
        {
            var until = DateTime.UtcNow + timeout;
            while (DateTime.UtcNow < until)
            {
                List<Subscription> subscriptions;
                long last = _journal.LastSeq;
                bool pending;
                lock (_lock)
                {
                    subscriptions = _subscriptions.ToList();
                    pending = _reloadPending;
                }
                if (!pending && subscriptions.All(s => s.IsIdle(last))) return true;
                Thread.Sleep(10);
            }
            return false;
        }

        /// <summary>
        /// MBA-1012 6a: <paramref name="rows"/> (sample rows of <paramref name="sessionId"/>, in seq order) as the
        /// scans copied to the database, built with this feed's builder - it holds every event of the open
        /// session, so each row gets the certificate, clock offset and labels of its own seq. Null when the
        /// builder is not that session's yet (another session is open, or its files are still being read): ask
        /// again shortly. A row that cannot be built (no configuration for it, a time that cannot be read, no
        /// channel) is left out and its seq listed in <paramref name="skipped"/>, so the page can say so
        /// (review of #131).
        /// </summary>
        public IList<SampleScan> BuildSamples(string sessionId, IList<JArray> rows, TimeZoneInfo zone, out IList<long> skipped)
        {
            return BuildSamples(sessionId, rows, zone, out skipped, out _, DateTimeOffset.Now, warm: true);
        }

        /// <inheritdoc cref="BuildSamples(string, IList{JArray}, TimeZoneInfo, out IList{long})"/>
        /// <param name="notReadySeq">The seq the page stopped before because its time is not final yet
        /// (<see cref="JournalReadingBuilder.IsTimeFinal"/>), else 0: the rows after it are left for a later page.</param>
        /// <param name="now">The time now, for the clock-read grace.</param>
        public IList<SampleScan> BuildSamples(string sessionId, IList<JArray> rows, TimeZoneInfo zone, out IList<long> skipped,
            out long notReadySeq, DateTimeOffset now)
        {
            return BuildSamples(sessionId, rows, zone, out skipped, out notReadySeq, now, warm: true);
        }

        private IList<SampleScan> BuildSamples(string sessionId, IList<JArray> rows, TimeZoneInfo zone, out IList<long> skipped,
            out long notReadySeq, DateTimeOffset now, bool warm)
        {
            notReadySeq = 0;
            var scans = new List<SampleScan>(rows.Count);
            var missed = new List<long>();
            skipped = missed;
            if (warm) WarmSampleHistory(sessionId, rows, zone);
            Dictionary<string, DateTime> lastUtc;
            lock (_lock)
            {
                if (_reloadPending || !string.Equals(sessionId, _sessionId, StringComparison.Ordinal)) return null;
                if (!string.Equals(_sampleUtcSession, sessionId, StringComparison.Ordinal))
                {
                    _sampleUtcSession = sessionId;
                    _sampleUtcHistory.Clear();
                }
                // Review of #131: a PC-timed scan in the repeated hour is placed after the logger's scan just before
                // this page, whichever page built it and in whatever order pages were asked for.
                long firstSeq = rows.Count > 0 && rows[0] != null && rows[0].Count > 0 ? (long)rows[0][0] : long.MaxValue;
                lastUtc = new Dictionary<string, DateTime>(StringComparer.Ordinal);
                foreach (var logger in _sampleUtcHistory)
                {
                    int i = LastBefore(logger.Value, firstSeq);
                    if (i >= 0) lastUtc[logger.Key] = logger.Value[i].Value;
                }
            }

            foreach (var row in rows)
            {
                long seq = row != null && row.Count > 0 && row[0].Type == JTokenType.Integer ? (long)row[0] : -1;
                // Review of #131: one row at a time, as the subscriptions do, so a page never holds up the writer
                // (OnAppended takes this lock inside the journal's).
                lock (_lock)
                {
                    if (_reloadPending || !string.Equals(sessionId, _sessionId, StringComparison.Ordinal)) return null;
                    if (warm && !_builder.IsTimeFinal(row, now))
                    {
                        notReadySeq = seq;
                        break;
                    }
                    try
                    {
                        if (_builder.TryBuildSample(row, zone, lastUtc, out var scan))
                        {
                            scans.Add(scan);
                            Remember(scan.LoggerKey, scan.Seq, scan.TimeUtc);
                        }
                        else
                        {
                            missed.Add(seq);
                        }
                    }
                    catch (Exception ex)
                    {
                        missed.Add(seq);
                        Libs.Trace.Tracer.Info("[Journal feed] sample row {0} not built: {1}", seq, ex.Message);
                    }
                }
            }
            return scans;
        }

        /// <summary>
        /// Review of #131: after a VCT restart, or when pages are asked out of order, the history may stop well before a
        /// page that has a PC-timed scan inside the repeated hour. For such a page only, the session's rows between
        /// where the history stops and the page are built from the journal (a page at a time, outside the lock).
        /// </summary>
        private void WarmSampleHistory(string sessionId, IList<JArray> rows, TimeZoneInfo zone)
        {
            if (rows.Count == 0 || rows[0] == null || rows[0].Count == 0) return;
            long firstSeq = (long)rows[0][0];
            if (!rows.Any(r => JournalReadingBuilder.IsAmbiguousPcTimed(r, zone))) return;
            // Review of #131: from where each logger's remembered scans stop before the page - the earliest of those, or
            // the top when a logger has none before it - so a gap between what was built and the page is filled too.
            long after = 0;
            lock (_lock)
            {
                if (string.Equals(_sampleUtcSession, sessionId, StringComparison.Ordinal) && _sampleUtcHistory.Count > 0)
                {
                    long earliest = long.MaxValue;
                    foreach (var logger in _sampleUtcHistory.Values)
                    {
                        int i = LastBefore(logger, firstSeq);
                        earliest = Math.Min(earliest, i >= 0 ? logger[i].Key : 0);
                    }
                    after = earliest == long.MaxValue ? 0 : earliest;
                }
            }
            while (after < firstSeq - 1)
            {
                var earlier = _journal.ReadSamples(after, 2000, int.MaxValue, out var readSession, out var more, out var last);
                if (!string.Equals(readSession, sessionId, StringComparison.Ordinal)) return;
                var before = earlier.Where(r => r.Count > 0 && (long)r[0] < firstSeq).ToList();
                if (before.Count > 0 && BuildSamples(sessionId, before, zone, out _, out _, DateTimeOffset.Now, warm: false) == null) return;
                if (!more || last <= after || before.Count < earlier.Count) return;
                after = last;
            }
        }

        /// <summary>Scans remembered per logger, the oldest dropped beyond this.</summary>
        internal const int SampleUtcHistoryLimit = 20000;

        /// <summary>The session <see cref="_sampleUtcHistory"/> belongs to.</summary>
        private string _sampleUtcSession;
        /// <summary>Each logger's scans built for the database, by seq: their UTC. Under <see cref="_lock"/>.</summary>
        private readonly Dictionary<string, List<KeyValuePair<long, DateTime>>> _sampleUtcHistory =
            new Dictionary<string, List<KeyValuePair<long, DateTime>>>(StringComparer.Ordinal);

        private void Remember(string loggerKey, long seq, DateTime utc)
        {
            if (!_sampleUtcHistory.TryGetValue(loggerKey, out var list))
            {
                _sampleUtcHistory[loggerKey] = list = new List<KeyValuePair<long, DateTime>>();
            }
            int i = LastBefore(list, seq + 1);
            var entry = new KeyValuePair<long, DateTime>(seq, utc);
            if (i >= 0 && list[i].Key == seq) list[i] = entry;
            else list.Insert(i + 1, entry);
            // trimmed at the end away from the row just added (review of #131): warming early rows of a long session
            // must not throw away the very rows it built
            if (list.Count > SampleUtcHistoryLimit)
            {
                int extra = list.Count - SampleUtcHistoryLimit;
                if (i + 1 < list.Count / 2) list.RemoveRange(list.Count - extra, extra);
                else list.RemoveRange(0, extra);
            }
        }

        /// <summary>The index of the last entry with seq below <paramref name="seq"/>, or -1.</summary>
        private static int LastBefore(List<KeyValuePair<long, DateTime>> list, long seq)
        {
            int lo = 0, hi = list.Count - 1, found = -1;
            while (lo <= hi)
            {
                int mid = (lo + hi) / 2;
                if (list[mid].Key < seq) { found = mid; lo = mid + 1; }
                else hi = mid - 1;
            }
            return found;
        }

        /// <summary>The open session's events read from its files, into a new builder. Never under the feed's lock.</summary>
        private JournalReadingBuilder Load(out long upTo, out string sessionId)
        {
            var builder = new JournalReadingBuilder();
            var lines = _journal.ReadSince(0, out upTo, out sessionId);
            builder.SessionId = sessionId;
            foreach (var text in lines)
            {
                if (SessionJournal.ParseLine(JournalLine.Verify(text)) is JObject evt)
                {
                    builder.ApplyEvent((long)evt["seq"], (string)evt["type"], evt["data"] as JObject, evt["pc"]);
                }
            }
            return builder;
        }

        /// <summary>
        /// Reads the new session's files on a worker thread - the handler that noticed the change runs
        /// inside the writer's lock and must not - then applies what was announced meanwhile and lets
        /// the subscribers go on.
        /// </summary>
        private void Reload(int generation)
        {
            try
            {
                var loaded = Load(out var upTo, out var sessionId);
                List<Subscription> wake;
                lock (_lock)
                {
                    if (_disposed || generation != _reloadGeneration) return;
                    if (!string.Equals(sessionId, _sessionId, StringComparison.Ordinal))
                    {
                        // Yet another change since; that one's reload follows.
                        return;
                    }
                    foreach (var r in _recent)
                    {
                        if (r.Seq > upTo && r.Line is JObject evt)
                        {
                            loaded.ApplyEvent(r.Seq, (string)evt["type"], evt["data"] as JObject, evt["pc"]);
                        }
                    }
                    _builder = loaded;
                    _loadedUpTo = upTo;
                    _reloadPending = false;
                    wake = _subscriptions.ToList();
                }
                foreach (var s in wake) s.Wake();
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal feed] reading session {0} failed: {1}; trying again", _sessionId, ex.Message);
                Thread.Sleep(1000);
                Task.Run(() => Reload(generation));
            }
        }

        private void OnAppended(object sender, JournalAppendedEventArgs e)
        {
            JToken line;
            try
            {
                line = SessionJournal.ParseLine(JournalLine.Verify(e.Line));
            }
            catch
            {
                return;
            }
            if (line == null) return;

            List<Subscription> wake;
            int reload = 0;
            lock (_lock)
            {
                if (_disposed) return;
                if (!string.Equals(e.SessionId, _sessionId, StringComparison.Ordinal))
                {
                    // Another session: a new one, or the unfinished one resumed after the journal waited
                    // for it. Its files are read on a worker; until then nothing is built from it.
                    _recent.Clear();
                    _builder = new JournalReadingBuilder { SessionId = e.SessionId };
                    _sessionId = e.SessionId;
                    _loadedUpTo = 0;
                    _reloadPending = true;
                    reload = ++_reloadGeneration;
                }
                else if (line is JObject evt && !_reloadPending)
                {
                    _builder.ApplyEvent(e.Seq, (string)evt["type"], evt["data"] as JObject, evt["pc"]);
                }
                _recent.Add(new Recent { Seq = e.Seq, Line = line, HeldAt = e.HeldAt });
                if (_recent.Count > _recentLimit)
                {
                    _recent.RemoveRange(0, _recent.Count - _recentLimit);
                }
                wake = _subscriptions.ToList();
            }
            if (reload != 0)
            {
                Task.Run(() => Reload(reload));
            }
            foreach (var s in wake) s.Wake();
        }

        private void Remove(Subscription subscription)
        {
            lock (_lock)
            {
                _subscriptions.Remove(subscription);
            }
        }

        /// <summary>The last seq the feed knows of in the open session.</summary>
        private long LastSeqLocked()
        {
            return _recent.Count > 0 ? _recent[_recent.Count - 1].Seq : _loadedUpTo;
        }

        /// <summary>
        /// What comes after <paramref name="afterSeq"/> in the open session: from memory when it
        /// reaches back that far, otherwise null (read the disk).
        /// </summary>
        private List<Recent> RecentAfterLocked(long afterSeq)
        {
            long last = LastSeqLocked();
            if (afterSeq >= last) return new List<Recent>();
            if (_recent.Count == 0 || _recent[0].Seq > afterSeq + 1) return null;
            return _recent.Where(r => r.Seq > afterSeq).ToList();
        }

        private sealed class Subscription : IDisposable
        {
            private readonly JournalFeed _feed;
            private readonly IJournalFeedSink _sink;
            private readonly AutoResetEvent _wake = new AutoResetEvent(true);
            private readonly CancellationTokenSource _stop = new CancellationTokenSource();
            /// <summary>When its connection opened, on the clock held scans are stamped with.</summary>
            private readonly long _subscribedAt;
            private readonly bool _resumed;
            private string _sessionId;
            private long _cursor;
            private bool _started;
            private Task _pump;
            private int _failuresLogged;
            /// <summary>What is written up to <see cref="_replayUpTo"/> before this time is left out; null when made from a seq,
            /// once caught up, or when the session it was meant for is not the one followed.</summary>
            private DateTime? _fromTime;
            private readonly long _replayUpTo;
            /// <summary>Made from a time and <see cref="IJournalFeedSink.CaughtUp"/> not sent yet: it is sent exactly once.</summary>
            private bool _caughtUpOwed;
            /// <summary>
            /// MBA-1012 5d: the last seq written before it subscribed, in the session it follows (0 once another
            /// session is followed). A reading up to it is history and keeps <see cref="FeedReading.Labels"/>,
            /// the sensors of that time; a later one is live and is labelled from the connection, as before.
            /// </summary>
            private long _historyUpTo;

            /// <param name="sessionId">The session the cursor is in (the open one when subscribed), or null.</param>
            /// <param name="subscribedAt">When it subscribed (<see cref="SessionJournal.HoldStamp"/>).</param>
            /// <param name="fromTime">See <see cref="JournalFeed.Subscribe(string, long, IJournalFeedSink, Action{string, long}, long, DateTime?)"/>.</param>
            /// <param name="replayUpTo">The session's last seq when it subscribed.</param>
            public Subscription(JournalFeed feed, IJournalFeedSink sink, string sessionId, long cursor, bool resumed, long subscribedAt,
                DateTime? fromTime = null, long replayUpTo = 0)
            {
                _feed = feed;
                _sink = sink;
                _sessionId = sessionId;
                _cursor = cursor;
                _resumed = resumed;
                _subscribedAt = subscribedAt;
                // No session open yet: the one that opens is newer than the start time, so all of it is sent.
                _fromTime = sessionId == null ? null : fromTime;
                _replayUpTo = replayUpTo;
                _historyUpTo = sessionId == null ? 0 : replayUpTo;
                _caughtUpOwed = fromTime != null;
            }

            /// <summary>
            /// Tells the sink, once, that what was written before it subscribed from a time is all sent:
            /// when the cursor reaches <see cref="_replayUpTo"/>, or <paramref name="nextSeq"/> (the line about to go)
            /// is past it, so CaughtUp always comes before the first live line. In a session other than the one
            /// subscribed to (none was open, or it changed) nothing was written before, so at once.
            /// </summary>
            private void CaughtUpIfDone(long nextSeq = 0)
            {
                if (!_caughtUpOwed) return;
                long seq;
                if (_fromTime == null)
                {
                    seq = Volatile.Read(ref _cursor);
                }
                else
                {
                    if (Volatile.Read(ref _cursor) < _replayUpTo && nextSeq <= _replayUpTo) return;
                    seq = _replayUpTo;
                }
                _caughtUpOwed = false;
                _fromTime = null;
                try
                {
                    _sink.CaughtUp(_sessionId, seq);
                }
                catch (Exception ex)
                {
                    Log("caught-up not sent: " + ex.Message);
                }
            }

            /// <summary>Whether a line written before the subscription is older than its start time, and so left out.</summary>
            private bool BeforeFromTime(long seq, DateTime time)
            {
                return _fromTime.HasValue && seq <= _replayUpTo && time < _fromTime.Value;
            }

            public void Start()
            {
                _pump = Task.Factory.StartNew(Run, TaskCreationOptions.LongRunning);
            }

            public void Wake()
            {
                try { _wake.Set(); } catch (ObjectDisposedException) { }
            }

            public bool IsIdle(long lastSeq)
            {
                return Volatile.Read(ref _cursor) >= lastSeq && _started;
            }

            public void Dispose()
            {
                _feed.Remove(this);
                Stop();
            }

            public void Stop()
            {
                _stop.Cancel();
                Wake();
            }

            /// <summary>
            /// The subscription's own thread. A failure never ends it: the browser would go silent
            /// while the plain broadcast keeps skipping it. A bad line is logged and passed over (see
            /// <see cref="Send"/>); anything else is logged and the next pass tries again.
            /// </summary>
            private void Run()
            {
                while (!_stop.IsCancellationRequested)
                {
                    try
                    {
                        Pass();
                    }
                    catch (Exception ex)
                    {
                        Log("pass failed: " + ex.Message);
                    }
                    try
                    {
                        _wake.WaitOne(TimeSpan.FromSeconds(1));
                    }
                    catch (ObjectDisposedException)
                    {
                        return;
                    }
                }
            }

            private void Log(string message)
            {
                // A fault that repeats every pass is logged a few times, not every second.
                if (Interlocked.Increment(ref _failuresLogged) <= 20)
                {
                    Libs.Trace.Tracer.Info("[Journal feed] {0}", message);
                }
            }

            /// <summary>Sends everything after the cursor that is written now.</summary>
            private void Pass()
            {
                while (!_stop.IsCancellationRequested)
                {
                    List<Recent> batch;
                    string announceSession = null;
                    long announceAfter = 0;
                    bool announceResumed = false;
                    lock (_feed._lock)
                    {
                        if (!_started && string.Equals(_sessionId, _feed._sessionId, StringComparison.Ordinal))
                        {
                            // The start point fixed at Subscribe.
                            _started = true;
                            announceSession = _sessionId;
                            announceAfter = _cursor;
                            announceResumed = _resumed;
                        }
                        else if (!string.Equals(_sessionId, _feed._sessionId, StringComparison.Ordinal))
                        {
                            // A session opened (or another one) since: it is followed from its start.
                            _cursor = 0;
                            _sessionId = _feed._sessionId;
                            _started = true;
                            announceSession = _sessionId;
                            // Opened after the subscription: nothing in it is older than the start time, so all
                            // of it is sent and an owed CaughtUp goes right after its SessionStarted.
                            _fromTime = null;
                            _historyUpTo = 0;
                        }
                        batch = _sessionId == null || _feed._reloadPending ? new List<Recent>() : _feed.RecentAfterLocked(_cursor);
                    }

                    // Sent outside the lock: the writer waits on it to announce every line.
                    if (announceSession != null) _sink.SessionStarted(announceSession, announceAfter, announceResumed);
                    if (_sessionId == null) return;
                    if (announceSession != null && _fromTime == null) CaughtUpIfDone();

                    if (batch == null)
                    {
                        // Older than memory reaches: from the files, capped where they were at the call.
                        var lines = _feed._journal.ReadSince(_cursor, out _, out var sessionId);
                        // The session closed or changed meanwhile: wait for the next pass.
                        if (!string.Equals(sessionId, _sessionId, StringComparison.Ordinal)) return;
                        batch = new List<Recent>(lines.Count);
                        foreach (var text in lines)
                        {
                            var line = SessionJournal.ParseLine(JournalLine.Verify(text));
                            if (line != null) batch.Add(new Recent { Seq = SeqOf(line), Line = line, HeldAt = HeldAtOf(line) });
                        }
                    }

                    if (batch.Count == 0)
                    {
                        CaughtUpIfDone();
                        return;
                    }
                    foreach (var item in batch)
                    {
                        if (_stop.IsCancellationRequested) return;
                        while (_sink.PendingSends > PendingSendsHigh && !_stop.IsCancellationRequested)
                        {
                            Thread.Sleep(20);
                        }
                        CaughtUpIfDone(item.Seq);
                        if (!Send(item)) return;
                        Volatile.Write(ref _cursor, item.Seq);
                    }
                    CaughtUpIfDone();
                }
            }

            /// <summary>One line to the browser. False when the session changed under it (the next pass restarts).</summary>
            private bool Send(Recent item)
            {
                if (item.Line is JObject evt)
                {
                    if (evt["data"]?["eventId"]?.Type != JTokenType.String) return true;
                    if (_fromTime.HasValue && TryParseStamp(evt["pc"], out var stamped) && BeforeFromTime(item.Seq, stamped)) return true;
                    try
                    {
                        _sink.BrowserEvent(_sessionId, item.Seq, evt);
                    }
                    catch (Exception ex)
                    {
                        Log("seq " + item.Seq + " (event) not sent: " + ex.Message);
                    }
                    return true;
                }

                var sample = item.Line as JArray;
                if (sample == null) return true;

                // Held while no session was open and sent on the plain broadcast then, to every browser
                // connected at that moment: this one was, so it has it.
                if (item.HeldAt != 0 && item.HeldAt > _subscribedAt) return true;

                FeedReading reading = null;
                bool built;
                try
                {
                    lock (_feed._lock)
                    {
                        if (!string.Equals(_sessionId, _feed._sessionId, StringComparison.Ordinal)) return false;
                        built = _feed._builder.TryBuild(sample, out reading);
                    }
                    if (built && item.Seq > _historyUpTo) reading.Labels = null;
                    if (built && !BeforeFromTime(item.Seq, reading.Time)) _sink.Reading(reading);
                }
                catch (Exception ex)
                {
                    // A line that cannot be built or sent is passed over; the next one still goes.
                    Log("seq " + item.Seq + " not sent: " + ex.Message);
                }
                return true;
            }

            /// <summary>An event's <c>pc</c> stamp (written with its offset) as the station's local time.</summary>
            private static bool TryParseStamp(JToken pc, out DateTime local)
            {
                local = default(DateTime);
                if (pc?.Type != JTokenType.String) return false;
                if (!DateTimeOffset.TryParse((string)pc, System.Globalization.CultureInfo.InvariantCulture,
                    System.Globalization.DateTimeStyles.AssumeLocal, out var stamp)) return false;
                local = stamp.LocalDateTime;
                return true;
            }

            private static long SeqOf(JToken line)
            {
                return line is JArray a ? (long)a[0] : (long)line["seq"];
            }

            /// <summary>The held-scan stamp a sample row carries as its 9th element, else 0.</summary>
            private static long HeldAtOf(JToken line)
            {
                return line is JArray a && a.Count > 8 && a[8].Type == JTokenType.Integer ? (long)a[8] : 0;
            }
        }
    }
}
