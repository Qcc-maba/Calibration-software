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
        }

        private readonly SessionJournal _journal;
        private readonly object _lock = new object();
        private readonly List<Recent> _recent = new List<Recent>();
        private readonly List<Subscription> _subscriptions = new List<Subscription>();
        private JournalReadingBuilder _builder = new JournalReadingBuilder();
        private string _sessionId;
        /// <summary>The last seq of the session when it was loaded from its files; later lines arrive through Appended.</summary>
        private long _loadedUpTo;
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
            lock (_lock)
            {
                LoadSessionLocked();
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
        /// sends its own seq only when it reconnects.
        /// </summary>
        public IDisposable Subscribe(string sessionId, long afterSeq, IJournalFeedSink sink)
        {
            return Subscribe(sessionId, afterSeq, sink, null);
        }

        /// <inheritdoc cref="Subscribe(string, long, IJournalFeedSink)"/>
        /// <param name="onStart">Told the session the feed starts in (or null) and the seq it starts after -
        /// everything later in that session is sent. Called under the lock the writer takes to announce a
        /// line, so the caller can record the start point before any later line is announced: every line
        /// is then either at or before it (written before the subscription) or after it (the feed sends it).
        /// Must not block.</param>
        public IDisposable Subscribe(string sessionId, long afterSeq, IJournalFeedSink sink, Action<string, long> onStart)
        {
            if (sink == null) throw new ArgumentNullException(nameof(sink));
            Subscription subscription;
            lock (_lock)
            {
                if (_disposed) throw new ObjectDisposedException(nameof(JournalFeed));
                bool resumed = _sessionId != null && afterSeq >= 0 && string.Equals(sessionId, _sessionId, StringComparison.Ordinal);
                long cursor = _sessionId == null ? 0 : afterSeq < 0 ? LastSeqLocked() : resumed ? afterSeq : 0;
                subscription = new Subscription(this, sink, _sessionId, cursor, resumed);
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
                long last;
                last = _journal.LastSeq;
                lock (_lock)
                {
                    subscriptions = _subscriptions.ToList();
                }
                if (subscriptions.All(s => s.IsIdle(last))) return true;
                Thread.Sleep(10);
            }
            return false;
        }

        private void LoadSessionLocked()
        {
            _recent.Clear();
            _builder = new JournalReadingBuilder();
            var lines = _journal.ReadSince(0, out var upTo, out var sessionId);
            _sessionId = sessionId;
            _loadedUpTo = upTo;
            _builder.SessionId = sessionId;
            foreach (var text in lines)
            {
                if (SessionJournal.ParseLine(JournalLine.Verify(text)) is JObject evt)
                {
                    _builder.ApplyEvent((long)evt["seq"], (string)evt["type"], evt["data"] as JObject);
                }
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
            lock (_lock)
            {
                if (_disposed) return;
                if (!string.Equals(e.SessionId, _sessionId, StringComparison.Ordinal))
                {
                    // Another session: a new one, or the unfinished one resumed after the journal waited
                    // for it. Its events so far - this line included - are read from its files (this runs
                    // inside the writer's lock, which ReadSince takes again on the same thread).
                    LoadSessionLocked();
                }
                else if (line is JObject evt)
                {
                    _builder.ApplyEvent(e.Seq, (string)evt["type"], evt["data"] as JObject);
                }
                _recent.Add(new Recent { Seq = e.Seq, Line = line });
                if (_recent.Count > _recentLimit)
                {
                    _recent.RemoveRange(0, _recent.Count - _recentLimit);
                }
                wake = _subscriptions.ToList();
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

        /// <summary>
        /// What comes after <paramref name="afterSeq"/> in the open session: from memory when it
        /// reaches back that far, otherwise null (read the disk).
        /// </summary>
        /// <summary>The last seq the feed knows of in the open session.</summary>
        private long LastSeqLocked()
        {
            return _recent.Count > 0 ? _recent[_recent.Count - 1].Seq : _loadedUpTo;
        }

        private List<Recent> RecentAfterLocked(long afterSeq)
        {
            long last = _recent.Count > 0 ? _recent[_recent.Count - 1].Seq : _loadedUpTo;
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
            private string _sessionId;
            private long _cursor;
            private bool _started;
            private readonly bool _resumed;
            private Task _pump;

            /// <param name="sessionId">The session the cursor is in (the open one when subscribed), or null.</param>
            public Subscription(JournalFeed feed, IJournalFeedSink sink, string sessionId, long cursor, bool resumed)
            {
                _feed = feed;
                _sink = sink;
                _sessionId = sessionId;
                _cursor = cursor;
                _resumed = resumed;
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

            private void Run()
            {
                try
                {
                    while (!_stop.IsCancellationRequested)
                    {
                        Pass();
                        _wake.WaitOne(TimeSpan.FromSeconds(1));
                    }
                }
                catch (Exception ex)
                {
                    Libs.Trace.Tracer.Info("[Journal feed] subscription stopped: {0}", ex.Message);
                }
            }

            /// <summary>Sends everything after the cursor that is written now.</summary>
            private void Pass()
            {
                while (!_stop.IsCancellationRequested)
                {
                    List<Recent> batch;
                    lock (_feed._lock)
                    {
                        if (!_started && string.Equals(_sessionId, _feed._sessionId, StringComparison.Ordinal))
                        {
                            // The start point fixed at Subscribe.
                            _started = true;
                            if (_sessionId != null) _sink.SessionStarted(_sessionId, _cursor, _resumed);
                        }
                        else if (!string.Equals(_sessionId, _feed._sessionId, StringComparison.Ordinal))
                        {
                            // A session opened (or another one) since: it is followed from its start.
                            _cursor = 0;
                            _sessionId = _feed._sessionId;
                            _started = true;
                            if (_sessionId != null) _sink.SessionStarted(_sessionId, 0, false);
                        }
                        if (_sessionId == null) return;
                        batch = _feed.RecentAfterLocked(_cursor);
                    }

                    if (batch == null)
                    {
                        // Older than memory reaches: from the files, capped where they were at the call.
                        var lines = _feed._journal.ReadSince(_cursor, out _, out var sessionId);
                        if (!string.Equals(sessionId, _sessionId, StringComparison.Ordinal)) continue;
                        batch = new List<Recent>(lines.Count);
                        foreach (var text in lines)
                        {
                            var line = SessionJournal.ParseLine(JournalLine.Verify(text));
                            if (line != null) batch.Add(new Recent { Seq = SeqOf(line), Line = line });
                        }
                        if (batch.Count == 0) return;
                    }

                    if (batch.Count == 0) return;
                    foreach (var item in batch)
                    {
                        if (_stop.IsCancellationRequested) return;
                        while (_sink.PendingSends > PendingSendsHigh && !_stop.IsCancellationRequested)
                        {
                            Thread.Sleep(20);
                        }

                        if (item.Line is JArray sample)
                        {
                            FeedReading reading;
                            bool built;
                            lock (_feed._lock)
                            {
                                if (!string.Equals(_sessionId, _feed._sessionId, StringComparison.Ordinal)) break;
                                built = _feed._builder.TryBuild(sample, out reading);
                            }
                            if (built) _sink.Reading(reading);
                        }
                        Volatile.Write(ref _cursor, item.Seq);
                    }
                }
            }

            private static long SeqOf(JToken line)
            {
                return line is JArray a ? (long)a[0] : (long)line["seq"];
            }
        }
    }
}
