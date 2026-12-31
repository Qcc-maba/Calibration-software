using System;
using System.Collections.Generic;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;

namespace Maba.VCT.Core.Device
{
    /// <summary>
    /// MBA-1129 (found on the bench, 2026-12-30): the operator's Start for a logger the station has not identified yet.
    ///
    /// On a station that waits for the first Status:Start before it identifies its instruments, the first Confirm's
    /// Start arrives while no device is identified, so it resumes nothing. When the unit is then identified, its first
    /// init asks the open session whether the operator had stopped it (<see cref="HardwareDeviceHost.ResumeJournaledStop"/>)
    /// - and a session that ended with that logger stopped kept it stopped, although the operator had just confirmed it.
    /// The Start is noted here, and that check lets it count: the unit scans, and ScanStarted is journaled.
    ///
    /// A note is taken by the first unit it matches, at that unit's first check whatever the session says: by serial,
    /// by the MABA id the session has for the unit, or - for a unit that reports no serial - when it is the only note of
    /// the unit's family (or of no known family) that could be its logger and that carries no serial. A later Stop for the same logger drops it, a Stop that names no logger
    /// drops them all, and so does ServerCore stopping. Thread-safe: noted on the WebSocket thread, taken on the device tick.
    /// </summary>
    internal static class StartsBeforeIdentification
    {
        private sealed class Note
        {
            public string LoggerId;
            public string Serial;
            public string Family;
            public bool IsNetworkLogger;
        }

        private static readonly object Gate = new object();
        private static readonly List<Note> Notes = new List<Note>();

        /// <summary>Notes a Start for <paramref name="loggerId"/> that no device certainly its has taken.</summary>
        /// <param name="family">The logger's settings family, when the station knows it (review of #184).</param>
        /// <param name="isNetworkLogger">The station dials the logger from the database list (round 3): its unit reports
        /// a serial, so a unit without one is never it.</param>
        public static void Add(string loggerId, string loggerSerial, string family = null, bool isNetworkLogger = false)
        {
            var id = string.IsNullOrWhiteSpace(loggerId) ? null : loggerId.Trim();
            var serial = DeviceUnitSn.NormalizeSerial(loggerSerial) != null ? loggerSerial.Trim() : null;
            if (id == null && serial == null) return;
            lock (Gate)
            {
                Notes.RemoveAll(n => Same(n, id, serial));
                Notes.Add(new Note
                {
                    LoggerId = id,
                    Serial = serial,
                    Family = string.IsNullOrWhiteSpace(family) ? null : family,
                    IsNetworkLogger = isNetworkLogger,
                });
            }
        }

        /// <summary>
        /// A Stop for the logger: a Start noted before it no longer stands. A Stop that names no logger is meant for
        /// the one live family (ServerCore.ResolveStatusTarget), so every note goes (review of #184).
        /// </summary>
        public static void Forget(string loggerId, string loggerSerial)
        {
            var id = string.IsNullOrWhiteSpace(loggerId) ? null : loggerId.Trim();
            var serial = DeviceUnitSn.NormalizeSerial(loggerSerial) != null ? loggerSerial.Trim() : null;
            lock (Gate)
            {
                if (id == null && serial == null) Notes.Clear();
                else Notes.RemoveAll(n => Same(n, id, serial));
            }
        }

        /// <summary>
        /// Takes the Start noted for the unit <paramref name="sn"/>: one naming its serial, else one naming
        /// <paramref name="mabaId"/>, the logger the session has for the unit. Review of #184: for a unit that reports
        /// no serial, else the only note of its <paramref name="family"/> whose logger <paramref name="couldBeLoggerOf"/>
        /// allows - the session may have bound the unit to another logger, or to none.
        /// </summary>
        /// <returns>The logger id the Start was for, or null when none was noted for this unit.</returns>
        public static string Take(string sn, string mabaId, string family = null, Func<string, bool> couldBeLoggerOf = null)
        {
            var unitSerial = DeviceUnitSn.SerialOf(sn);
            var id = string.IsNullOrWhiteSpace(mabaId) ? null : mabaId.Trim();
            lock (Gate)
            {
                var note = (unitSerial == null ? null : Notes.Find(n => n.Serial != null && DeviceUnitSn.SameSerial(n.Serial, unitSerial)))
                           // by MABA id only when the note's serial (if any) is not another unit's
                           ?? (id == null ? null : Notes.Find(n => string.Equals(n.LoggerId, id, StringComparison.OrdinalIgnoreCase)
                                                                  && (n.Serial == null || unitSerial == null || DeviceUnitSn.SameSerial(n.Serial, unitSerial))))
                           ?? OnlyCandidate(unitSerial, family, couldBeLoggerOf);
                if (note == null) return null;
                Notes.Remove(note);
                return note.LoggerId ?? id;
            }
        }

        /// <summary>ServerCore stopping, and tests: a Start from before is never acted on.</summary>
        internal static void Clear()
        {
            lock (Gate) Notes.Clear();
        }

        // Under Gate.
        private static Note OnlyCandidate(string unitSerial, string family, Func<string, bool> couldBeLoggerOf)
        {
            if (unitSerial != null || string.IsNullOrWhiteSpace(family)) return null;
            // round 2: a note without a family too - after a restart no family is live before identification, and a
            // logger id is found only in a Masters list, so most Starts are noted with none
            // round 3: never a network logger's - after a restart the confirmed DAQ-9600 would start a stopped Hydra
            // decision 2026-12-31 (wrap-up of #184): never a Start that carries a serial - that logger's unit reports
            // one, so a unit that reports none is another device; such a Start is taken by serial or MABA id only
            var candidates = Notes.FindAll(n => n.LoggerId != null
                                                && n.Serial == null
                                                && !n.IsNetworkLogger
                                                && (n.Family == null || string.Equals(n.Family, family, StringComparison.OrdinalIgnoreCase))
                                                && (couldBeLoggerOf == null || couldBeLoggerOf(n.LoggerId)));
            return candidates.Count == 1 ? candidates[0] : null;
        }

        private static bool Same(Note note, string id, string serial)
        {
            if (id != null && string.Equals(note.LoggerId, id, StringComparison.OrdinalIgnoreCase)) return true;
            return serial != null && note.Serial != null && DeviceUnitSn.SameSerial(note.Serial, serial);
        }
    }
}
