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
    /// A note is taken by the unit it matches (by serial, or by the MABA id the session has for the unit), and is
    /// dropped by a later Stop for the same logger. Thread-safe: noted on the WebSocket thread, taken on the device tick.
    /// </summary>
    internal static class StartsBeforeIdentification
    {
        private sealed class Note
        {
            public string LoggerId;
            public string Serial;
        }

        private static readonly object Gate = new object();
        private static readonly List<Note> Notes = new List<Note>();

        /// <summary>Notes a Start for <paramref name="loggerId"/> that reached no identified device.</summary>
        public static void Add(string loggerId, string loggerSerial)
        {
            var id = string.IsNullOrWhiteSpace(loggerId) ? null : loggerId.Trim();
            var serial = DeviceUnitSn.NormalizeSerial(loggerSerial) != null ? loggerSerial.Trim() : null;
            if (id == null && serial == null) return;
            lock (Gate)
            {
                Notes.RemoveAll(n => Same(n, id, serial));
                Notes.Add(new Note { LoggerId = id, Serial = serial });
            }
        }

        /// <summary>A Stop for the logger: a Start noted before it no longer stands.</summary>
        public static void Forget(string loggerId, string loggerSerial)
        {
            var id = string.IsNullOrWhiteSpace(loggerId) ? null : loggerId.Trim();
            var serial = DeviceUnitSn.NormalizeSerial(loggerSerial) != null ? loggerSerial.Trim() : null;
            lock (Gate) Notes.RemoveAll(n => Same(n, id, serial));
        }

        /// <summary>
        /// Takes the Start noted for the unit <paramref name="sn"/>: one naming its serial, else one naming
        /// <paramref name="mabaId"/>, the logger the session has for the unit.
        /// </summary>
        /// <returns>The logger id the Start was for, or null when none was noted for this unit.</returns>
        public static string Take(string sn, string mabaId)
        {
            var unitSerial = DeviceUnitSn.SerialOf(sn);
            var id = string.IsNullOrWhiteSpace(mabaId) ? null : mabaId.Trim();
            lock (Gate)
            {
                var note = (unitSerial == null ? null : Notes.Find(n => n.Serial != null && DeviceUnitSn.SameSerial(n.Serial, unitSerial)))
                           // by MABA id only when the note's serial (if any) is not another unit's
                           ?? (id == null ? null : Notes.Find(n => string.Equals(n.LoggerId, id, StringComparison.OrdinalIgnoreCase)
                                                                  && (n.Serial == null || unitSerial == null || DeviceUnitSn.SameSerial(n.Serial, unitSerial))));
                if (note == null) return null;
                Notes.Remove(note);
                return note.LoggerId ?? id;
            }
        }

        /// <summary>Tests only.</summary>
        internal static void Clear()
        {
            lock (Gate) Notes.Clear();
        }

        private static bool Same(Note note, string id, string serial)
        {
            if (id != null && string.Equals(note.LoggerId, id, StringComparison.OrdinalIgnoreCase)) return true;
            return serial != null && note.Serial != null && DeviceUnitSn.SameSerial(note.Serial, serial);
        }
    }
}
