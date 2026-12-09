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

        public JObject ToJson()
        {
            return new JObject { ["ref"] = Ref, ["serial"] = Serial, ["family"] = Family, ["mabaId"] = MabaId };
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

        public void Apply(long seq, string type, JObject data)
        {
            switch (type)
            {
                case "SessionClosed":
                    Closed = true;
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
                    break;
                }

                case "CertificateLoaded":
                    Certificates[(string)data["sensor"]] = data["certificate"];
                    break;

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
            };
        }
    }
}
