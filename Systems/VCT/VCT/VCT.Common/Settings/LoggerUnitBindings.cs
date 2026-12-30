using System;
using System.Collections.Generic;

namespace Maba.VCT.CommServer.BL.HydraDevices.Settings
{
    /// <summary>
    /// MBA-1129: which logger (MABA id, "21-337") is which connected unit (its serial, "0021337"). The station knows a
    /// unit by the serial it reports in *IDN? and a logger by the MABA id the web app names; only the app knows both,
    /// and it says so with LoggerSerial in LoggerConfiguration, SensorsAssociation and Status. Learnt from those
    /// messages and from a journal binding made by serial; empty with an app that sends no serial, so nothing changes.
    /// <para>
    /// One to one: binding a logger to a serial drops any older pairing of either. Serials are kept normalized
    /// (<see cref="DeviceUnitSn.NormalizeSerial"/>), so "0021337", "21337" and "0021337}" are one unit.
    /// </para>
    /// </summary>
    public static class LoggerUnitBindings
    {
        private static readonly object Gate = new object();
        private static readonly Dictionary<string, string> SerialByLogger = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private static readonly Dictionary<string, string> LoggerBySerial = new Dictionary<string, string>(StringComparer.Ordinal);

        /// <summary>
        /// Ties logger <paramref name="loggerId"/> to the unit with <paramref name="serial"/>. Nothing happens for a
        /// blank id or no serial (empty, zeros only).
        /// </summary>
        /// <returns>True when the pairing is new or changed.</returns>
        public static bool Bind(string loggerId, string serial)
        {
            var id = loggerId?.Trim();
            var s = DeviceUnitSn.NormalizeSerial(serial);
            if (string.IsNullOrEmpty(id) || s == null)
                return false;

            lock (Gate)
            {
                if (SerialByLogger.TryGetValue(id, out var current) && current == s)
                    return false;

                if (current != null)
                    LoggerBySerial.Remove(current);
                if (LoggerBySerial.TryGetValue(s, out var previousLogger))
                    SerialByLogger.Remove(previousLogger);

                SerialByLogger[id] = s;
                LoggerBySerial[s] = id;
                return true;
            }
        }

        /// <summary>The normalized serial bound to <paramref name="loggerId"/>, or null.</summary>
        public static string SerialOf(string loggerId)
        {
            var id = loggerId?.Trim();
            if (string.IsNullOrEmpty(id))
                return null;
            lock (Gate)
            {
                return SerialByLogger.TryGetValue(id, out var s) ? s : null;
            }
        }

        /// <summary>The logger bound to the unit with <paramref name="serial"/> (any spelling), or null.</summary>
        public static string LoggerIdOf(string serial)
        {
            var s = DeviceUnitSn.NormalizeSerial(serial);
            if (s == null)
                return null;
            lock (Gate)
            {
                return LoggerBySerial.TryGetValue(s, out var id) ? id : null;
            }
        }

        /// <summary>The logger bound to the unit a device SN names ("FLUKE,2625A_0021337"), or null for a model-only SN.</summary>
        public static string LoggerIdOfDevice(string deviceSn)
        {
            return LoggerIdOf(DeviceUnitSn.SerialOf(deviceSn));
        }

        /// <summary>Whether any logger is bound to a unit; false with an app that sends no serial.</summary>
        public static bool Any
        {
            get
            {
                lock (Gate)
                {
                    return SerialByLogger.Count > 0;
                }
            }
        }

        /// <summary>Forgets every binding (tests).</summary>
        public static void Clear()
        {
            lock (Gate)
            {
                SerialByLogger.Clear();
                LoggerBySerial.Clear();
            }
        }
    }
}
