using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Journal
{
    /// <summary>Source of "now" for the journal, so tests control time.</summary>
    public interface IJournalClock
    {
        DateTimeOffset Now { get; }
    }

    internal sealed class SystemJournalClock : IJournalClock
    {
        public DateTimeOffset Now => DateTimeOffset.Now;
    }

    /// <summary>One line just made durable; handed to listeners after the flush.</summary>
    public sealed class JournalAppendedEventArgs : EventArgs
    {
        public JournalAppendedEventArgs(string sessionId, long seq, bool isSample, string line, long heldAt = 0)
        {
            SessionId = sessionId;
            Seq = seq;
            IsSample = isSample;
            Line = line;
            HeldAt = heldAt;
        }

        /// <summary>
        /// A scan written late, from the records a logger held while no session was open: when it was held,
        /// just before its plain broadcast (<see cref="SessionJournal.HoldStamp"/>), else 0. Browsers that
        /// were subscribed at that moment had it then; the feed does not send it to them again.
        /// </summary>
        public long HeldAt { get; }

        public string SessionId { get; }
        public long Seq { get; }
        public bool IsSample { get; }
        /// <summary>The line exactly as written, checksum included.</summary>
        public string Line { get; }
    }

    /// <summary>
    /// MBA-1012: the station's session journal - everything a calibration run produces, on disk
    /// before anything else sees it.
    ///
    /// <code>
    /// &lt;root&gt;\&lt;sessionId&gt;\
    ///   samples.jsonl   [seq, loggerRef, epoch, loggerTime, pcTime, configVer, [raw...], {flags}, crc]
    ///   events.jsonl    {"seq":..,"pc":..,"type":..,"data":{..},"crc":..}
    ///   session.json    snapshot of the state below; always rebuildable from events.jsonl
    /// </code>
    ///
    /// <list type="bullet">
    /// <item>One seq per session, shared by samples and events, so one cursor orders everything.</item>
    /// <item>Every line is one write followed by <c>Flush(true)</c>; a line torn by a power loss fails
    /// its checksum and is cut off when the journal is opened again.</item>
    /// <item>Samples are RAW values in the channel order of their configVer. A channel with no reading
    /// is null with a flag (<c>"D"</c> disconnected). <c>loggerTime</c> is the logger's own clock as read;
    /// PC time = loggerTime + the offset of the logger's latest ClockOffset at or before the sample's seq. <c>pcTime</c> is written only
    /// when the logger has no clock of its own (DAQ-9600).</item>
    /// <item>A write failure never throws into a measurement loop: it is reported through
    /// <see cref="StorageProblem"/> and the next append tries again.</item>
    /// </list>
    /// </summary>
    public sealed class SessionJournal : IDisposable
    {
        public const int SchemaVersion = 1;
        internal const string SamplesFile = "samples.jsonl";
        internal const string EventsFile = "events.jsonl";
        internal const string SnapshotFile = "session.json";
        internal const string TimeFormat = "yyyy-MM-dd'T'HH:mm:ss";

        /// <summary>Below this much free space the journal warns.</summary>
        public long LowSpaceBytes { get; set; } = 1L * 1024 * 1024 * 1024;

        private static readonly TimeSpan SpaceCheckEvery = TimeSpan.FromSeconds(60);
        private static readonly TimeSpan ProblemRepeatEvery = TimeSpan.FromMinutes(30);

        private readonly object _lock = new object();
        private readonly IJournalClock _clock;
        private readonly Func<string, long?> _freeBytes;

        private SessionState _state;
        private string _sessionDir;
        /// <summary>MBA-1096: this run's network loggers, written at the start of every session (under _lock).</summary>
        private readonly NetworkLoggerRecord _network = new NetworkLoggerRecord();
        private FileStream _samples;
        private FileStream _events;

        private DateTimeOffset _lastSpaceCheck = DateTimeOffset.MinValue;

        /// <summary>
        /// MBA-1012 6c: the state of a session a rule just closed (all reports sent, idle), whose loggers go on:
        /// the next session starts with their binding, configuration, clock, certificates and setup, so its
        /// scans can be built without a logger init. Only within one run; a restart re-inits every logger.
        /// </summary>
        private SessionState _carry;

        /// <summary>
        /// MBA-1012 6c (review of #133): the browser event ids of the session a rule just closed, with its id: a retry
        /// of one whose answer was lost (the ReportSent that closed it) is answered from there, not saved again.
        /// </summary>
        private string _lastClosedId;
        private Dictionary<string, long> _lastClosedEvents;
        /// <summary>MBA-634: the manual readings of the session a rule just closed, as they stood.</summary>
        private List<JObject> _lastClosedManualReadings;

        /// <summary>MBA-1012 6c: when the open session last had a scan (or opened, or was resumed): the idle rule's clock.</summary>
        private DateTimeOffset _lastScanAt;

        /// <summary>
        /// MBA-1012 6c-2 (Jira 38973): the database this station works against now (PROD / STAGE,
        /// <see cref="StationDatabase.TargetOf"/>), written into each new session so its samples are never copied to the
        /// other one; null when not known (sessions then carry none, as before). Set before <see cref="OpenLatest"/>.
        /// </summary>
        public string DatabaseTarget { get; set; }

        /// <summary>MBA-1012 6c: no scan for this long closes the open session (Jira 38973).</summary>
        public TimeSpan IdleClose { get; set; } = TimeSpan.FromHours(24);

        /// <summary>MBA-1012 6c: a closed session whose samples are all confirmed is deleted this long after it closed (Jira 38973).</summary>
        public TimeSpan ClosedSessionKeep { get; set; } = TimeSpan.FromDays(7);

        /// <summary>MBA-1012 6c: in a closed session's folder, how far its samples were confirmed after it closed.</summary>
        internal const string ConfirmedFile = "confirmed.json";

        /// <summary>After the session files could not be opened, no new attempt before this.</summary>
        private DateTimeOffset _openRetryAt = DateTimeOffset.MinValue;
        private static readonly TimeSpan OpenRetryEvery = TimeSpan.FromSeconds(30);

        /// <summary>
        /// An unclosed session found at start-up whose files could not be opened. It is retried
        /// instead of starting a new session, which would leave it behind (resume after a crash).
        /// </summary>
        private string _resumeDir;
        private int _resumeFailures;

        /// <summary>
        /// A session that still cannot be reopened after this many attempts (~5 min) is given up:
        /// it stays on disk, and a new session starts so the run is journaled at all.
        /// </summary>
        internal const int MaxResumeAttempts = 10;

        /// <summary>The exception of the last failed recover or open, to tell a lock from a lasting fault.</summary>
        private Exception _lastOpenError;
        private readonly Dictionary<string, DateTimeOffset> _lastProblem = new Dictionary<string, DateTimeOffset>();

        public SessionJournal(string root, IJournalClock clock = null, Func<string, long?> freeBytes = null)
        {
            if (string.IsNullOrWhiteSpace(root)) throw new ArgumentException("root");
            Root = root;
            _clock = clock ?? new SystemJournalClock();
            _freeBytes = freeBytes ?? DefaultFreeBytes;
        }

        /// <summary><c>C:\ProgramData\MABA\Sessions</c>. Not under the install folder: Setup deletes that on upgrade.</summary>
        public static string DefaultRoot =>
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "MABA", "Sessions");

        public string Root { get; }

        /// <summary>The open session, or null.</summary>
        public string SessionId { get { lock (_lock) { return _state?.SessionId; } } }

        public long LastSeq { get { lock (_lock) { return _state?.LastSeq ?? 0; } } }

        /// <summary>Raised after a line is on disk. Handlers must not block: they run inside the writer.</summary>
        public event EventHandler<JournalAppendedEventArgs> Appended;

        /// <summary>A write failed or space is low. The text is for the operator; repeated at most every 30 min per kind.</summary>
        public event Action<string, string> StorageProblem;

        #region Open, start, close

        /// <summary>
        /// Opens the newest session that was not closed, recovering it from its files, or leaves no
        /// session open when there is none. Returns the session id or null.
        /// </summary>
        public string OpenLatest()
        {
            lock (_lock)
            {
                CloseFiles();
                _state = null;
                _sessionDir = null;
                _resumeDir = null;
                _resumeFailures = 0;
                _openRetryAt = DateTimeOffset.MinValue;

                if (!PrepareRoot())
                {
                    return null;
                }

                foreach (var dir in Directory.GetDirectories(Root).OrderByDescending(d => Path.GetFileName(d), StringComparer.Ordinal))
                {
                    if (!TryRecover(dir, out var state))
                    {
                        if (ResumeFailed(dir))
                        {
                            // A lasting fault: this folder is given up; an older unclosed one may still resume.
                            continue;
                        }
                        // Locked for now: EnsureSession retries it rather than start a new session.
                        return null;
                    }
                    if (state != null && !state.Closed)
                    {
                        var resumed = Resume(dir, state);
                        return resumed != null && CloseIfOtherDatabaseLocked(state) ? null : resumed;
                    }
                }
                return null;
            }
        }

        /// <summary>Starts a new session when none is open. Returns the open session id (or null when the disk refuses).</summary>
        public string EnsureSession(string reason)
        {
            lock (_lock)
            {
                if (_state != null)
                {
                    return _state.SessionId;
                }
                if (_clock.Now < _openRetryAt)
                {
                    // The last attempt failed moments ago; a scan every few seconds must not retry each time.
                    return null;
                }
                if (!PrepareRoot())
                {
                    return null;
                }

                if (_resumeDir != null)
                {
                    var resumeDir = _resumeDir;
                    if (TryRecover(resumeDir, out var resumed))
                    {
                        if (resumed != null && !resumed.Closed)
                        {
                            var resumedId = Resume(resumeDir, resumed);
                            // review of #135: a session resumed late (its files were locked at start-up) is checked too
                            if (resumedId != null && !CloseIfOtherDatabaseLocked(resumed)) return resumedId;
                            if (resumedId == null && _resumeDir != null) return null;
                            // Given up just now, or closed for its database: fall through to a new session.
                        }
                        _resumeDir = null;
                    }
                    else if (!ResumeFailed(resumeDir))
                    {
                        return null;
                    }
                }

                var now = _clock.Now;
                var id = now.ToString("yyyy-MM-dd'T'HH-mm-ss", CultureInfo.InvariantCulture);
                var dir = Path.Combine(Root, id);
                for (int n = 2; Directory.Exists(dir); n++)
                {
                    dir = Path.Combine(Root, id + "-" + n);
                }

                try
                {
                    Directory.CreateDirectory(dir);
                }
                catch (Exception ex)
                {
                    Report("write", "Cannot create the session folder " + dir + ": " + ex.Message);
                    return null;
                }

                _sessionDir = dir;
                _state = new SessionState { SessionId = Path.GetFileName(dir) };
                if (!TryOpenFiles())
                {
                    _state = null;
                    _sessionDir = null;
                    _openRetryAt = _clock.Now + OpenRetryEvery;
                    // Nothing was written: remove the folder rather than leave one empty session per attempt.
                    try { Directory.Delete(dir, true); } catch { }
                    return null;
                }
                var started = new JObject { ["schema"] = SchemaVersion, ["reason"] = reason, ["unitSn"] = true };
                if (DatabaseTarget != null) started["db"] = DatabaseTarget;
                AppendEventLocked("SessionStarted", started);
                _lastScanAt = _clock.Now;
                var carry = _carry;
                _carry = null;
                if (carry != null) WriteCarryLocked(carry);
                WriteNetworkLoggersLocked("sessionStart");
                return _state.SessionId;
            }
        }

        /// <summary>
        /// Recovers a session folder. False (reported) when it cannot be read now; true with a null
        /// state when the folder holds no session.
        /// </summary>
        private bool TryRecover(string dir, out SessionState state)
        {
            try
            {
                state = Recover(dir);
                return true;
            }
            catch (Exception ex)
            {
                _lastOpenError = ex;
                Report("write", "Cannot read the open session in " + dir + ": " + ex.Message);
                state = null;
                return false;
            }
        }

        /// <summary>
        /// Counts a failed attempt on an unclosed session. A sharing violation or a lock
        /// (<see cref="IOException"/>) is retried every 30 s, up to <see cref="MaxResumeAttempts"/>;
        /// anything else - access denied, a line that does not have the shape a session line has -
        /// will not pass by waiting, so the session is given up at once. True when given up:
        /// <see cref="EnsureSession"/> then starts a new session and the old folder stays as it is.
        /// </summary>
        private bool ResumeFailed(string dir)
        {
            _resumeFailures = dir == _resumeDir ? _resumeFailures + 1 : 1;
            bool lasting = !(_lastOpenError is IOException);
            if (lasting || _resumeFailures >= MaxResumeAttempts)
            {
                Report("abandoned", "The unfinished session in " + dir + " cannot be reopened (" +
                    (_lastOpenError?.Message ?? "unknown error") + "); it is left on disk as it is and a new session starts.");
                _resumeDir = null;
                _resumeFailures = 0;
                _openRetryAt = DateTimeOffset.MinValue;
                return true;
            }
            _resumeDir = dir;
            _openRetryAt = _clock.Now + OpenRetryEvery;
            return false;
        }

        /// <summary>Continues an unclosed session. Null (and retried later) when its files cannot be opened.</summary>
        private string Resume(string dir, SessionState state)
        {
            _state = state;
            _sessionDir = dir;
            if (!TryOpenFiles())
            {
                _state = null;
                _sessionDir = null;
                ResumeFailed(dir);
                return null;
            }
            _resumeDir = null;
            _resumeFailures = 0;
            _lastScanAt = LastScanTime(dir);
            WriteSnapshot();
            // MBA-1096: this run's network loggers - the session's last record of them is from the run before
            WriteNetworkLoggersLocked("resumed");
            return state.SessionId;
        }

        /// <summary>
        /// Closes the open session. Its files stay until every sample is confirmed and
        /// <see cref="ClosedSessionKeep"/> has passed (<see cref="DeleteRetiredSessions"/>).
        /// <paramref name="carryLoggers"/>: the loggers go on scanning, so the next session starts with their
        /// state (MBA-1012 6c).
        /// </summary>
        public void CloseSession(string reason, bool carryLoggers = false)
        {
            lock (_lock)
            {
                CloseSessionLocked(reason, carryLoggers);
            }
        }

        private void CloseSessionLocked(string reason, bool carryLoggers)
        {
            if (_state == null) return;
            var closedAt = _clock.Now;
            AppendEventLocked("SessionClosed", new JObject { ["reason"] = reason });
            _state.Closed = true;
            _state.ClosedAt = closedAt.ToString("o", CultureInfo.InvariantCulture);
            WriteSnapshot();
            CloseFiles();
            Libs.Trace.Tracer.Info("[Journal] session {0} closed ({1}) at seq {2}; samples to seq {3}, confirmed to {4}",
                _state.SessionId, reason, _state.LastSeq, _state.LastSampleSeq, _state.ConfirmedUpTo);
            if (carryLoggers)
            {
                _lastClosedId = _state.SessionId;
                _lastClosedEvents = new Dictionary<string, long>(_state.BrowserEvents, StringComparer.Ordinal);
                // MBA-634 (review of #143): so a retry answered from it still carries the reading's correction
                _lastClosedManualReadings = _state.ManualReadings.Values.Select(r => (JObject)r.DeepClone()).ToList();
            }
            _carry = carryLoggers ? _state : null;
            _state = null;
            _sessionDir = null;
            if (carryLoggers)
            {
                // review of #133: the next session opens now, with the loggers, so there is no moment without one -
                // a logger's state read, a scan or a setup written while none was open would be lost or wrong.
                // When it cannot open now, the next record opens it and the carry is written then.
                EnsureSession(reason == "idle" ? "after idle" : "after " + reason);
            }
        }

        /// <summary>
        /// MBA-1012 6c-2: closes the session just resumed when it does not belong to this run's database - the station
        /// was switched since - so its scans stay with the database it began on and the next record starts a session for
        /// this one. A session begun before 6c-2 records no database (review of #135): with this run's known, it is
        /// closed too, so scans of two databases never share one session. True when it closed it. Under _lock.
        /// </summary>
        private bool CloseIfOtherDatabaseLocked(SessionState resumed)
        {
            if (DatabaseTarget == null || _state == null || !ReferenceEquals(_state, resumed)) return false;
            if (string.Equals(resumed.Db, DatabaseTarget, StringComparison.Ordinal)) return false;
            CloseSessionLocked(resumed.Db == null
                ? "database not recorded (begun before 6c-2), now " + DatabaseTarget
                : "database changed to " + DatabaseTarget, carryLoggers: false);
            return true;
        }

        /// <summary>
        /// MBA-1012 6c: the loggers of the session just closed, written at the start of the next one in the order
        /// a logger init writes them - binding, configuration (renumbered from 1), clock (a new epoch with the
        /// offset last measured), certificates - then the browsers' setup, removals and stopped loggers. Each
        /// carries <c>"carried":true</c>. Under _lock, with the new session open.
        /// </summary>
        private void WriteCarryLocked(SessionState from)
        {
            foreach (var logger in from.Loggers.OrderBy(l => l.Ref))
            {
                var bound = logger.ToJson();
                bound["carried"] = true;
                AppendEventLocked("LoggerBound", bound);
            }
            int ver = 0;
            foreach (var current in from.CurrentConfig.OrderBy(c => c.Key))
            {
                if (!from.Configs.TryGetValue(current.Value, out var config)) continue;
                AppendEventLocked("ScanConfig", new JObject
                {
                    ["ver"] = ++ver,
                    ["logger"] = current.Key,
                    ["config"] = config["config"]?.DeepClone(),
                    ["carried"] = true,
                });
            }
            foreach (var clock in from.LastClockOffset.OrderBy(c => c.Key))
            {
                var data = (JObject)clock.Value.DeepClone();
                data["newEpoch"] = true;
                data["carried"] = true;
                // review of #133: a scan read back again (an unacknowledged clear) is still told from a new one
                if (from.LastLoggerTime.TryGetValue(clock.Key, out var lastLogger))
                {
                    data["lastLoggerTime"] = lastLogger.ToString(TimeFormat, CultureInfo.InvariantCulture);
                }
                AppendEventLocked("ClockOffset", data);
            }
            foreach (var certificate in from.Certificates.OrderBy(c => c.Key, StringComparer.OrdinalIgnoreCase))
            {
                AppendEventLocked("CertificateLoaded", new JObject
                {
                    ["sensor"] = certificate.Key,
                    ["certificate"] = certificate.Value?.DeepClone(),
                    ["carried"] = true,
                });
            }
            foreach (var setup in from.Setup.OrderBy(e => e.Key, StringComparer.OrdinalIgnoreCase))
            {
                var data = (JObject)setup.Value.DeepClone();
                data["carried"] = true;
                AppendEventLocked("LoggerSetup", data);
            }
            foreach (var removed in from.RemovedLoggers.OrderBy(r => r, StringComparer.OrdinalIgnoreCase))
            {
                AppendEventLocked("LoggerRemoved", new JObject { ["loggerId"] = removed, ["carried"] = true });
            }
            foreach (var stopped in from.Stopped.OrderBy(r => r))
            {
                AppendEventLocked("ScanStopped", new JObject { ["logger"] = stopped, ["carried"] = true });
            }
        }

        /// <summary>
        /// MBA-1012 6c: closes the open session when no logger has scanned for <see cref="IdleClose"/> (counted
        /// from its last scan, or from when it opened or was resumed). True when it closed it.
        /// </summary>
        public bool CloseIfIdle()
        {
            lock (_lock)
            {
                if (_state == null || _state.Closed) return false;
                // review of #133: a session with no scan (one just opened with carried loggers) is left open - closing
                // it would only open another empty one
                if (_state.LastSampleSeq == 0) return false;
                if (_clock.Now - _lastScanAt < IdleClose) return false;
                CloseSessionLocked("idle", carryLoggers: true);
                return true;
            }
        }

        /// <summary>The last write of a session's samples file, else when its events file was made, else now.</summary>
        private DateTimeOffset LastScanTime(string dir)
        {
            try
            {
                var samples = Path.Combine(dir, SamplesFile);
                if (File.Exists(samples)) return new DateTimeOffset(File.GetLastWriteTimeUtc(samples), TimeSpan.Zero);
                var events = Path.Combine(dir, EventsFile);
                if (File.Exists(events)) return new DateTimeOffset(File.GetCreationTimeUtc(events), TimeSpan.Zero);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] last scan time of {0} not read: {1}", dir, ex.Message);
            }
            return _clock.Now;
        }

        #endregion

        #region Typed records

        /// <summary>
        /// The session's number for a logger, by serial. A new serial, or a known one whose MABA id is
        /// learnt or changes, writes <c>LoggerBound</c>.
        /// </summary>
        public int BindLogger(string serial, string family, string mabaId)
        {
            return BindLogger(serial, family, mabaId, bySerial: false);
        }

        /// <param name="bySerial">MBA-1129: the MABA id is the one bound to the unit by its serial.</param>
        public int BindLogger(string serial, string family, string mabaId, bool bySerial)
        {
            lock (_lock)
            {
                if (_state == null) return -1;
                bySerial = bySerial && !string.IsNullOrEmpty(mabaId);

                var existing = FindLoggerLocked(serial);
                if (existing != null)
                {
                    // review of #181: a session from before MBA-1129 knows the unit by its model only - it takes its full SN
                    var renamed = existing.Serial != serial;
                    if (renamed)
                    {
                        existing.Serial = serial;
                        existing.LegacySn = false;
                    }
                    if (renamed || (!string.IsNullOrEmpty(mabaId) && (mabaId != existing.MabaId || bySerial != existing.BySerial)))
                    {
                        if (!string.IsNullOrEmpty(mabaId)) existing.MabaId = mabaId;
                        if (!string.IsNullOrEmpty(mabaId)) existing.BySerial = bySerial;
                        AppendEventLocked("LoggerBound", existing.ToJson());
                    }
                    return existing.Ref;
                }

                var logger = new LoggerInfo { Ref = _state.Loggers.Count, Serial = serial, Family = family, MabaId = mabaId, BySerial = bySerial };
                _state.Loggers.Add(logger);
                AppendEventLocked("LoggerBound", logger.ToJson());
                return logger.Ref;
            }
        }

        /// <summary>
        /// The session's logger with this SN. Review of #181: a session journaled before MBA-1129 named a Fluke unit by
        /// its model only ("FLUKE,2625A"); the same unit now has its serial in its SN ("FLUKE,2625A_0021337"). When no
        /// logger has the full SN, the one logger of that model named by the model only is taken - never when several
        /// loggers of the model are in the session, and only for a logger bound by an older version (LegacySn): in a
        /// newer session a model-only logger is a unit that reports no serial, another device. Under _lock.
        /// </summary>
        private LoggerInfo FindLoggerLocked(string serial)
        {
            var exact = _state.Loggers.FirstOrDefault(l => l.Serial == serial);
            if (exact != null || serial == null) return exact;

            var model = Maba.VCT.CommServer.BL.HydraDevices.Settings.DeviceUnitSn.ModelOf(serial);
            if (string.Equals(model, serial, StringComparison.Ordinal)) return null;
            var ofModel = _state.Loggers.Where(l => string.Equals(
                Maba.VCT.CommServer.BL.HydraDevices.Settings.DeviceUnitSn.ModelOf(l.Serial), model, StringComparison.Ordinal)).ToList();
            return ofModel.Count == 1 && ofModel[0].Serial == model && ofModel[0].LegacySn ? ofModel[0] : null;
        }

        /// <summary>What became of a browser's event (<see cref="RecordBrowserEvent"/>).</summary>
        public enum BrowserEventResult
        {
            /// <summary>Written now.</summary>
            Saved,
            /// <summary>An event with this id is already in the session: the retry of one that was saved.</summary>
            AlreadySaved,
            /// <summary>No session could be opened (the last one is locked and being retried, or the disk refuses): retry later.</summary>
            NoSession,
            /// <summary>The write failed: retry later.</summary>
            NotWritten,
            /// <summary>
            /// MBA-634 (review of #143): the open session is not the one the event was prepared in - nothing written. A
            /// manual reading is prepared again in the open one, so its certificate is journaled in the same session.
            /// </summary>
            SessionChanged,
        }

        /// <summary>
        /// MBA-1012 PR 5: the event types VCT writes itself. A browser cannot write one of these - they
        /// drive the session's state (configuration, clock, certificates, scan start/stop).
        /// </summary>
        public static readonly ISet<string> VctEventTypes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "SessionStarted", "SessionClosed", "LoggerBound", "ScanConfig", "ClockOffset", "CertificateLoaded",
            "ScanStarted", "ScanStopped", "StoredScansRecovered", "ChannelDisconnected", "ChannelRestored",
            "DataTimeout", "StorageWarning",
            // MBA-1096
            "NetworkLoggers", "NetworkLoggerConnected", "NetworkLoggerDropped", "NetworkLoggerUnreachable",
        };

        /// <summary>
        /// MBA-1096: the network loggers this station dials from the database changed (loaded at startup, at sign-in,
        /// on the refresh timer). Kept for the sessions that open later, and written as <c>NetworkLoggers</c> now when
        /// one is open. A list not newer than the one kept is ignored. Opens no session.
        /// </summary>
        public void RecordNetworkLoggers(Settings.NetworkLoggerList list)
        {
            lock (_lock)
            {
                if (!_network.SetList(list)) return;
                if (_state != null) AppendEventLocked("NetworkLoggers", _network.ToJson(list.Why, includeChange: true));
            }
        }

        /// <summary>
        /// MBA-1096: a network link opened. <paramref name="afterFailures"/>: the failed attempts just before it. Kept
        /// (a session that opens later lists it as connected), and written as <c>NetworkLoggerConnected</c> when a session
        /// is open. Opens no session.
        /// </summary>
        public void RecordNetworkLinkOpened(NetworkLink link, int afterFailures)
        {
            if (link == null) return;
            lock (_lock)
            {
                _network.Opened(link, _clock.Now);
                if (_state == null) return;
                var data = link.ToJson();
                if (afterFailures > 0) data["afterFailures"] = afterFailures;
                AppendEventLocked("NetworkLoggerConnected", data);
            }
        }

        /// <summary>
        /// MBA-1096: a network link closed - it dropped, or VCT closed it (<paramref name="reason"/>). Written as
        /// <c>NetworkLoggerDropped</c> with how long it was open, when a session is open. Opens no session.
        /// </summary>
        public void RecordNetworkLinkClosed(NetworkLink link, string reason)
        {
            if (link == null) return;
            lock (_lock)
            {
                var openedAt = _network.Closed(link);
                if (_state == null) return;
                var data = link.ToJson();
                data["reason"] = reason;
                if (openedAt.HasValue) data["upSeconds"] = (long)Math.Max(0, (_clock.Now - openedAt.Value).TotalSeconds);
                AppendEventLocked("NetworkLoggerDropped", data);
            }
        }

        /// <summary>
        /// MBA-1096: a network link could not be opened. The caller writes it once per run of failures (the first one);
        /// the <c>NetworkLoggerConnected</c> that ends the run says how many there were. Kept until the link opens, so a
        /// session that opens meanwhile lists it (review of #147: at start-up no session is open yet). Opens no session.
        /// </summary>
        public void RecordNetworkLinkUnreachable(NetworkLink link, string error)
        {
            if (link == null) return;
            lock (_lock)
            {
                if (!_network.Unreachable(link, error)) return; // a database logger no longer listed (review of #147, round 3)
                if (_state == null) return;
                var data = link.ToJson();
                data["error"] = error;
                AppendEventLocked("NetworkLoggerUnreachable", data);
            }
        }

        /// <summary>
        /// MBA-1096: writes what this run knows of its network loggers at the start of a session (new or resumed), so the
        /// list loaded and the links opened before it opened are in it. Nothing when nothing is known. Under _lock, with
        /// the session open.
        /// </summary>
        private void WriteNetworkLoggersLocked(string why)
        {
            if (_state == null || _network.IsEmpty) return;
            AppendEventLocked("NetworkLoggers", _network.ToJson(why, includeChange: false));
        }

        /// <summary>
        /// MBA-1012 PR 5: one change the calibrator made in the browser (a logger setup, a removal, a
        /// cycle, a marker ...). <paramref name="eventId"/> is the browser's own id for it, written into
        /// the data, so a retry of an event already saved is answered with its seq instead of being
        /// written again. Opens a session when none is open, as a logger's first record does.
        /// </summary>
        public BrowserEventResult RecordBrowserEvent(string eventId, string type, JObject data, out long seq, out string sessionId)
        {
            return RecordBrowserEvent(eventId, type, data, null, out seq, out sessionId);
        }

        /// <inheritdoc cref="RecordBrowserEvent(string, string, JObject, out long, out string)"/>
        /// <param name="expectedSession">MBA-634: when set, the event is written only in that session (else
        /// <see cref="BrowserEventResult.SessionChanged"/>, nothing written) - checked under the same lock as the write.</param>
        public BrowserEventResult RecordBrowserEvent(string eventId, string type, JObject data, string expectedSession,
            out long seq, out string sessionId)
        {
            seq = 0;
            sessionId = null;
            lock (_lock)
            {
                // review of #133: the retry of an event the session a rule just closed holds (its answer was lost)
                if (_lastClosedEvents != null && _lastClosedEvents.TryGetValue(eventId, out var closedSeq)
                    && (_state == null || !_state.BrowserEvents.ContainsKey(eventId)))
                {
                    seq = closedSeq;
                    sessionId = _lastClosedId;
                    return BrowserEventResult.AlreadySaved;
                }
            }
            if (EnsureSession("browser event") == null) return BrowserEventResult.NoSession;

            lock (_lock)
            {
                if (_state == null) return BrowserEventResult.NoSession;
                sessionId = _state.SessionId;
                long existing;
                if (_state.BrowserEvents.TryGetValue(eventId, out existing))
                {
                    seq = existing;
                    return BrowserEventResult.AlreadySaved;
                }
                if (expectedSession != null && !string.Equals(expectedSession, _state.SessionId, StringComparison.Ordinal))
                {
                    return BrowserEventResult.SessionChanged;
                }

                var copy = (JObject)(data ?? new JObject()).DeepClone();
                copy["eventId"] = eventId;
                seq = AppendEventLocked(type, copy);
                if (seq <= 0) return BrowserEventResult.NotWritten;

                // MBA-1012 6c: a confirmation naming a session that has closed since is kept in that session's folder
                if (string.Equals(type, "SamplesConfirmed", StringComparison.Ordinal)
                    && copy["session"]?.Type == JTokenType.String && copy["upToSeq"]?.Type == JTokenType.Integer
                    && !string.Equals((string)copy["session"], _state.SessionId, StringComparison.Ordinal))
                {
                    ConfirmClosedLocked((string)copy["session"], (long)copy["upToSeq"]);
                }
                // MBA-634 (review of #143): and so is one for a closed session's manual readings
                if (string.Equals(type, "ManualReadingsConfirmed", StringComparison.Ordinal)
                    && copy["session"]?.Type == JTokenType.String && copy["upToSeq"]?.Type == JTokenType.Integer
                    && !string.Equals((string)copy["session"], _state.SessionId, StringComparison.Ordinal))
                {
                    ConfirmClosedLocked((string)copy["session"], (long)copy["upToSeq"], ManualConfirmedField);
                }
                // MBA-1094: and one for a closed session's sensors-table states
                if (string.Equals(type, "SensorTablesConfirmed", StringComparison.Ordinal)
                    && copy["session"]?.Type == JTokenType.String && copy["upToSeq"]?.Type == JTokenType.Integer
                    && !string.Equals((string)copy["session"], _state.SessionId, StringComparison.Ordinal))
                {
                    ConfirmClosedLocked((string)copy["session"], (long)copy["upToSeq"], SensorTablesConfirmedField);
                }
                // MBA-1012 6c (Jira 38973): the last report of the session's devices ends it, and so does deleting the last
                // cycle not sent yet (review of #133); the loggers go on
                if ((string.Equals(type, "ReportSent", StringComparison.Ordinal) || string.Equals(type, "CycleDeleted", StringComparison.Ordinal))
                    && _state.AllCycleDevicesSent)
                {
                    CloseSessionLocked("reports sent", carryLoggers: true);
                }
                return BrowserEventResult.Saved;
            }
        }

        /// <summary>
        /// MBA-1012 PR 5: what the open session holds for the logger with this serial, as it is identified:
        /// its MABA id (LoggerBound; null when the session does not know the logger), a copy of its setup
        /// (null when there is none), and whether it was removed from the session. False when no session is
        /// open. Opens no session.
        /// </summary>
        public bool TryGetLoggerSetup(string serial, out string mabaId, out JObject setup, out bool removed)
        {
            return TryGetLoggerSetup(serial, out mabaId, out setup, out removed, out _);
        }

        /// <inheritdoc cref="TryGetLoggerSetup(string, out string, out JObject, out bool)"/>
        /// <param name="family">The settings family the session bound the logger under (LoggerBound), else null.</param>
        public bool TryGetLoggerSetup(string serial, out string mabaId, out JObject setup, out bool removed, out string family)
        {
            return TryGetLoggerSetup(serial, out mabaId, out setup, out removed, out family, out _, out _);
        }

        /// <inheritdoc cref="TryGetLoggerSetup(string, out string, out JObject, out bool, out string)"/>
        /// <param name="bySerial">MBA-1129: the session tied the MABA id to this unit by its serial.</param>
        /// <param name="familyLoggers">MBA-1129: how many units the session bound under the same family.</param>
        public bool TryGetLoggerSetup(string serial, out string mabaId, out JObject setup, out bool removed, out string family,
                                      out bool bySerial, out int familyLoggers)
        {
            bySerial = false;
            familyLoggers = 0;
            mabaId = null;
            setup = null;
            removed = false;
            family = null;
            lock (_lock)
            {
                if (_state == null) return false;
                var logger = FindLoggerLocked(serial);
                family = logger?.Family;
                mabaId = logger?.MabaId;
                bySerial = logger?.BySerial ?? false;
                var fam = family;
                familyLoggers = fam == null ? 0 : _state.Loggers.Where(l => string.Equals(l.Family, fam, StringComparison.OrdinalIgnoreCase))
                                                                  .Select(l => l.Serial).Distinct(StringComparer.Ordinal).Count();
                if (string.IsNullOrWhiteSpace(mabaId)) return true;
                mabaId = mabaId.Trim();
                removed = _state.RemovedLoggers.Contains(mabaId);
                JObject found;
                if (_state.Setup.TryGetValue(mabaId, out found)) setup = (JObject)found.DeepClone();
                return true;
            }
        }

        /// <summary>MBA-1012 PR 5: the serials the open session bound to a logger's MABA id (LoggerBound).</summary>
        public IList<string> SerialsOf(string mabaId)
        {
            lock (_lock)
            {
                if (_state == null || string.IsNullOrWhiteSpace(mabaId)) return new List<string>();
                return _state.Loggers.Where(l => string.Equals((l.MabaId ?? "").Trim(), mabaId.Trim(), StringComparison.OrdinalIgnoreCase))
                    .Select(l => l.Serial).ToList();
            }
        }

        /// <summary>
        /// MBA-1012 PR 5: the open session's logger setup (<see cref="SessionState.Setup"/>), as copies,
        /// ordered by logger. Empty with a null <paramref name="sessionId"/> when no session is open. Opens
        /// no session.
        /// </summary>
        public IList<JObject> GetSetup(out string sessionId)
        {
            return GetSetup(out sessionId, out _);
        }

        /// <inheritdoc cref="GetSetup(out string)"/>
        /// <param name="hasSetup">Whether a LoggerSetup was ever recorded in the session (<see cref="SessionState.HasSetup"/>).</param>
        public IList<JObject> GetSetup(out string sessionId, out bool hasSetup)
        {
            lock (_lock)
            {
                sessionId = _state?.SessionId;
                hasSetup = _state?.HasSetup ?? false;
                if (_state == null) return new List<JObject>();
                return _state.Setup.OrderBy(s => s.Key, StringComparer.OrdinalIgnoreCase)
                    .Select(s => (JObject)s.Value.DeepClone()).ToList();
            }
        }

        /// <summary>
        /// MBA-1012 PR 4: whether a scan with this logger time is already in the journal - same clock
        /// epoch, logger time not newer than the newest journaled (the check <see cref="RecordScan(int, DateTime?, DateTime?, IList{double?}, IDictionary{int, string})"/> makes).
        /// </summary>
        public bool IsJournaled(int loggerRef, DateTime loggerTime)
        {
            lock (_lock)
            {
                DateTime last;
                return _state != null && _state.LastLoggerTime.TryGetValue(loggerRef, out last) && loggerTime <= last;
            }
        }

        /// <summary>
        /// MBA-1012 PR 4: what the open session says about a logger, without opening a session: whether
        /// the operator stopped its scan (its last scan event is ScanStopped), and the channels last
        /// programmed into it, in order - what its stored scans are read against after a VCT restart.
        /// False when no session is open or the session does not know the logger.
        /// </summary>
        public bool TryGetLoggerState(string serial, out bool scanStopped, out IList<int> programmedChannels)
        {
            scanStopped = false;
            programmedChannels = null;
            lock (_lock)
            {
                var logger = _state == null ? null : FindLoggerLocked(serial);
                if (logger == null) return false;

                scanStopped = _state.Stopped.Contains(logger.Ref);
                int ver;
                JObject config;
                if (_state.CurrentConfig.TryGetValue(logger.Ref, out ver)
                    && _state.Configs.TryGetValue(ver, out config)
                    && config["config"]?["channels"] is JArray channels)
                {
                    programmedChannels = channels.Select(c => (int)c["ch"]).ToList();
                }
                return true;
            }
        }

        /// <summary>
        /// What the BL actually programmed into the logger: channel order, sensor per channel, function,
        /// interval. A configuration identical to the logger's current one keeps its version.
        /// </summary>
        public int RecordScanConfig(int loggerRef, JObject config)
        {
            lock (_lock)
            {
                if (_state == null || loggerRef < 0) return -1;

                int current;
                if (_state.CurrentConfig.TryGetValue(loggerRef, out current)
                    && JToken.DeepEquals(_state.Configs[current]["config"], config))
                {
                    return current;
                }

                int version = _state.Configs.Count + 1;
                var data = new JObject { ["ver"] = version, ["logger"] = loggerRef, ["config"] = config };
                if (AppendEventLocked("ScanConfig", data) < 0) return -1;
                return version;
            }
        }

        /// <summary>
        /// PC clock minus logger clock, measured now: PC time = logger time + offset. With
        /// <paramref name="newEpoch"/> (the logger's clock was just set, at its init) it starts a new
        /// clock epoch: scan times are only comparable within one epoch, because setting the clock
        /// moves it by up to 59 s backwards. A re-measure of an unchanged clock keeps the epoch.
        /// A null offset starts the epoch before the clock could be read (the read may fail); the
        /// offset follows, in the same epoch, once it is measured. Returns the event's seq.
        /// </summary>
        public long RecordClockOffset(int loggerRef, double? pcMinusLoggerSeconds, DateTime measuredAtPc, bool newEpoch = true)
        {
            lock (_lock)
            {
                if (_state == null || loggerRef < 0) return -1;
                var data = new JObject
                {
                    ["logger"] = loggerRef,
                    ["offsetSec"] = pcMinusLoggerSeconds.HasValue ? new JValue(pcMinusLoggerSeconds.Value) : JValue.CreateNull(),
                    ["measuredAtPc"] = measuredAtPc.ToString(TimeFormat, CultureInfo.InvariantCulture),
                    ["newEpoch"] = newEpoch,
                };
                return AppendEventLocked("ClockOffset", data);
            }
        }

        /// <summary>The certificate used to correct a sensor. Written only when it differs from the last one recorded.</summary>
        public void RecordCertificate(string sensor, JToken certificate)
        {
            RecordCertificateIn(sensor, certificate);
        }

        /// <summary>
        /// <see cref="RecordCertificate"/>, saying which session now holds it (MBA-634, review of #143: a manual reading is
        /// written only into that same session). Null when no session is open, or the write failed.
        /// </summary>
        public string RecordCertificateIn(string sensor, JToken certificate)
        {
            lock (_lock)
            {
                if (_state == null || string.IsNullOrEmpty(sensor)) return null;
                JToken last;
                if (_state.Certificates.TryGetValue(sensor, out last) && JToken.DeepEquals(last, certificate))
                {
                    return _state.SessionId;
                }
                return AppendEventLocked("CertificateLoaded", new JObject { ["sensor"] = sensor, ["certificate"] = certificate }) > 0
                    ? _state?.SessionId
                    : null;
            }
        }

        /// <summary>
        /// MBA-634: the certificate the open session holds for <paramref name="sensor"/> (the last CertificateLoaded),
        /// as a copy; null when the session has none for it, or no session is open.
        /// </summary>
        public JToken CertificateOf(string sensor)
        {
            return CertificateOf(sensor, out _);
        }

        /// <summary><see cref="CertificateOf(string)"/>, with the session it was read from (null when none is open).</summary>
        public JToken CertificateOf(string sensor, out string sessionId)
        {
            lock (_lock)
            {
                sessionId = _state?.SessionId;
                if (_state == null || string.IsNullOrEmpty(sensor)) return null;
                return _state.Certificates.TryGetValue(sensor, out var certificate) ? certificate?.DeepClone() : null;
            }
        }

        /// <summary>
        /// MBA-634 (review of #143): an event with this browser id is in the open session already, or in the session a
        /// rule just closed - its retry needs no preparing, only the answer.
        /// </summary>
        public bool HasBrowserEvent(string eventId)
        {
            lock (_lock)
            {
                if (string.IsNullOrEmpty(eventId)) return false;
                return (_state != null && _state.BrowserEvents.ContainsKey(eventId))
                    || (_lastClosedEvents != null && _lastClosedEvents.ContainsKey(eventId));
            }
        }

        /// <summary>
        /// MBA-634: the manual reading the browser event <paramref name="eventId"/> saved, as it stands now in the
        /// open session (a copy) - what VCT answers a retry with. False when the session no longer holds it (an edit
        /// or a delete came after it, or it is from another session).
        /// </summary>
        public bool TryGetManualReadingByEvent(string eventId, out JObject reading)
        {
            reading = null;
            lock (_lock)
            {
                if (string.IsNullOrEmpty(eventId)) return false;
                Func<JObject, bool> isIt = r => string.Equals((string)r["eventId"], eventId, StringComparison.Ordinal);
                // the open session first; then the one a rule just closed, whose retries are answered from it (review of #143)
                var found = _state?.ManualReadings.Values.FirstOrDefault(isIt)
                    ?? (_lastClosedEvents != null && _lastClosedEvents.ContainsKey(eventId)
                        && (_state == null || !_state.BrowserEvents.ContainsKey(eventId))
                        ? _lastClosedManualReadings?.FirstOrDefault(isIt) : null);
                if (found == null) return false;
                reading = (JObject)found.DeepClone();
                return true;
            }
        }

        /// <summary>
        /// MBA-634 (review of #143): the browsers copied a closed session's manual readings to the database up to
        /// <paramref name="upToSeq"/> - kept in that session's <see cref="ConfirmedFile"/> without opening a session for
        /// it (the copy of a closed session often runs when none is open).
        /// </summary>
        public ClosedConfirmResult ConfirmClosedManual(string sessionId, long upToSeq)
        {
            return ConfirmClosedCopy(sessionId, upToSeq, ManualConfirmedField);
        }

        /// <summary>
        /// MBA-1094: <see cref="ConfirmClosedManual"/> for the sensors-table states (SensorTablesConfirmed of a closed session).
        /// </summary>
        public ClosedConfirmResult ConfirmClosedSensorTables(string sessionId, long upToSeq)
        {
            return ConfirmClosedCopy(sessionId, upToSeq, SensorTablesConfirmedField);
        }

        private ClosedConfirmResult ConfirmClosedCopy(string sessionId, long upToSeq, string field)
        {
            lock (_lock)
            {
                if (string.IsNullOrEmpty(sessionId) || (_state != null && string.Equals(_state.SessionId, sessionId, StringComparison.Ordinal))
                    || ClosedSessionDir(sessionId) == null)
                {
                    return ClosedConfirmResult.NotClosed;
                }
                return ConfirmClosedLocked(sessionId, upToSeq, field) ? ClosedConfirmResult.Written : ClosedConfirmResult.Failed;
            }
        }

        /// <summary>MBA-634 (review of #143, round 3): what <see cref="ConfirmClosedManual"/> did.</summary>
        public enum ClosedConfirmResult
        {
            /// <summary>Not a closed session on this station (the open one, or unknown): handled as an ordinary event.</summary>
            NotClosed,
            /// <summary>Recorded in the closed session's folder.</summary>
            Written,
            /// <summary>A closed session, but the file could not be written: send it again later.</summary>
            Failed,
        }

        /// <summary>Any other event (ScanStarted, ScanStopped, LoggerRemoved, browser events ...).</summary>
        public long AppendEvent(string type, JObject data)
        {
            lock (_lock)
            {
                if (_state == null) return -1;
                return AppendEventLocked(type, data ?? new JObject());
            }
        }

        /// <summary>
        /// One scan. <paramref name="raw"/> follows the channel order of the logger's current configVer;
        /// null where there is no reading, with the reason in <paramref name="flags"/> (channel → "D", ...).
        /// <paramref name="loggerTime"/> is the logger's own clock, or null when it has none; then
        /// <paramref name="pcTime"/> is written instead.
        /// Returns false when the scan was not written: no session, no configuration, a scan already in
        /// the journal (same epoch, logger time not newer), or a write failure.
        /// </summary>
        public bool RecordScan(int loggerRef, DateTime? loggerTime, DateTime? pcTime, IList<double?> raw, IDictionary<int, string> flags)
        {
            return RecordScan(loggerRef, loggerTime, pcTime, raw, flags, out _, out _);
        }

        /// <inheritdoc cref="RecordScan(int, DateTime?, DateTime?, IList{double?}, IDictionary{int, string})"/>
        /// <param name="writtenSeq">The scan's seq when it was written, else 0.</param>
        /// <param name="sessionId">The session it was written to, else null.</param>
        public bool RecordScan(int loggerRef, DateTime? loggerTime, DateTime? pcTime, IList<double?> raw, IDictionary<int, string> flags,
            out long writtenSeq, out string sessionId)
        {
            writtenSeq = 0;
            sessionId = null;
            lock (_lock)
            {
                if (_state == null || loggerRef < 0) return false;

                int configVer;
                if (!_state.CurrentConfig.TryGetValue(loggerRef, out configVer)) return false;

                long epoch;
                _state.CurrentEpoch.TryGetValue(loggerRef, out epoch);

                if (loggerTime.HasValue)
                {
                    DateTime last;
                    if (_state.LastLoggerTime.TryGetValue(loggerRef, out last) && loggerTime.Value <= last)
                    {
                        return false;
                    }
                }

                long seq = _state.LastSeq + 1;
                var sb = new StringBuilder(128);
                using (var w = new JsonTextWriter(new StringWriter(sb, CultureInfo.InvariantCulture)) { Formatting = Formatting.None })
                {
                    w.WriteStartArray();
                    w.WriteValue(seq);
                    w.WriteValue(loggerRef);
                    w.WriteValue(epoch);
                    WriteTime(w, loggerTime);
                    WriteTime(w, loggerTime.HasValue ? null : pcTime);
                    w.WriteValue(configVer);
                    w.WriteStartArray();
                    foreach (var v in raw)
                    {
                        if (v.HasValue) w.WriteValue(v.Value); else w.WriteNull();
                    }
                    w.WriteEndArray();
                    w.WriteStartObject();
                    if (flags != null)
                    {
                        foreach (var f in flags.OrderBy(f => f.Key))
                        {
                            w.WritePropertyName(f.Key.ToString(CultureInfo.InvariantCulture));
                            w.WriteValue(f.Value);
                        }
                    }
                    w.WriteEndObject();
                    if (t_heldAt != 0)
                    {
                        // MBA-1012: when this scan was held, just before its plain broadcast (see BackfillScope).
                        w.WriteValue(t_heldAt);
                    }
                    w.WriteEndArray();
                }

                var text = sb.ToString();
                var line = JournalLine.SealArray(text.Substring(0, text.Length - 1));
                if (!WriteLine(true, line))
                {
                    return false;
                }

                _state.LastSeq = seq;
                _state.LastSampleSeq = seq;
                _lastScanAt = _clock.Now;
                if (loggerTime.HasValue)
                {
                    _state.LastLoggerTime[loggerRef] = loggerTime.Value;
                }
                CheckSpace();
                writtenSeq = seq;
                sessionId = _state.SessionId;
                RaiseAppended(seq, true, line);
                return true;
            }
        }

        #endregion

        #region Reading (for the feed and for tests)

        /// <summary>
        /// Every verified line of the open session with seq greater than <paramref name="afterSeq"/>, in
        /// seq order, up to the last seq written when the call began. The cap keeps the result gap-free:
        /// events and samples are two files read one after the other while VCT appends, so without it a
        /// sample written after the events file was read could come back without the event before it,
        /// and a cursor moved past that sample would skip the event for good.
        /// </summary>
        public IList<string> ReadSince(long afterSeq)
        {
            return ReadSince(afterSeq, out _, out _);
        }

        /// <inheritdoc cref="ReadSince(long)"/>
        /// <param name="upToSeq">The cap: everything up to it is in the result. 0 with no open session.</param>
        /// <param name="sessionId">The session read, or null.</param>
        public IList<string> ReadSince(long afterSeq, out long upToSeq, out string sessionId)
        {
            string dir;
            lock (_lock)
            {
                dir = _sessionDir;
                upToSeq = _state?.LastSeq ?? 0;
                sessionId = _state?.SessionId;
            }
            if (dir == null) return new List<string>();
            long cap = upToSeq;

            var lines = new List<KeyValuePair<long, string>>();
            foreach (var file in new[] { EventsFile, SamplesFile })
            {
                foreach (var line in ReadVerifiedLines(Path.Combine(dir, file), out _))
                {
                    long seq = SeqOf(line.Value);
                    if (seq > afterSeq && seq <= cap)
                    {
                        lines.Add(new KeyValuePair<long, string>(seq, line.Key));
                    }
                }
            }
            return lines.OrderBy(l => l.Key).Select(l => l.Value).ToList();
        }

        /// <summary>
        /// MBA-1012 5d: the open session's events of the given types with seq greater than
        /// <paramref name="afterSeq"/>, oldest first, read from the events file only - no readings. At
        /// most <paramref name="limit"/> events and about <paramref name="maxChars"/> characters of them
        /// (always at least one); <paramref name="more"/> says whether more follow, from
        /// <paramref name="lastSeq"/> (the last seq returned, or <paramref name="afterSeq"/> when none
        /// were). Capped at the last seq written when the call began, as <see cref="ReadSince(long)"/>.
        /// </summary>
        /// <param name="types">The event types wanted (exact names), or null for every type.</param>
        public IList<JObject> ReadEvents(long afterSeq, ICollection<string> types, int limit, int maxChars,
            out string sessionId, out bool more, out long lastSeq)
        {
            string dir;
            long cap;
            lock (_lock)
            {
                dir = _sessionDir;
                cap = _state?.LastSeq ?? 0;
                sessionId = _state?.SessionId;
            }
            return ReadEventsIn(dir, cap, afterSeq, types, limit, maxChars, out more, out lastSeq);
        }

        /// <summary>
        /// MBA-634 (review of #143): <see cref="ReadEvents"/> for a closed session still on disk, so the page can copy
        /// the manual readings of a session that closed before they were all in the database. Null when
        /// <paramref name="sessionId"/> is not a closed session here.
        /// </summary>
        public IList<JObject> ReadClosedEvents(string sessionId, long afterSeq, ICollection<string> types, int limit, int maxChars,
            out bool more, out long lastSeq)
        {
            more = false;
            lastSeq = afterSeq;
            var dir = ClosedSessionDir(sessionId);
            if (dir == null) return null;
            return ReadEventsIn(dir, long.MaxValue, afterSeq, types, limit, maxChars, out more, out lastSeq);
        }

        private IList<JObject> ReadEventsIn(string dir, long cap, long afterSeq, ICollection<string> types, int limit, int maxChars,
            out bool more, out long lastSeq)
        {
            more = false;
            lastSeq = afterSeq;
            var result = new List<JObject>();
            if (dir == null) return result;

            int chars = 0;
            foreach (var line in ReadVerifiedLines(Path.Combine(dir, EventsFile), out _))
            {
                // Parsed once; the seq comes from the parsed line (SeqOf would parse an event line again).
                if (!(ParseLine(line.Value) is JObject evt)) continue;
                long seq = (long)evt["seq"];
                if (seq <= afterSeq || seq > cap) continue;
                if (types != null && !types.Contains((string)evt["type"] ?? string.Empty)) continue;
                if (result.Count >= limit || (result.Count > 0 && chars + line.Value.Length > maxChars))
                {
                    more = true;
                    break;
                }
                result.Add(evt);
                chars += line.Value.Length;
                lastSeq = seq;
            }
            return result;
        }

        /// <summary>
        /// MBA-1012 6a: the open session's sample rows with seq greater than <paramref name="afterSeq"/>, oldest
        /// first, read from the samples file only (checksum removed, as <see cref="ParseLine"/> gives them). At
        /// most <paramref name="limit"/> rows and about <paramref name="maxChars"/> characters of them (always at
        /// least one); <paramref name="more"/> says whether more follow, from <paramref name="lastSeq"/> (the last
        /// seq returned, or <paramref name="afterSeq"/> when none were). Capped at the last seq written when the
        /// call began, as <see cref="ReadSince(long)"/>.
        /// <para>
        /// Review of #131: a long session is copied a page at a time, so the file is never read whole. Reading
        /// stops as soon as the page is full, and the byte offset after the last row served is kept, so the
        /// next page (afterSeq at or past it) starts there instead of at the top of the file.
        /// </para>
        /// </summary>
        public IList<JArray> ReadSamples(long afterSeq, int limit, int maxChars,
            out string sessionId, out bool more, out long lastSeq)
        {
            return ReadSamples(afterSeq, limit, maxChars, out sessionId, out more, out lastSeq, out _);
        }

        /// <inheritdoc cref="ReadSamples(long, int, int, out string, out bool, out long)"/>
        /// <param name="damaged">Lines read that failed their checksum or did not parse - passed over, counted so the
        /// copy can say so (review of #131).</param>
        public IList<JArray> ReadSamples(long afterSeq, int limit, int maxChars,
            out string sessionId, out bool more, out long lastSeq, out int damaged)
        {
            string dir;
            long cap;
            lock (_lock)
            {
                dir = _sessionDir;
                cap = _state?.LastSeq ?? 0;
                sessionId = _state?.SessionId;
            }
            return ReadSamplesIn(dir, cap, afterSeq, limit, maxChars, out more, out lastSeq, out damaged);
        }

        /// <summary>
        /// MBA-1012 6c: <see cref="ReadSamples(long, int, int, out string, out bool, out long, out int)"/> for a closed
        /// session still on disk. Empty when <paramref name="sessionId"/> is not one.
        /// </summary>
        public IList<JArray> ReadClosedSessionSamples(string sessionId, long afterSeq, int limit, int maxChars,
            out bool more, out long lastSeq, out int damaged)
        {
            var dir = ClosedSessionDir(sessionId);
            if (dir == null)
            {
                more = false;
                lastSeq = afterSeq;
                damaged = 0;
                return new List<JArray>();
            }
            return ReadSamplesIn(dir, long.MaxValue, afterSeq, limit, maxChars, out more, out lastSeq, out damaged);
        }

        private IList<JArray> ReadSamplesIn(string dir, long cap, long afterSeq, int limit, int maxChars,
            out bool more, out long lastSeq, out int damaged)
        {
            damaged = 0;
            more = false;
            lastSeq = afterSeq;
            var result = new List<JArray>();
            if (dir == null) return result;
            var path = Path.Combine(dir, SamplesFile);
            if (!File.Exists(path)) return result;

            long offset = 0;
            lock (_samplesCursorLock)
            {
                // the furthest resume point at or before afterSeq (review of #131: several readers, several points)
                long best = -1;
                foreach (var cursor in _samplesCursors)
                {
                    if (string.Equals(cursor.Dir, dir, StringComparison.OrdinalIgnoreCase) && cursor.Seq <= afterSeq && cursor.Seq > best)
                    {
                        best = cursor.Seq;
                        offset = cursor.Offset;
                    }
                }
            }

            long cursorSeq = -1, cursorOffset = 0;
            int chars = 0, pendingDamaged = 0;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                if (offset > fs.Length) offset = 0; // the file was replaced or cut: read it from the top
                fs.Seek(offset, SeekOrigin.Begin);
                var pending = new List<byte>(64 * 1024);
                var chunk = new byte[64 * 1024];
                long pendingStart = offset; // file offset of pending[0]
                bool done = false;
                while (!done)
                {
                    int n = fs.Read(chunk, 0, chunk.Length);
                    if (n == 0) break; // an unterminated tail is a write still under way: left for the next page
                    pending.AddRange(new ArraySegment<byte>(chunk, 0, n));
                    int start = 0;
                    while (true)
                    {
                        int nl = pending.IndexOf((byte)'\n', start);
                        if (nl < 0) break;
                        var line = Encoding.UTF8.GetString(pending.GetRange(start, nl - start).ToArray()).TrimEnd('\r');
                        long after = pendingStart + nl + 1;
                        start = nl + 1;
                        var verified = JournalLine.Verify(line);
                        if (verified == null)
                        {
                            if (line.Length > 0)
                            {
                                // counted once the read is past afterSeq (review of #131): one before it was counted by
                                // an earlier page; held until the next good line says which side it is on
                                pendingDamaged++;
                                Libs.Trace.Tracer.Info("[Journal] Skipping a damaged line in {0} at byte {1}", path, after - Encoding.UTF8.GetByteCount(line) - 1);
                            }
                            continue;
                        }
                        long seq = SeqOf(verified);
                        if (seq <= afterSeq)
                        {
                            pendingDamaged = 0;
                            cursorSeq = seq;
                            cursorOffset = after;
                            continue;
                        }
                        damaged += pendingDamaged;
                        pendingDamaged = 0;
                        if (seq > cap)
                        {
                            // rows written after the call began follow (review of #131): more to read
                            more = result.Count > 0;
                            done = true;
                            break;
                        }
                        if (result.Count >= limit || (result.Count > 0 && chars + verified.Length > maxChars))
                        {
                            more = true;
                            done = true;
                            break;
                        }
                        if (ParseLine(verified) is JArray row)
                        {
                            result.Add(row);
                            chars += verified.Length;
                        }
                        else
                        {
                            damaged++;
                        }
                        lastSeq = seq;
                        cursorSeq = seq;
                        cursorOffset = after;
                    }
                    pending.RemoveRange(0, start);
                    pendingStart += start;
                }
            }
            // damaged lines after the last good one: past afterSeq unless the page ended before them
            if (!more) damaged += pendingDamaged;

            if (cursorSeq >= 0)
            {
                lock (_samplesCursorLock)
                {
                    _samplesCursors.RemoveAll(c => !string.Equals(c.Dir, dir, StringComparison.OrdinalIgnoreCase) || c.Seq == cursorSeq);
                    _samplesCursors.Add(new SamplesCursor { Dir = dir, Seq = cursorSeq, Offset = cursorOffset });
                    if (_samplesCursors.Count > MaxSamplesCursors) _samplesCursors.RemoveAt(0);
                }
            }
            return result;
        }

        /// <summary>Where a ReadSamples stopped: the byte offset just after the row with seq <c>Seq</c>.</summary>
        private sealed class SamplesCursor
        {
            public string Dir;
            public long Seq;
            public long Offset;
        }

        /// <summary>Resume points kept: the readers paging at once (tabs, the feed warming its history).</summary>
        private const int MaxSamplesCursors = 4;
        private readonly object _samplesCursorLock = new object();
        private readonly List<SamplesCursor> _samplesCursors = new List<SamplesCursor>();

        #endregion

        #region Writing

        private long AppendEventLocked(string type, JObject data)
        {
            long seq = _state.LastSeq + 1;
            var stamp = _clock.Now.ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz", CultureInfo.InvariantCulture);
            var body = new JObject
            {
                ["seq"] = seq,
                ["pc"] = stamp,
                ["type"] = type,
                ["data"] = data,
            }.ToString(Formatting.None);
            var line = JournalLine.SealObject(body.Substring(0, body.Length - 1));

            if (!WriteLine(false, line))
            {
                return -1;
            }

            _state.LastSeq = seq;
            _state.Apply(seq, type, data);
            WriteSnapshot();
            CheckSpace();
            RaiseAppended(seq, false, line);
            return seq;
        }

        private bool WriteLine(bool sample, string line)
        {
            try
            {
                if (_samples == null || _events == null)
                {
                    // A previous failure closed them; try again (the disk may have been freed).
                    OpenFiles();
                }

                var stream = sample ? _samples : _events;
                var bytes = Encoding.UTF8.GetBytes(line + "\n");
                stream.Write(bytes, 0, bytes.Length);
                stream.Flush(true);
                return true;
            }
            catch (Exception ex)
            {
                Report("write", "A reading could not be saved on the station: " + ex.Message);
                // A half-written line is cut off at the next open; reopening also resets the stream.
                CloseFiles();
                return false;
            }
        }

        [ThreadStatic] private static long t_heldAt;
        private static long s_lastStamp;

        /// <summary>
        /// MBA-1012: a moment on one clock shared by the plain broadcast and the feed - UTC ticks, made
        /// strictly increasing. A held scan is stamped when it is broadcast; a subscription when it is
        /// made. Ticks, not a counter, so a stamp written to the journal still orders against the
        /// subscriptions of a later VCT run.
        /// </summary>
        public static long HoldStamp()
        {
            while (true)
            {
                long last = Interlocked.Read(ref s_lastStamp);
                long next = Math.Max(DateTime.UtcNow.Ticks, last + 1);
                if (Interlocked.CompareExchange(ref s_lastStamp, next, last) == last) return next;
            }
        }

        /// <summary>
        /// MBA-1012: scans recorded on this thread until disposed were held and broadcast at
        /// <paramref name="heldAt"/>: the row keeps the stamp (a 9th element) and the announcement
        /// carries it (<see cref="JournalAppendedEventArgs.HeldAt"/>). Per thread, so another logger
        /// writing at the same time is not marked. 0 marks nothing.
        /// </summary>
        internal static IDisposable BackfillScope(long heldAt)
        {
            return new Backfill(heldAt);
        }

        private sealed class Backfill : IDisposable
        {
            private readonly long _previous;
            public Backfill(long heldAt) { _previous = t_heldAt; t_heldAt = heldAt; }
            public void Dispose() { t_heldAt = _previous; }
        }

        private void RaiseAppended(long seq, bool isSample, string line)
        {
            var handler = Appended;
            if (handler == null) return;
            try
            {
                handler(this, new JournalAppendedEventArgs(_state.SessionId, seq, isSample, line, isSample ? t_heldAt : 0));
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] Appended handler failed: {0}", ex.Message);
            }
        }

        private static void WriteTime(JsonTextWriter w, DateTime? time)
        {
            if (time.HasValue) w.WriteValue(time.Value.ToString(TimeFormat, CultureInfo.InvariantCulture));
            else w.WriteNull();
        }

        /// <summary>
        /// <see cref="OpenFiles"/> that reports instead of throwing: it runs on the measurement path
        /// (the first scan starts a session), which a journal problem must never stop.
        /// </summary>
        private bool TryOpenFiles()
        {
            try
            {
                OpenFiles();
                return true;
            }
            catch (Exception ex)
            {
                _lastOpenError = ex;
                CloseFiles();
                Report("write", "Cannot open the session files in " + _sessionDir + ": " + ex.Message);
                return false;
            }
        }

        private void OpenFiles()
        {
            CloseFiles();
            var samplesPath = Path.Combine(_sessionDir, SamplesFile);
            var eventsPath = Path.Combine(_sessionDir, EventsFile);
            // A write that failed half way left an unterminated line; the next line must not be glued to it.
            ReadVerifiedLines(samplesPath, out _, truncate: true);
            ReadVerifiedLines(eventsPath, out _, truncate: true);
            _samples = OpenAppend(samplesPath);
            _events = OpenAppend(eventsPath);
        }

        private static FileStream OpenAppend(string path)
        {
            // FileShare.Read: the station's web app reads the journal for upload while VCT writes it.
            return new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read, 4096, FileOptions.None);
        }

        private void CloseFiles()
        {
            _samples?.Dispose();
            _events?.Dispose();
            _samples = null;
            _events = null;
        }

        private void WriteSnapshot()
        {
            if (_state == null || _sessionDir == null) return;
            WriteSnapshotTo(_state, _sessionDir);
        }

        private static void WriteSnapshotTo(SessionState state, string dir)
        {
            var path = Path.Combine(dir, SnapshotFile);
            var temp = path + ".tmp";
            try
            {
                var bytes = Encoding.UTF8.GetBytes(state.ToSnapshot().ToString(Formatting.Indented));
                using (var fs = new FileStream(temp, FileMode.Create, FileAccess.Write, FileShare.None))
                {
                    fs.Write(bytes, 0, bytes.Length);
                    fs.Flush(true);
                }
                if (File.Exists(path))
                {
                    File.Replace(temp, path, null);
                }
                else
                {
                    File.Move(temp, path);
                }
            }
            catch (Exception ex)
            {
                // The snapshot is a convenience: events.jsonl is the source and rebuilds it.
                Libs.Trace.Tracer.Info("[Journal] session.json not written: {0}", ex.Message);
            }
        }

        #endregion

        #region Closed sessions (MBA-1012 6c)

        /// <summary>The folder of <paramref name="sessionId"/> when it is a closed session on disk, else null.</summary>
        private string ClosedSessionDir(string sessionId)
        {
            if (string.IsNullOrWhiteSpace(sessionId) || sessionId.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0
                || sessionId.Contains("..")) return null;
            var dir = Path.Combine(Root, sessionId);
            lock (_lock)
            {
                if (_sessionDir != null && string.Equals(Path.GetFullPath(_sessionDir), Path.GetFullPath(dir), StringComparison.OrdinalIgnoreCase)) return null;
            }
            return ClosedSnapshot(dir) != null ? dir : null;
        }

        /// <summary>Folder → length of its events file when it was last found not closed, so it is not read again until it grows.</summary>
        private readonly Dictionary<string, long> _notClosed = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// The snapshot of a closed session folder, or null when the folder is not a closed session. Review of #133: the
        /// snapshot is only a convenience - a write that failed at close, or a crash between the close's two writes,
        /// leaves it saying open or without closedAt - so a snapshot that is not a complete closed one is rebuilt from
        /// events.jsonl (and written again). Never for the open session.
        /// </summary>
        private JObject ClosedSnapshot(string dir)
        {
            var snapshot = ReadJson(Path.Combine(dir, SnapshotFile));
            if (snapshot != null && string.Equals((string)snapshot["state"], "closed", StringComparison.Ordinal)
                && snapshot["closedAt"]?.Type == JTokenType.String && snapshot["lastSampleSeq"] != null)
            {
                return snapshot;
            }
            var events = Path.Combine(dir, EventsFile);
            long length;
            try { length = File.Exists(events) ? new FileInfo(events).Length : -1; } catch { length = -1; }
            if (length < 0) return null;
            lock (_lock)
            {
                if (_sessionDir != null && string.Equals(Path.GetFullPath(_sessionDir), Path.GetFullPath(dir), StringComparison.OrdinalIgnoreCase)) return null;
                if (_notClosed.TryGetValue(dir, out var known) && known == length) return null;
            }
            SessionState state;
            try
            {
                state = Recover(dir);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] {0} not read to repair its snapshot: {1}", dir, ex.Message);
                return null;
            }
            if (state == null || !state.Closed)
            {
                lock (_lock) { _notClosed[dir] = length; }
                return null;
            }
            WriteSnapshotTo(state, dir);
            Libs.Trace.Tracer.Info("[Journal] session {0}: snapshot rebuilt from its events (closed {1})", state.SessionId, state.ClosedAt);
            return state.ToSnapshot();
        }

        private static JObject ReadJson(string path)
        {
            try
            {
                if (!File.Exists(path)) return null;
                // times stay text (closedAt is compared as written, never turned into a local Date)
                using (var reader = new JsonTextReader(new StringReader(File.ReadAllText(path, Encoding.UTF8))) { DateParseHandling = DateParseHandling.None })
                {
                    return JObject.Load(reader);
                }
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] {0} not read: {1}", path, ex.Message);
                return null;
            }
        }

        /// <param name="confirmedFile">The session's <see cref="ConfirmedFile"/>, read once by the caller (review of #143), or null.</param>
        private static long ConfirmedIn(JObject confirmedFile, JObject snapshot, string snapshotField, string fileField)
        {
            long confirmed = (long?)snapshot?[snapshotField] ?? 0;
            return Math.Max(confirmed, (long?)confirmedFile?[fileField] ?? 0);
        }

        /// <summary>
        /// MBA-1012 6c: the closed sessions still on disk, oldest first: <c>{session, closedAt, closeReason,
        /// lastSampleSeq, confirmedUpTo, db}</c> (db: PROD / STAGE, null for a session begun before 6c-2). A session closed before 6c has no lastSampleSeq; its lastSeq stands in.
        /// </summary>
        public IList<JObject> ListClosedSessions()
        {
            var result = new List<JObject>();
            string open;
            lock (_lock) { open = _sessionDir == null ? null : Path.GetFullPath(_sessionDir); }
            if (!Directory.Exists(Root)) return result;
            foreach (var dir in Directory.GetDirectories(Root).OrderBy(d => Path.GetFileName(d), StringComparer.Ordinal))
            {
                if (open != null && string.Equals(Path.GetFullPath(dir), open, StringComparison.OrdinalIgnoreCase)) continue;
                var snapshot = ClosedSnapshot(dir);
                if (snapshot == null) continue;
                // read once (review of #143): both copies' confirmations come from the same contents
                var confirmedFile = ReadJson(Path.Combine(dir, ConfirmedFile));
                result.Add(new JObject
                {
                    ["session"] = Path.GetFileName(dir),
                    ["closedAt"] = snapshot["closedAt"],
                    ["closeReason"] = snapshot["closeReason"],
                    ["db"] = snapshot["db"],
                    ["lastSampleSeq"] = (long?)snapshot["lastSampleSeq"] ?? (long?)snapshot["lastSeq"] ?? 0,
                    ["confirmedUpTo"] = ConfirmedIn(confirmedFile, snapshot, "confirmedUpTo", SamplesConfirmedField),
                    // MBA-634: manual readings copy separately; 0 / 0 for a session from before
                    ["lastManualSeq"] = (long?)snapshot["lastManualSeq"] ?? 0,
                    ["manualConfirmedUpTo"] = ConfirmedIn(confirmedFile, snapshot, "manualConfirmedUpTo", ManualConfirmedField),
                    // MBA-1094: sensors-table states deliver separately; 0 / 0 for a session from before
                    ["lastSensorTableSeq"] = (long?)snapshot["lastSensorTableSeq"] ?? 0,
                    ["sensorTablesConfirmedUpTo"] = ConfirmedIn(confirmedFile, snapshot, "sensorTablesConfirmedUpTo", SensorTablesConfirmedField),
                });
            }
            return result;
        }

        /// <summary>MBA-1012 6c-2: the database a session (open, or closed on disk) began on, else null.</summary>
        public string DatabaseOf(string sessionId)
        {
            lock (_lock)
            {
                if (_state != null && string.Equals(_state.SessionId, sessionId, StringComparison.Ordinal)) return _state.Db;
            }
            var dir = ClosedSessionDir(sessionId);
            if (dir == null) return null;
            var snapshot = ClosedSnapshot(dir);
            return snapshot?["db"]?.Type == JTokenType.String ? (string)snapshot["db"] : null;
        }

        /// <summary>MBA-1012 6c: every verified event line of a closed session, for a builder of its samples. Null when it is not one.</summary>
        public IList<string> ReadClosedSessionEvents(string sessionId)
        {
            var dir = ClosedSessionDir(sessionId);
            if (dir == null) return null;
            return ReadVerifiedLines(Path.Combine(dir, EventsFile), out _).Select(l => l.Key).ToList();
        }

        /// <summary>
        /// MBA-1012 6c: the browsers copied <paramref name="sessionId"/>'s samples up to <paramref name="upToSeq"/>.
        /// The open session keeps it in its state (and snapshot); a closed one in <see cref="ConfirmedFile"/>, never
        /// lowered. False when the session is neither.
        /// </summary>
        public bool ConfirmSamples(string sessionId, long upToSeq)
        {
            lock (_lock)
            {
                if (_state != null && string.Equals(_state.SessionId, sessionId, StringComparison.Ordinal))
                {
                    if (upToSeq > _state.ConfirmedUpTo)
                    {
                        _state.ConfirmedUpTo = upToSeq;
                        WriteSnapshot();
                    }
                    return true;
                }
                return ConfirmClosedLocked(sessionId, upToSeq);
            }
        }

        /// <summary>The field of <see cref="ConfirmedFile"/> that says how far a closed session's samples are copied.</summary>
        internal const string SamplesConfirmedField = "upToSeq";
        /// <summary>MBA-634: the field that says how far a closed session's manual readings are copied.</summary>
        internal const string ManualConfirmedField = "manualUpToSeq";
        /// <summary>MBA-1094: the field that says how far a closed session's sensors-table states are delivered.</summary>
        internal const string SensorTablesConfirmedField = "sensorTablesUpToSeq";

        /// <param name="field">Which copy it records: <see cref="SamplesConfirmedField"/>, <see cref="ManualConfirmedField"/> or
        /// <see cref="SensorTablesConfirmedField"/>. The others are kept as they are.</param>
        private bool ConfirmClosedLocked(string sessionId, long upToSeq, string field = SamplesConfirmedField)
        {
            var dir = ClosedSessionDir(sessionId);
            if (dir == null) return false;
            var path = Path.Combine(dir, ConfirmedFile);
            var current = ReadJson(path);
            if (((long?)current?[field] ?? 0) >= upToSeq) return true;
            var updated = current != null ? (JObject)current.DeepClone() : new JObject();
            updated[field] = upToSeq;
            updated["at"] = _clock.Now.ToString("o", CultureInfo.InvariantCulture);
            var temp = path + ".tmp";
            try
            {
                File.WriteAllText(temp, updated.ToString(), Encoding.UTF8);
                if (File.Exists(path)) File.Replace(temp, path, null); else File.Move(temp, path);
                return true;
            }
            catch (Exception ex)
            {
                Report("write", "Cannot record the copy of session " + sessionId + ": " + ex.Message);
                return false;
            }
        }

        /// <summary>
        /// MBA-1012 6c (Jira 38973, criterion 9): deletes each closed session whose samples are all confirmed and which
        /// closed at least <see cref="ClosedSessionKeep"/> ago. A session whose snapshot cannot be read, or that has no
        /// close time, is kept. Returns the sessions deleted.
        /// </summary>
        public IList<string> DeleteRetiredSessions()
        {
            var deleted = new List<string>();
            foreach (var session in ListClosedSessions())
            {
                if (session["closedAt"]?.Type != JTokenType.String
                    || !DateTimeOffset.TryParse((string)session["closedAt"], CultureInfo.InvariantCulture, DateTimeStyles.None, out var closedAt))
                {
                    continue;
                }
                if ((long)session["confirmedUpTo"] < (long)session["lastSampleSeq"]) continue;
                // MBA-634: nor while its manual readings are not all in the database (they exist only here and there)
                if ((long)session["manualConfirmedUpTo"] < (long)session["lastManualSeq"]) continue;
                // MBA-1094: nor while its sensors-table states are not all delivered (typed rows live only here until then)
                if ((long)session["sensorTablesConfirmedUpTo"] < (long)session["lastSensorTableSeq"]) continue;
                if (_clock.Now - closedAt < ClosedSessionKeep) continue;
                var id = (string)session["session"];
                var dir = ClosedSessionDir(id);
                if (dir == null) continue;
                try
                {
                    Directory.Delete(dir, true);
                    lock (_samplesCursorLock)
                    {
                        _samplesCursors.RemoveAll(c => string.Equals(c.Dir, dir, StringComparison.OrdinalIgnoreCase));
                    }
                    deleted.Add(id);
                    Libs.Trace.Tracer.Info("[Journal] session {0} deleted: closed {1}, every sample confirmed", id, closedAt);
                }
                catch (Exception ex)
                {
                    Report("delete", "Cannot delete the copied session " + id + ": " + ex.Message);
                }
            }
            return deleted;
        }

        #endregion

        #region Recovery

        /// <summary>Rebuilds a session's state from its files, cutting off a torn last line. Null when the folder is no session.</summary>
        internal SessionState Recover(string dir)
        {
            var eventsPath = Path.Combine(dir, EventsFile);
            if (!File.Exists(eventsPath))
            {
                return null;
            }

            var state = new SessionState { SessionId = Path.GetFileName(dir) };

            foreach (var line in ReadVerifiedLines(eventsPath, out var eventsGoodLength, truncate: true))
            {
                var obj = (JObject)ParseLine(line.Value);
                long seq = (long)obj["seq"];
                state.Apply(seq, (string)obj["type"], (JObject)obj["data"]);
                state.LastSeq = Math.Max(state.LastSeq, seq);
                if (string.Equals((string)obj["type"], "SessionClosed", StringComparison.Ordinal) && obj["pc"]?.Type == JTokenType.String)
                {
                    state.ClosedAt = (string)obj["pc"];
                }
            }

            foreach (var line in ReadVerifiedLines(Path.Combine(dir, SamplesFile), out var samplesGoodLength, truncate: true))
            {
                var arr = (JArray)ParseLine(line.Value);
                long seq = (long)arr[0];
                int loggerRef = (int)arr[1];
                long epoch = (long)arr[2];
                state.LastSeq = Math.Max(state.LastSeq, seq);
                state.LastSampleSeq = Math.Max(state.LastSampleSeq, seq);
                // Epoch 0 = scans written before any ClockOffset for that logger.
                state.CurrentEpoch.TryGetValue(loggerRef, out long currentEpoch);
                if (arr[3].Type == JTokenType.String && currentEpoch == epoch)
                {
                    state.LastLoggerTime[loggerRef] = DateTime.ParseExact((string)arr[3], TimeFormat, CultureInfo.InvariantCulture);
                }
            }

            return state.SessionId == null ? null : state;
        }

        /// <summary>
        /// The lines of a journal file whose checksum holds, as (line, text without checksum). A bad
        /// line in the middle is skipped and logged. With <paramref name="truncate"/>, a bad or
        /// unterminated tail - what a power loss leaves - is cut off so the next append starts clean.
        /// </summary>
        internal static IEnumerable<KeyValuePair<string, string>> ReadVerifiedLines(string path, out long goodLength, bool truncate = false)
        {
            var result = new List<KeyValuePair<string, string>>();
            goodLength = 0;
            if (!File.Exists(path)) return result;

            byte[] bytes;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                bytes = new byte[fs.Length];
                int read = 0;
                while (read < bytes.Length)
                {
                    int n = fs.Read(bytes, read, bytes.Length - read);
                    if (n == 0) break;
                    read += n;
                }
            }

            int start = 0;
            long lastGoodEnd = 0;
            while (start < bytes.Length)
            {
                int nl = Array.IndexOf(bytes, (byte)'\n', start);
                if (nl < 0)
                {
                    // An unterminated tail: the write was cut off.
                    break;
                }
                var line = Encoding.UTF8.GetString(bytes, start, nl - start).TrimEnd('\r');
                var verified = JournalLine.Verify(line);
                if (verified != null)
                {
                    result.Add(new KeyValuePair<string, string>(line, verified));
                    lastGoodEnd = nl + 1;
                }
                else if (line.Length > 0)
                {
                    Libs.Trace.Tracer.Info("[Journal] Skipping a damaged line in {0} at byte {1}", path, start);
                }
                start = nl + 1;
            }

            goodLength = lastGoodEnd;
            if (truncate && lastGoodEnd < bytes.Length)
            {
                Libs.Trace.Tracer.Info("[Journal] Cutting {0} byte(s) torn off the end of {1}", bytes.Length - lastGoodEnd, path);
                using (var fs = new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.Read))
                {
                    fs.SetLength(lastGoodEnd);
                    fs.Flush(true);
                }
            }
            return result;
        }

        private static long SeqOf(string verified)
        {
            if (verified[0] == '[')
            {
                int comma = verified.IndexOf(',');
                return long.Parse(verified.Substring(1, comma - 1), CultureInfo.InvariantCulture);
            }
            return (long)ParseLine(verified)["seq"];
        }

        /// <summary>
        /// Parses a verified line keeping times as the strings written. Newtonsoft's default turns
        /// "2026-12-08T09:14:00" into a Date token, which then neither compares as text nor round-trips.
        /// </summary>
        internal static JToken ParseLine(string verified)
        {
            using (var reader = new JsonTextReader(new StringReader(verified)) { DateParseHandling = DateParseHandling.None })
            {
                return JToken.ReadFrom(reader);
            }
        }

        #endregion

        #region Storage checks

        private bool PrepareRoot()
        {
            try
            {
                // Default ProgramData permissions let any user create folders; a junction planted as
                // the session folder or its parent (MABA) would redirect what the service writes.
                // Checked before creating anything, so nothing is created through a link.
                var parent = Path.GetDirectoryName(Path.GetFullPath(Root));
                foreach (var dir in new[] { parent, Root })
                {
                    if (dir != null && Directory.Exists(dir) && (File.GetAttributes(dir) & FileAttributes.ReparsePoint) != 0)
                    {
                        Report("write", "The session folder " + dir + " is a link, not a folder. Readings are not being saved on the station.");
                        return false;
                    }
                }
                Directory.CreateDirectory(Root);
                return true;
            }
            catch (Exception ex)
            {
                Report("write", "The session folder " + Root + " cannot be used: " + ex.Message);
                return false;
            }
        }

        private void CheckSpace()
        {
            var now = _clock.Now;
            if (now - _lastSpaceCheck < SpaceCheckEvery) return;
            _lastSpaceCheck = now;

            var free = _freeBytes(Root);
            if (free.HasValue && free.Value < LowSpaceBytes)
            {
                Report("space", string.Format(CultureInfo.InvariantCulture,
                    "The station disk is nearly full ({0:F1} GB free). Readings may stop being saved.", free.Value / 1073741824.0));
            }
        }

        private void Report(string kind, string message)
        {
            Libs.Trace.Tracer.Info("[Journal] {0}", message);
            var now = _clock.Now;
            DateTimeOffset last;
            if (_lastProblem.TryGetValue(kind, out last) && now - last < ProblemRepeatEvery) return;
            _lastProblem[kind] = now;
            try
            {
                StorageProblem?.Invoke(kind, message);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] StorageProblem handler failed: {0}", ex.Message);
            }
        }

        private static long? DefaultFreeBytes(string path)
        {
            try
            {
                return new DriveInfo(Path.GetPathRoot(Path.GetFullPath(path))).AvailableFreeSpace;
            }
            catch
            {
                return null;
            }
        }

        #endregion

        public void Dispose()
        {
            lock (_lock)
            {
                CloseFiles();
            }
        }
    }
}
