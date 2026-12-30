using System;
using System.Collections.Generic;
using System.Linq;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.Core.Journal
{
    /// <summary>A logger as the session knows it: the session's number for it, its serial, and its MABA id once known.</summary>
    internal sealed class LoggerInfo
    {
        public int Ref;
        public string Serial;
        public string Family;
        public string MabaId;
        /// <summary>MBA-1129: the MABA id was tied to this unit by its serial (<c>"by":"serial"</c>), not named by a browser.</summary>
        public bool BySerial;
        /// <summary>
        /// Review of #181: bound by a version from before MBA-1129, which named a Fluke unit by its model only
        /// (<c>"legacySn":true</c> once carried into a newer session). Only such a logger may be found by its model.
        /// </summary>
        public bool LegacySn;

        public JObject ToJson()
        {
            var json = new JObject { ["ref"] = Ref, ["serial"] = Serial, ["family"] = Family, ["mabaId"] = MabaId };
            if (BySerial) json["by"] = "serial";
            if (LegacySn) json["legacySn"] = true;
            return json;
        }
    }

    /// <summary>
    /// MBA-1012: what a session's events add up to. <see cref="Apply"/> is the only way it changes,
    /// both while writing and when rebuilding from events.jsonl, so the snapshot and a recovery can
    /// never disagree.
    /// </summary>
    internal sealed class SessionState
    {
        public string SessionId;
        public bool Closed;
        /// <summary>Review of #181: written by a version that names a unit by model + serial (MBA-1129, <c>"unitSn":true</c>).</summary>
        public bool UnitSns;
        public long LastSeq;

        public readonly List<LoggerInfo> Loggers = new List<LoggerInfo>();
        /// <summary>configVer → {ver, logger, config}.</summary>
        public readonly Dictionary<int, JObject> Configs = new Dictionary<int, JObject>();
        /// <summary>loggerRef → its current configVer.</summary>
        public readonly Dictionary<int, int> CurrentConfig = new Dictionary<int, int>();
        /// <summary>loggerRef → seq of its latest ClockOffset (its clock epoch).</summary>
        public readonly Dictionary<int, long> CurrentEpoch = new Dictionary<int, long>();
        /// <summary>loggerRef → offset of its current epoch, PC minus logger, seconds (PC time = logger time + offset). Absent until measured.</summary>
        public readonly Dictionary<int, double> CurrentOffset = new Dictionary<int, double>();
        /// <summary>loggerRef → newest logger time journaled in its current epoch (duplicate check).</summary>
        public readonly Dictionary<int, DateTime> LastLoggerTime = new Dictionary<int, DateTime>();
        /// <summary>sensor MABA id → the certificate last recorded for it.</summary>
        public readonly Dictionary<string, JToken> Certificates = new Dictionary<string, JToken>(StringComparer.OrdinalIgnoreCase);
        /// <summary>Loggers whose last scan event is ScanStopped: the operator stopped them and has not resumed them.</summary>
        public readonly HashSet<int> Stopped = new HashSet<int>();
        /// <summary>MBA-1012 PR 5: browser event id → its seq, so a browser's retry is not written twice.</summary>
        public readonly Dictionary<string, long> BrowserEvents = new Dictionary<string, long>(StringComparer.Ordinal);
        /// <summary>
        /// MBA-1012 PR 5: the session's logger setup as the browser confirmed it - logger MABA id → its
        /// last LoggerSetup, minus the sensors removed since. A removed logger is gone from it; nothing is
        /// deleted from the journal itself.
        /// </summary>
        public readonly Dictionary<string, JObject> Setup = new Dictionary<string, JObject>(StringComparer.OrdinalIgnoreCase);
        /// <summary>
        /// MBA-1012 PR 5: a LoggerSetup was ever recorded in this session. An empty <see cref="Setup"/> then
        /// means every logger was removed - not "never set up", when a page falls back to its own copy.
        /// </summary>
        public bool HasSetup;
        /// <summary>Loggers (MABA id) removed from the session and not set up again since: held stopped whenever they are identified.</summary>
        public readonly HashSet<string> RemovedLoggers = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        /// <summary>MBA-1012 6c: the newest logger→ClockOffset data, to carry a logger's clock into the next session.</summary>
        public readonly Dictionary<int, JObject> LastClockOffset = new Dictionary<int, JObject>();
        /// <summary>MBA-1012 6c: cycle uid → its device (order details item), from the browser's CycleState / CycleDeleted.</summary>
        public readonly Dictionary<string, long> CycleDevices = new Dictionary<string, long>(StringComparer.Ordinal);
        /// <summary>MBA-1012 6c: devices (order details items) whose report the browser sent in this session (ReportSent).</summary>
        public readonly HashSet<long> SentDevices = new HashSet<long>();
        /// <summary>MBA-1012 6c: the highest sample seq the browsers confirmed copied to the database (SamplesConfirmed of this session).</summary>
        public long ConfirmedUpTo;
        /// <summary>MBA-1012 6c: seq of the last sample row (scan) written; 0 when there is none.</summary>
        public long LastSampleSeq;
        /// <summary>MBA-1012 6c: when and why it closed (the SessionClosed event), else null.</summary>
        public string ClosedAt;
        public string CloseReason;
        /// <summary>MBA-1012 6c-2: the database (PROD / STAGE) the station worked against when the session began, else null.</summary>
        public string Db;
        /// <summary>
        /// MBA-634: the manual readings as they stand - reading id → its last ManualReading data (raw value, the
        /// corrected value VCT added, and the browser's eventId), minus those deleted since. Nothing is deleted from
        /// the journal: an edit is a newer ManualReading with the same reading id, a delete a ManualReadingDeleted.
        /// </summary>
        public readonly Dictionary<string, JObject> ManualReadings = new Dictionary<string, JObject>(StringComparer.Ordinal);
        /// <summary>MBA-634: seq of the last ManualReading / ManualReadingDeleted written; 0 when there is none.</summary>
        public long LastManualSeq;
        /// <summary>
        /// MBA-634: how far the browsers confirmed this session's manual readings copied to the database
        /// (ManualReadingsConfirmed). A closed session is not deleted while it is below <see cref="LastManualSeq"/>.
        /// </summary>
        public long ManualConfirmedUpTo;
        /// <summary>
        /// MBA-1094: seq of the last SensorTableState written (a device's sensors-table rows as typed on the station);
        /// 0 when there is none. The rows exist only in the journal until the browsers deliver them to the database.
        /// </summary>
        public long LastSensorTableSeq;
        /// <summary>
        /// MBA-1094: how far the browsers confirmed this session's sensors-table states delivered to the database
        /// (SensorTablesConfirmed). A closed session is not deleted while it is below <see cref="LastSensorTableSeq"/>.
        /// </summary>
        public long SensorTablesConfirmedUpTo;

        /// <summary>
        /// MBA-1012 6c (Jira 38973): every device that has a cycle in this session has had its report sent. A device
        /// only opened in the wizard, with no cycle, does not count; a session with no cycle never ends this way.
        /// </summary>
        public bool AllCycleDevicesSent
        {
            get
            {
                var devices = new HashSet<long>(CycleDevices.Values);
                return devices.Count > 0 && devices.IsSubsetOf(SentDevices);
            }
        }

        public void Apply(long seq, string type, JObject data)
        {
            if (data?["eventId"]?.Type == JTokenType.String)
            {
                BrowserEvents[(string)data["eventId"]] = seq;
            }

            switch (type)
            {
                case "SessionStarted":
                    Db = data?["db"]?.Type == JTokenType.String ? (string)data["db"] : null;
                    UnitSns = data?["unitSn"]?.Type == JTokenType.Boolean && (bool)data["unitSn"];
                    break;

                case "SessionClosed":
                    Closed = true;
                    CloseReason = (string)data?["reason"];
                    break;

                case "CycleState":
                {
                    var uid = data?["cycleUid"]?.Type == JTokenType.String ? (string)data["cycleUid"] : null;
                    var device = data?["orderDetailsItemId"]?.Type == JTokenType.Integer ? (long?)data["orderDetailsItemId"] : null;
                    if (string.IsNullOrEmpty(uid) || !device.HasValue) break;
                    // review of #133: a new cycle after the device's report means it is calibrated again - not sent
                    if (!CycleDevices.ContainsKey(uid)) SentDevices.Remove(device.Value);
                    CycleDevices[uid] = device.Value;
                    break;
                }

                case "CycleDeleted":
                {
                    var uid = data?["cycleUid"]?.Type == JTokenType.String ? (string)data["cycleUid"] : null;
                    if (!string.IsNullOrEmpty(uid)) CycleDevices.Remove(uid);
                    break;
                }

                case "ReportSent":
                    if (data?["orderDetailsItemId"]?.Type == JTokenType.Integer) SentDevices.Add((long)data["orderDetailsItemId"]);
                    break;

                case "ManualReading":
                {
                    var readingId = data?["readingId"]?.Type == JTokenType.String ? (string)data["readingId"] : null;
                    if (string.IsNullOrEmpty(readingId)) break;
                    ManualReadings[readingId] = (JObject)data.DeepClone();
                    LastManualSeq = seq;
                    break;
                }

                case "ManualReadingsConfirmed":
                    if (data?["session"]?.Type == JTokenType.String && string.Equals((string)data["session"], SessionId, StringComparison.Ordinal)
                        && data["upToSeq"]?.Type == JTokenType.Integer)
                    {
                        ManualConfirmedUpTo = Math.Max(ManualConfirmedUpTo, (long)data["upToSeq"]);
                    }
                    break;

                case "SensorTableState":
                    LastSensorTableSeq = seq;
                    break;

                case "SensorTablesConfirmed":
                    if (data?["session"]?.Type == JTokenType.String && string.Equals((string)data["session"], SessionId, StringComparison.Ordinal)
                        && data["upToSeq"]?.Type == JTokenType.Integer)
                    {
                        SensorTablesConfirmedUpTo = Math.Max(SensorTablesConfirmedUpTo, (long)data["upToSeq"]);
                    }
                    break;

                case "ManualReadingDeleted":
                {
                    var readingId = data?["readingId"]?.Type == JTokenType.String ? (string)data["readingId"] : null;
                    if (string.IsNullOrEmpty(readingId)) break;
                    ManualReadings.Remove(readingId);
                    LastManualSeq = seq;
                    break;
                }

                case "SamplesConfirmed":
                    // only this session's: a confirmation for a closed session is kept in that session's folder
                    if (data?["session"]?.Type == JTokenType.String && string.Equals((string)data["session"], SessionId, StringComparison.Ordinal)
                        && data["upToSeq"]?.Type == JTokenType.Integer)
                    {
                        ConfirmedUpTo = Math.Max(ConfirmedUpTo, (long)data["upToSeq"]);
                    }
                    break;

                case "LoggerBound":
                {
                    int r = (int)data["ref"];
                    var logger = Loggers.FirstOrDefault(l => l.Ref == r);
                    if (logger == null)
                    {
                        logger = new LoggerInfo { Ref = r };
                        Loggers.Add(logger);
                    }
                    logger.Serial = (string)data["serial"];
                    logger.Family = (string)data["family"];
                    logger.MabaId = (string)data["mabaId"];
                    logger.BySerial = data["by"]?.Type == JTokenType.String && (string)data["by"] == "serial";
                    logger.LegacySn = !UnitSns || (data["legacySn"]?.Type == JTokenType.Boolean && (bool)data["legacySn"]);
                    break;
                }

                case "ScanConfig":
                {
                    int ver = (int)data["ver"];
                    Configs[ver] = data;
                    CurrentConfig[(int)data["logger"]] = ver;
                    break;
                }

                case "ClockOffset":
                {
                    int r = (int)data["logger"];
                    LastClockOffset[r] = data;
                    var offset = (double?)data["offsetSec"];
                    if (offset.HasValue) CurrentOffset[r] = offset.Value;
                    else CurrentOffset.Remove(r);
                    if ((bool?)data["newEpoch"] ?? true)
                    {
                        // Logger times of a new epoch are not comparable with the old ones: each init
                        // re-sets the logger's clock, by up to 59 s backwards.
                        CurrentEpoch[r] = seq;
                        LastLoggerTime.Remove(r);
                    }
                    // MBA-1012 6c (review of #133): carried into a new session, the clock was not set again, so the
                    // newest logger time journaled still tells a scan read back a second time
                    if ((bool?)data["carried"] == true && data["lastLoggerTime"]?.Type == JTokenType.String
                        && DateTime.TryParseExact((string)data["lastLoggerTime"], SessionJournal.TimeFormat,
                            System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.None, out var lastLogger))
                    {
                        LastLoggerTime[r] = lastLogger;
                    }
                    break;
                }

                case "CertificateLoaded":
                    Certificates[(string)data["sensor"]] = data["certificate"];
                    break;

                case "LoggerSetup":
                {
                    var loggerId = (string)data["loggerId"];
                    if (string.IsNullOrWhiteSpace(loggerId)) break;
                    var setup = (JObject)data.DeepClone();
                    setup.Remove("eventId");
                    Setup[loggerId.Trim()] = setup;
                    RemovedLoggers.Remove(loggerId.Trim());
                    HasSetup = true;
                    break;
                }

                case "LoggerRemoved":
                {
                    var loggerId = (string)data["loggerId"];
                    if (string.IsNullOrWhiteSpace(loggerId)) break;
                    Setup.Remove(loggerId.Trim());
                    RemovedLoggers.Add(loggerId.Trim());
                    // review of #133: carried, it says the session was set up (every logger removed), not "never set up"
                    if ((bool?)data["carried"] == true) HasSetup = true;
                    break;
                }

                case "SensorRemoved":
                {
                    var sensorId = (string)data["sensorId"];
                    if (string.IsNullOrWhiteSpace(sensorId)) break;
                    // Text only (review of #123): an event journaled before VCT checked the field must not stop the session loading.
                    var onlyLogger = data["loggerId"]?.Type == JTokenType.String ? (string)data["loggerId"] : null;
                    foreach (var entry in Setup)
                    {
                        if (!string.IsNullOrWhiteSpace(onlyLogger) && !string.Equals(entry.Key, onlyLogger.Trim(), StringComparison.OrdinalIgnoreCase)) continue;
                        if (!(entry.Value["sensors"] is JArray sensors)) continue;
                        var removed = sensors.Where(s => string.Equals(((string)s["sensorId"] ?? "").Trim(), sensorId.Trim(), StringComparison.OrdinalIgnoreCase)).ToList();
                        if (removed.Count == 0) continue;
                        foreach (var sensor in removed) sensor.Remove();
                        // Its channels leave the logger's list too, unless a sensor still there has them: after
                        // a restart they would be scanned with no sensor of their own, and corrected as another's.
                        var kept = new HashSet<int>(sensors.SelectMany(s => ParseChannels((string)s["channels"])));
                        var gone = new HashSet<int>(removed.SelectMany(s => ParseChannels((string)s["channels"])));
                        gone.ExceptWith(kept);
                        if (gone.Count > 0 && entry.Value["channels"] != null)
                        {
                            entry.Value["channels"] = string.Join(",", ParseChannels((string)entry.Value["channels"]).Where(c => !gone.Contains(c)));
                        }
                    }
                    break;
                }

                case "ScanStopped":
                case "ScanStarted":
                {
                    var r = (int?)data["logger"];
                    if (!r.HasValue) break;
                    if (type == "ScanStopped") Stopped.Add(r.Value);
                    else Stopped.Remove(r.Value);
                    break;
                }
            }
        }

        /// <summary>A channel list as sent ("1,2,11" or "01,02"); what is not a number is left out.</summary>
        internal static List<int> ParseChannels(string csv)
        {
            var channels = new List<int>();
            if (string.IsNullOrWhiteSpace(csv)) return channels;
            foreach (var part in csv.Split(','))
            {
                int channel;
                if (int.TryParse(part.Trim(), out channel)) channels.Add(channel);
            }
            return channels;
        }

        public JObject ToSnapshot()
        {
            return new JObject
            {
                ["schema"] = SessionJournal.SchemaVersion,
                ["sessionId"] = SessionId,
                ["state"] = Closed ? "closed" : "open",
                ["lastSeq"] = LastSeq,
                ["loggers"] = new JArray(Loggers.OrderBy(l => l.Ref).Select(l =>
                {
                    var j = l.ToJson();
                    int ver;
                    if (CurrentConfig.TryGetValue(l.Ref, out ver)) j["configVer"] = ver;
                    if (Stopped.Contains(l.Ref)) j["scanStopped"] = true;
                    long epoch;
                    if (CurrentEpoch.TryGetValue(l.Ref, out epoch))
                    {
                        j["epoch"] = epoch;
                        double offset;
                        j["offsetSec"] = CurrentOffset.TryGetValue(l.Ref, out offset) ? new JValue(offset) : JValue.CreateNull();
                    }
                    return j;
                })),
                ["configs"] = new JArray(Configs.OrderBy(c => c.Key).Select(c => c.Value)),
                ["certificates"] = new JObject(Certificates.OrderBy(c => c.Key, StringComparer.OrdinalIgnoreCase)
                    .Select(c => new JProperty(c.Key, c.Value))),
                ["setup"] = new JArray(Setup.OrderBy(s => s.Key, StringComparer.OrdinalIgnoreCase).Select(s => s.Value.DeepClone())),
                ["hasSetup"] = HasSetup,
                // MBA-1012 6c: what retention and the copy of a closed session read without replaying its events
                ["lastSampleSeq"] = LastSampleSeq,
                ["confirmedUpTo"] = ConfirmedUpTo,
                ["closedAt"] = ClosedAt,
                ["closeReason"] = CloseReason,
                ["db"] = Db,
                // MBA-634: how many manual readings stand, and where the last change to them is
                ["manualReadings"] = ManualReadings.Count,
                ["lastManualSeq"] = LastManualSeq,
                ["manualConfirmedUpTo"] = ManualConfirmedUpTo,
                // MBA-1094: where the last sensors-table state is, and how far it is delivered
                ["lastSensorTableSeq"] = LastSensorTableSeq,
                ["sensorTablesConfirmedUpTo"] = SensorTablesConfirmedUpTo,
                ["cycleDevices"] = new JArray(CycleDevices.Values.Distinct().OrderBy(d => d)),
                ["sentDevices"] = new JArray(SentDevices.OrderBy(d => d)),
            };
        }
    }
}
