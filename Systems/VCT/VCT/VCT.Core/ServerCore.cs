using Maba.DAL.BaseDAL;
using Maba.VCT.Accessories;
using Maba.VCT.ComLayer.Com_Layer;
using Maba.VCT.Common;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using Maba.VCT.Core.Device;
using Maba.VCT.Core.Events;
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Threading.Tasks;
using System.Diagnostics.CodeAnalysis;
using System.Management;
using System.Timers;
using System.Web;
using static System.Net.WebRequestMethods;

namespace Maba.VCT.Core
{
    /// <summary>
    /// The server orchestrator. Opens the configured tunnels (TCP and serial), polls newly
    /// connected links with an identification packet until they report a serial number, promotes
    /// them to identified <see cref="Device.HardwareDeviceHost"/> instances, and hosts the
    /// WebSocket listener that streams measurements to the web app.
    /// See docs/architecture.md for the end-to-end pipeline.
    /// </summary>
    public partial class ServerCore
    {
        #region members

        private Dictionary<string, DeviceSettings> Dic_DeviceSettings = new Dictionary<string, DeviceSettings>();

        #endregion

        #region properties

        public Settings.VCTSettings CurrentServerSettings { get; private set; }

        public Events.EventsBus MainEventsBus { get; private set; }

        #endregion

        #region Members

        private Timer TimerManager_DeviceHost = null;

        // Its own timer, not a counter inside the device tick: a serial rediscovery pass opens ports
        // and waits for *IDN?, and doing that on the 2s tick thread would stall every live device
        // for the duration - the same starvation a slow GPIB address already causes.
        private Timer TimerRediscover = null;
        private int _rediscoverRunning;

        /// <summary>MBA-1058: failed connects in a row per network instrument tunnel, so a unit switched off logs once, not every pass.</summary>
        private readonly ConcurrentDictionary<string, int> _tcpConnectFailures = new ConcurrentDictionary<string, int>(StringComparer.OrdinalIgnoreCase);

        private MyReaderWriterLockSlim<ConcurrentDictionary<string, Device.HardwareDeviceHost>> DeviceHost_Slim = new MyReaderWriterLockSlim<ConcurrentDictionary<string, Device.HardwareDeviceHost>>(new ConcurrentDictionary<string, Device.HardwareDeviceHost>());
        private MyReaderWriterLockSlim<ConcurrentDictionary<string, Device.WebSocketDeviceHost>> WSDeviceHost_Slim = new MyReaderWriterLockSlim<ConcurrentDictionary<string, Device.WebSocketDeviceHost>>(new ConcurrentDictionary<string, Device.WebSocketDeviceHost>());
        private MyReaderWriterLockSlim<List<Device.DeviceHostPending>> DeviceHost_Pending_Slim = new MyReaderWriterLockSlim<List<Device.DeviceHostPending>>(new List<Device.DeviceHostPending>());

        private List<Socket> Device_MainSockets = null;

        #region Websocket Members

        private HttpListener _listener;
        private string WebSocketAddress;
        // HttpListenerContext context; // Removed as class member to avoid thread-safety issues in async loop
        #endregion



        #region DB Members
        public MSSqlServer connector = null;
        #endregion

        /// <summary>
        /// When true, pending hardware (SN not yet known) will not receive identification packets
        /// (e.g. *IDN?) until <see cref="EnableHardwareIdentification"/> is called — used from console host after operator confirmation.
        /// Windows Service and other hosts leave this false so behavior stays immediate.
        /// </summary>
        public bool DeferHardwareIdentificationPackets { get; set; }

        private readonly object _hardwareIdentificationLock = new object();
        private DateTime? _hardwareIdentificationStartedUtc;

        #endregion

        #region ctor

        public ServerCore()
        {
            this.MainEventsBus = new Events.EventsBus();
            this.MainEventsBus.DeviceOnIncomingEvent += MainEventsBus_DeviceOnIncomingEvent;
            this.MainEventsBus.DeviceConnnection += MainEventsBus_DeviceConnectionForAlerts;
            this.MainEventsBus.DeviceConnnection += MainEventsBus_DeviceConnectionForUnits;
            this.MainEventsBus.DeviceAlert += MainEventsBus_DeviceAlert;
            this.MainEventsBus.LiveHardwareReconfigured += MainEventsBus_LiveHardwareReconfigured;
            CurrentServerSettings = new Settings.VCTSettings();
        }

        /// <summary>
        /// MBA-962: forwards an alert a device's BL raised (a lost channel, typically) to the WS
        /// clients, in the same shape and through the same path as the server's own alerts.
        /// </summary>
        private void MainEventsBus_DeviceAlert(object o, Events.DeviceAlertEventArgs e)
        {
            if (e?.Device == null || string.IsNullOrEmpty(e.AlertType)) return;

            BroadcastAlertToWebSockets(e.Device, e.AlertType, e.Message, e.Channel);
        }

        /// <summary>
        /// MBA-974: a live SensorsAssociation/LoggerConfiguration message changed a device's
        /// channels/rate/interval in HardwareBL_Settings, but that alone never reaches the physical
        /// instrument - it is only ever told its scan configuration once, at connect time. Whichever
        /// live device is actually driving the affected family needs its BL re-initialized so the
        /// hardware matches what was just applied - but not from here. This runs on the WebSocket
        /// receive thread, and re-initializing inline would race BL.OnTimer on the device tick thread
        /// and block behind a live SQL read while holding DeviceHost_Slim's read lock. So this only
        /// marks the device; CheckDataTimeouts takes the mark and performs the actual re-init on the
        /// tick thread, the same way MBA-962's power-cycle recovery already does safely.
        /// </summary>
        private void MainEventsBus_LiveHardwareReconfigured(object o, Events.LiveHardwareReconfiguredEventArgs e)
        {
            if (e == null || string.IsNullOrWhiteSpace(e.FamilyKey)) return;

            // MBA-1129: a change to one unit's own setup re-inits that unit only; a change to the family block,
            // every unit of the family that still runs it.
            var settings = HardwareBL_Settings.Read();
            DeviceHost_Slim.MyReadLock(list =>
            {
                foreach (var dev in list.Values)
                {
                    if (!string.Equals(dev.BL?.SettingsFamily, e.FamilyKey, StringComparison.OrdinalIgnoreCase)) continue;
                    var runsTheChangedSetup = e.UnitSn != null
                        ? string.Equals(dev.SN, e.UnitSn, StringComparison.OrdinalIgnoreCase)
                        : !settings.HasUnitConfig(e.FamilyKey, dev.SN);
                    if (runsTheChangedSetup)
                        dev.MarkPendingReconfigure(e.Reason);
                }
            });
        }

        /// <summary>
        /// MBA-485 AC5: when a hardware logger drops (self-disconnect or comm-loss), push a
        /// <c>CMD:"Alert"</c> (AlertType ChannelDisconnected) to every WS client so the UI can notify
        /// the calibrator. Connects are ignored here (handled by the BL-claim path).
        /// </summary>
        private void MainEventsBus_DeviceConnectionForAlerts(object o, Events.DeviceConnectionEventArgs e)
        {
            if (e?.Device is Device.HardwareDeviceHost hw && !hw.IsConnected && !string.IsNullOrEmpty(hw.SN)
                && !hw.DisconnectAlerted)
            {
                hw.DisconnectAlerted = true; // both the self-disconnect and comm-loss paths fire; alert once
                // MBA-967: named per client by its MABA id (BuildAlertLine); the flag above also makes
                // the host announce DataRestored when the device is identified again.
                BroadcastAlertToWebSockets(hw, "ChannelDisconnected",
                    string.Format("Logger {0} disconnected - no data received", Events.DeviceAlertEventArgs.LoggerNameToken));
            }
        }

        /// <summary>
        /// Review of #181: an unplugged logger is not a unit a setup can go to. A unit whose link drops stops being
        /// live (its own setup kept) and its port's discovery reply is forgotten; it is live again when its link is back.
        /// </summary>
        private void MainEventsBus_DeviceConnectionForUnits(object o, Events.DeviceConnectionEventArgs e)
        {
            if (!(e?.Device is Device.HardwareDeviceHost hw) || string.IsNullOrEmpty(hw.SN)) return;
            var family = hw.BL?.SettingsFamily;
            if (hw.IsConnected)
            {
                HardwareBL_Settings.ReactivateUnit(family, hw.SN);
                return;
            }
            HardwareBL_Settings.UnregisterActiveUnit(family, hw.SN);
            ForgetDiscoveredIdentity(DescribeLink(hw.InternalComLayer));

            if (!DropsLiveFamily(family, null)) return;

            // Off this thread: a link can drop on a thread that holds the device list's lock (the device tick's
            // timers, shutdown's close loop), and the lock does not recurse. The link may be back by then - its BL
            // has registered the family again - so it is checked again first.
            Task.Run(() =>
            {
                if (hw.IsConnected) return;
                var others = new List<string>();
                DeviceHost_Slim.MyReadLock(list =>
                {
                    foreach (var dev in list.Values)
                        if (dev != null && !ReferenceEquals(dev, hw) && dev.IsConnected) others.Add(dev.BL?.SettingsFamily);
                });
                if (!DropsLiveFamily(family, others) || hw.IsConnected) return;
                HardwareBL_Settings.UnregisterActiveFamily(family);
                Libs.Trace.Tracer.Info("[ServerCore] {0} disconnected: family {1} is no longer live", hw.SN, family);
            });
        }

        /// <summary>
        /// MBA-1127 (review of #186): whether a dropped link takes <paramref name="family"/> off the live families. A
        /// family that keeps no units (the 34401A's "Agilent") would otherwise stay live for the rest of the process,
        /// and with a second family live, a setup for a logger routed by "the one live family" (no Masters match, no
        /// serial) is held instead of applied. Only when no other connected device drives the family. The families
        /// that keep units (UnitFamilies) are left as they are: their routing follows the live units. Its BL
        /// registers the family again at its next init, when the link is back.
        /// </summary>
        internal static bool DropsLiveFamily(string family, IEnumerable<string> otherConnectedFamilies)
        {
            if (string.IsNullOrWhiteSpace(family) || HardwareBL_Settings.UnitFamilies.Contains(family)) return false;
            return !(otherConnectedFamilies ?? Enumerable.Empty<string>())
                .Any(f => string.Equals(f, family, StringComparison.OrdinalIgnoreCase));
        }

        private void MainEventsBus_DeviceOnIncomingEvent(object o, Events.DeviceEventArgs e)
        {
            // If the event came from a Hardware device, broadcast it to all WebSocket clients
            if (e.Device is Device.HardwareDeviceHost hardwareDevice)
            {
                Libs.Trace.Tracer.Info("[ServerCore] DeviceOnIncomingEvent from SN={0}, packet={1}", hardwareDevice.SN, e.Packet?.ToString()?.Trim());
                BroadcastToWebSockets(hardwareDevice, e.Packet);
            }
            /*  Any message from the web app may announce who is signed in. The ComServer starts
                before anyone signs in and cannot read the browser's session, so this is the only
                way it learns whose loggers and channels to load. Recorded before the message is
                acted on, so a Status:"Start" that carries the address is already attributed. */
            if (e.Device is Device.WebSocketDeviceHost
                && e.Packet is Common.Protocol_Parser.WebSocketMessage.BaseMessage announced
                && !string.IsNullOrWhiteSpace(announced.Email))
            {
                if (Common.CalibratorSession.SetEmail(announced.Email))
                {
                    Libs.Trace.Tracer.Info("[ServerCore] Signed-in calibrator announced by the web app: {0}",
                        Common.CalibratorSession.Email);
                }
            }

            // MBA-1107: a Confirm names the logger; the loggers already connected learn it now, before their next
            // scan is journaled, rather than when that scan is broadcast (only a logger of the family it routes to).
            if (e.Device is Device.WebSocketDeviceHost
                && (e.Packet is Common.Protocol_Parser.WebSocketMessage.LoggerConfigurationMessage
                    || e.Packet is Common.Protocol_Parser.WebSocketMessage.SensorsAssociationMessage))
            {
                var connected = new List<Device.HardwareDeviceHost>();
                DeviceHost_Slim.MyReadLock(list => connected.AddRange(list.Values));
                foreach (var hw in connected)
                {
                    if (hw.IsConnected) LearnLoggerIdFromClients(hw, "configuration");
                }
            }

            if (e.Device is Device.WebSocketDeviceHost && e.Packet is Common.Protocol_Parser.WebSocketMessage.StatusMessage statusMsg)
            {
                if (string.Equals(statusMsg.Value, "Stop", StringComparison.OrdinalIgnoreCase))
                {
                    // MBA-967: the logger window's "stop scan". It used to close every hardware link,
                    // which nothing sent and which undid itself at the next 30 s rediscovery (MBA-974).
                    RequestStopScanning(statusMsg.DeviceID, statusMsg.LoggerSerial);
                }
                else if (string.Equals(statusMsg.Value, "Start", StringComparison.OrdinalIgnoreCase))
                {
                    Libs.Trace.Tracer.Info("[ServerCore] Received Start from WebSocket — enabling Hydra hardware identification (*IDN? / pending scan).");
                    EnableHardwareIdentification();
                    // MBA-967: a Confirm after a stop scans again, even with the configuration unchanged.
                    RequestResumeScanning(statusMsg.DeviceID, statusMsg.LoggerSerial);
                    // Do not wait for the next timer tick: send identification / run pending-device logic immediately.
                    TriggerImmediatePendingDevicePollAfterWsStart();
                }
            }
        }

        /// <summary>
        /// MBA-967: the devices a Status message about logger <paramref name="loggerId"/> (the app's
        /// MABA id, e.g. 21-337) is for - routed exactly as that logger's LoggerConfiguration is
        /// (<see cref="HardwareBL_Settings.ResolveLiveFamilyKey"/>: Masters, else the one live
        /// family). Without an id, the one live family. Null when no logger is identified, or when
        /// the id cannot be told apart between several.
        /// </summary>
        private string ResolveStatusFamily(string loggerId)
        {
            if (!string.IsNullOrWhiteSpace(loggerId))
                return HardwareBL_Settings.Read().ResolveLiveFamilyKey(loggerId);

            var live = HardwareBL_Settings.ActiveFamilies();
            return live.Count == 1 ? live[0] : null;
        }

        /// <summary>
        /// MBA-1129: the family a Status message is for, and its one unit when the logger's serial (from the message,
        /// else from the logger's binding) is a live unit's. Otherwise the family as before (<see cref="ResolveStatusFamily"/>).
        /// </summary>
        private string ResolveStatusTarget(string loggerId, string loggerSerial, out string unitSn)
        {
            unitSn = null;
            if (!string.IsNullOrWhiteSpace(loggerId) && DeviceUnitSn.NormalizeSerial(loggerSerial) != null)
                LoggerUnitBindings.Bind(loggerId, loggerSerial);

            var serial = string.IsNullOrWhiteSpace(loggerId) ? null : LoggerUnitBindings.SerialOf(loggerId);
            // review of #181 (round 2): an unplugged unit too - a Stop for it must not reach another unit of the family
            if (serial != null && HardwareBL_Settings.TryFindKnownUnitBySerial(serial, out var family, out var sn, out _))
            {
                unitSn = sn;
                return family;
            }
            return ResolveStatusFamily(loggerId);
        }

        /// <summary>
        /// MBA-1129: whether a Status message for <paramref name="loggerId"/> reaches <paramref name="dev"/>: its unit
        /// only, when one was found; else every device of the family except a unit bound to another logger.
        /// </summary>
        private static bool IsStatusTarget(Device.HardwareDeviceHost dev, string family, string unitSn, string loggerId)
        {
            if (dev == null || !string.Equals(dev.BL?.SettingsFamily, family, StringComparison.OrdinalIgnoreCase)) return false;
            if (unitSn != null) return string.Equals(dev.SN, unitSn, StringComparison.OrdinalIgnoreCase);
            if (string.IsNullOrWhiteSpace(loggerId)) return true;
            var boundTo = LoggerUnitBindings.LoggerIdOfDevice(dev.SN);
            if (boundTo != null) return string.Equals(boundTo, loggerId.Trim(), StringComparison.OrdinalIgnoreCase);
            return CouldBeLoggerOf(loggerId, dev);
        }

        /// <summary>
        /// MBA-1129: whether logger <paramref name="loggerId"/> may be the one <paramref name="device"/> is, judged by the
        /// serial the logger is bound to. Not when that serial is another known unit's (live or unplugged); not when the
        /// device reports a serial of its own that differs - another device (decision 2026-12-30, Jira 39466). A device
        /// that reports no serial cannot be told apart and stays a candidate, as does a logger bound to no serial.
        /// </summary>
        internal static bool CouldBeLoggerOf(string loggerId, Device.HardwareDeviceHost device)
        {
            var serial = LoggerUnitBindings.SerialOf(loggerId);
            if (serial == null) return true;
            var ownSerial = DeviceUnitSn.SerialOf(device?.SN);
            if (ownSerial != null) return DeviceUnitSn.SameSerial(serial, ownSerial);
            return !HardwareBL_Settings.TryFindKnownUnitBySerial(serial, out _, out var sn, out _)
                   || string.Equals(sn, device?.SN, StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>
        /// MBA-967: Status:Stop. Marks the logger stopped and leaves the stop itself to the device tick
        /// (CheckDataTimeouts), like a live reconfiguration: it rewinds the BL's state machine, which
        /// the tick may be running at this moment. With no logger identified there is nothing to stop,
        /// nothing is held for later, and it is only logged.
        /// </summary>
        /// <returns>How many devices were marked.</returns>
        internal int RequestStopScanning(string loggerId)
        {
            return RequestStopScanning(loggerId, null);
        }

        /// <param name="loggerSerial">MBA-1129: the serial of the logger's unit, when the app sent it.</param>
        internal int RequestStopScanning(string loggerId, string loggerSerial)
        {
            // MBA-1129: a Start noted before the logger was identified no longer stands
            Device.StartsBeforeIdentification.Forget(loggerId, loggerSerial);
            var family = ResolveStatusTarget(loggerId, loggerSerial, out var unitSn);
            if (family == null)
            {
                Libs.Trace.Tracer.Info("[STOP] Stop scan for logger '{0}': no logger is identified for it; nothing to stop", loggerId);
                return 0;
            }

            var marked = 0;
            DeviceHost_Slim.MyReadLock(list =>
            {
                foreach (var dev in list.Values)
                {
                    if (!IsStatusTarget(dev, family, unitSn, loggerId)) continue;
                    dev.RequestStopScanning(string.Format(CultureInfo.InvariantCulture, "stop scan for logger '{0}' from web app", loggerId));
                    marked++;
                }
            });

            Libs.Trace.Tracer.Info("[STOP] Stop scan for logger '{0}' ({1}): {2} device(s) to stop at the next tick", loggerId, family, marked);
            return marked;
        }

        /// <summary>
        /// MBA-967: Status:Start after a stop - the stopped devices of that logger's family are set up
        /// again at the next tick. A device that was not stopped is left alone, so a Start without a
        /// stop before it does exactly what it did before.
        /// </summary>
        /// <returns>How many stopped devices will resume.</returns>
        internal int RequestResumeScanning(string loggerId)
        {
            return RequestResumeScanning(loggerId, null);
        }

        /// <param name="loggerSerial">MBA-1129: the serial of the logger's unit, when the app sent it.</param>
        internal int RequestResumeScanning(string loggerId, string loggerSerial)
        {
            var family = ResolveStatusTarget(loggerId, loggerSerial, out var unitSn);

            var resumed = 0;
            var isOwnUnitReached = false;
            if (family != null)
            {
                DeviceHost_Slim.MyReadLock(list =>
                {
                    foreach (var dev in list.Values)
                    {
                        if (!IsStatusTarget(dev, family, unitSn, loggerId)) continue;
                        // review of #184: its unit by serial or binding - a device that may be another logger's
                        // does not stand in for it
                        if (unitSn != null
                            || string.Equals(LoggerUnitBindings.LoggerIdOfDevice(dev.SN), loggerId?.Trim(), StringComparison.OrdinalIgnoreCase))
                            isOwnUnitReached = true;
                        // review of #184: a device whose first init has not asked the session yet keeps the Start for it
                        if (dev.NoteStartBeforeJournalCheck())
                            Libs.Trace.Tracer.Info("[STOP] Start for logger '{0}': SN={1} has not asked the session yet; the Start counts at that check", loggerId, dev.SN);
                        if (dev.RequestResumeScanning(string.Format(CultureInfo.InvariantCulture, "scan confirmed again for logger '{0}' after a stop", loggerId)))
                            resumed++;
                    }
                });
            }

            /*  MBA-1129 (bench, 2026-12-30): no device certainly this logger's took the Start - on a station that waits for
                the first Start before it identifies, the first Confirm's Start always comes before its unit. Noted, so the
                unit's first init does not keep it stopped for a session that ended with it stopped. */
            if (!isOwnUnitReached && !string.IsNullOrWhiteSpace(loggerId))
            {
                // round 3: a logger dialled from the database list is never the unit of a serial-less device
                var isNetworkLogger = NetworkLoggers?.Loggers?.Any(l => string.Equals(l.MabaId, loggerId.Trim(), StringComparison.OrdinalIgnoreCase)) == true;
                Device.StartsBeforeIdentification.Add(loggerId, loggerSerial, family, isNetworkLogger);
                Libs.Trace.Tracer.Info("[STOP] Start for logger '{0}': no identified device certainly its yet; noted for when it is identified", loggerId);
            }

            if (resumed > 0)
                Libs.Trace.Tracer.Info("[STOP] Start for logger '{0}' ({1}): {2} stopped device(s) set up again at the next tick", loggerId, family, resumed);
            return resumed;
        }

        /// <summary>Requires <see cref="TimerManager_DeviceHost"/> from startup; otherwise no-op. Elided from unit line coverage.</summary>
        [ExcludeFromCodeCoverage]
        private void TriggerImmediatePendingDevicePollAfterWsStart()
        {
            if (TimerManager_DeviceHost == null)
            {
                Libs.Trace.Tracer.Info("[ServerCore] WebSocket Start: device timer not ready — skipped immediate poll.");
                return;
            }

            try
            {
                TimerManager_Device_Elapsed(null, null);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[ServerCore] WebSocket Start: immediate device poll failed: {0}", ex.Message);
            }
        }

        /// <summary>Exercised via <see cref="EventsBus.Fire_OnIncomingEvent"/> in tests; kept out of line-coverage threshold.</summary>
        [ExcludeFromCodeCoverage]
        private void BroadcastToWebSockets(Device.HardwareDeviceHost device, IPacket packet)
        {
            if (device == null || packet == null) return;

            WSDeviceHost_Slim.MyReadLock(list =>
            {
                Libs.Trace.Tracer.Info("[WS Broadcast] Total WS clients in list: {0}", list.Count);
                foreach (var wsHost in list.Values)
                {
                    try
                    {
                        var com = wsHost.InternalComLayer;
                        if (com == null || !com.IsConnected)
                        {
                            Libs.Trace.Tracer.Info("[WS TX] Skipped - connection dead (com={0}, connected={1})",
                                com == null ? "null" : "ok", com?.IsConnected.ToString() ?? "N/A");
                            continue;
                        }

                        // MBA-1012 PR 3: a browser fed from the journal gets this reading from there.
                        if (wsHost.FeedSends(packet as HardwarePacket))
                        {
                            continue;
                        }

                        // Parse E,SN,CH1,VAL1[,CH2,VAL2,...] format from device
                        // SN may contain commas (e.g. "FLUKE,2625A"), so use device.SN to find where channels start
                        var raw = packet.ToString().Replace("\r", "").Replace("\n", "").Trim();
                        if (!raw.StartsWith("E,")) continue;

                        // Strip "E," prefix and the SN to get channel/value pairs
                        var snPrefix = "E," + device.SN + ",";
                        if (!raw.StartsWith(snPrefix)) continue;
                        var channelData = raw.Substring(snPrefix.Length); // "ch1,val1,ch2,val2,..."
                        var parts = channelData.Split(',');
                        Libs.Trace.Tracer.Info("[WS TX] Parsed channelData: {0} ({1} parts, {2} channel-value pairs)",
                            channelData, parts.Length, parts.Length / 2);
                        if (parts.Length < 2 || parts.Length % 2 != 0) continue;

                        // MBA-967: a logger's reading carries its scan time; the app plots, tabulates
                        // and exports by this field, so the send time made even scans look uneven.
                        string timeStr = FormatLoggerDataTime((packet as HardwarePacket)?.MeasuredAt, DateTime.Now);

                        // Use association data from WebSocket client if available, otherwise fall back to device SN.
                        // An association from the app wins; otherwise fall back to what this
                        // instrument actually measures rather than assuming temperature.
                        var defaults = new ChannelLabel(device.SN, device.SN, "LIVE",
                            HardwareBL_Settings.Read().DefaultUnitsForDeviceSN(device.SN), "2");
                        // MBA-967 (review of #30): a configured client teaches the device its MABA id
                        // with every scan, so a browser that reconnects later is told about this logger
                        // by that id, not by the serial, before it has sent its setup again.
                        ResolveAndRememberLoggerId(wsHost, device);

                        // MBA-1129: a unit bound to its logger by serial is labelled with that logger's own
                        // associations - another unit's on the same channel numbers must not label it.
                        SelectLabels(wsHost, device, out var labels, out var fallback);

                        // MBA-1012 PR 3: a reading already in the journal says where, on the plain broadcast
                        // too, so a browser fed from the journal can tell a replay from a reading it has.
                        var hw = packet as HardwarePacket;
                        // A held scan has no seq yet; its hold stamp marks it instead.
                        var position = hw != null && hw.JournalSeq > 0 && hw.JournalSession != null
                            ? string.Format(CultureInfo.InvariantCulture, ", Seq:\"{0}\", Session:\"{1}\"", hw.JournalSeq, hw.JournalSession)
                            : string.Empty;
                        if (hw != null && hw.HeldAt != 0)
                        {
                            position += string.Format(CultureInfo.InvariantCulture, ", Held:\"{0}\"", hw.HeldAt);
                        }

                        // MBA-967: one line per sensor, each labelled with its own association.
                        foreach (var line in BuildLoggerDataLines(parts, labels, fallback, defaults, timeStr))
                        {
                            var wsMessage = line + position;
                            com.SendString(wsMessage);
                            Libs.Trace.Tracer.Info("[WS TX] {0}", wsMessage);
                        }
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("Failed to broadcast to WebSocket: {0}", ex.Message);
                    }
                }
            });
        }

        /// <summary>
        /// MBA-967: builds the LoggerData lines for one reading, one line per distinct label.
        ///
        /// With several sensors on one logger every line used to carry the last SensorsAssociation's
        /// DeviceID/BatchID/Units - sensor A on 1-3 and B on 4-6 sent all six readings as B's. Each
        /// channel's pair now goes in the line of the association that named it; channels no
        /// association named go together under <paramref name="fallback"/> (the client's last
        /// association), exactly as every channel did before. Groups whose labels resolve to the same
        /// fields share one line, so with no per-channel labels - or one sensor on every channel - the
        /// output is the single line it always was, byte for byte. Groups are in the order their first
        /// channel appears in the reading; channels keep the reading's order; every line has the same
        /// Time. The line format is the one the app parses field by field - do not change it.
        /// </summary>
        /// <param name="parts">The reading's channel,value,channel,value,... tokens; an even count.</param>
        /// <param name="labels">Per-channel labels (<see cref="WebSocketDeviceHost.ChannelLabels"/>); may be null.</param>
        /// <param name="fallback">The label for unlabelled channels; empty fields take <paramref name="defaults"/>.</param>
        /// <param name="defaults">Per-field values used wherever a label leaves a field empty.</param>
        /// <param name="timeStr">The formatted Time field (<see cref="FormatLoggerDataTime"/>).</param>
        internal static List<string> BuildLoggerDataLines(IList<string> parts,
                                                          IReadOnlyDictionary<int, ChannelLabel> labels,
                                                          ChannelLabel fallback, ChannelLabel defaults, string timeStr)
        {
            var groupIndex = new Dictionary<ChannelLabel, int>();
            var lines = new List<System.Text.StringBuilder>();

            for (int i = 0; i + 1 < parts.Count; i += 2)
            {
                var resolved = ResolveChannelLabel(labels, parts[i], fallback, defaults);
                if (!groupIndex.TryGetValue(resolved, out var g))
                {
                    var header = new System.Text.StringBuilder();
                    header.AppendFormat("CMD:\"LoggerData\", DeviceID:\"{0}\", LoggerID:\"{1}\", BatchID:\"{2}\", Time:\"{3}\", Units:\"{4}\", Resolution:\"{5}\"",
                        resolved.DeviceId, resolved.LoggerId, resolved.BatchId, timeStr, resolved.Units, resolved.Resolution);
                    g = lines.Count;
                    lines.Add(header);
                    groupIndex[resolved] = g;
                }
                lines[g].AppendFormat(", Channel:\"{0}\", Value:\"{1}\"", parts[i], parts[i + 1]);
            }

            return lines.Select(sb => sb.ToString()).ToList();
        }

        /// <summary>
        /// MBA-967: the label a reading on <paramref name="channel"/> goes out under - its own label,
        /// else <paramref name="fallback"/>, each empty field filled from <paramref name="defaults"/>.
        /// The one rule for LoggerData lines and per-channel alerts alike: the app keys an alert to the
        /// readings by DeviceID and channel, so the two must not resolve a channel differently.
        /// </summary>
        internal static ChannelLabel ResolveChannelLabel(IReadOnlyDictionary<int, ChannelLabel> labels, string channel,
                                                         ChannelLabel fallback, ChannelLabel defaults)
        {
            ChannelLabel label = null;
            if (labels != null && int.TryParse((channel ?? "").Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var ch))
                labels.TryGetValue(ch, out label);

            return Resolve(label ?? fallback, defaults);
        }

        /// <summary>Each field of <paramref name="label"/>, or of <paramref name="defaults"/> where it is empty.</summary>
        private static ChannelLabel Resolve(ChannelLabel label, ChannelLabel defaults)
        {
            string Pick(string own, string dflt) => !string.IsNullOrEmpty(own) ? own : dflt;
            return new ChannelLabel(
                Pick(label?.DeviceId, defaults?.DeviceId),
                Pick(label?.LoggerId, defaults?.LoggerId),
                Pick(label?.BatchId, defaults?.BatchId),
                Pick(label?.Units, defaults?.Units),
                Pick(label?.Resolution, defaults?.Resolution));
        }

        /// <summary>
        /// MBA-967: the <c>Time</c> field of a LoggerData line - the reading's own time when the device
        /// supplied one, otherwise <paramref name="now"/>. Invariant culture because the app splits this
        /// on '/', ' ' and ':' itself (parse-logger-data-message.ts), whatever the station's locale.
        /// </summary>
        internal static string FormatLoggerDataTime(DateTime? measuredAt, DateTime now)
        {
            return (measuredAt ?? now).ToString("MM/dd/yyyy HH:mm:ss", CultureInfo.InvariantCulture);
        }

        /// <summary>How long a scanning logger may go silent before a DataTimeout alert (MBA-485 AC5/AC6).</summary>
        private static readonly TimeSpan DataTimeout_TimeSpan = TimeSpan.FromSeconds(60);

        /// <summary>MBA-962: how long to wait between attempts to restart a silent device's BL.</summary>
        private static readonly TimeSpan Recovery_RetryInterval = TimeSpan.FromSeconds(60);

        /// <summary>
        /// MBA-962: how many times to try restarting one silent device before leaving it alone.
        /// Bounded on purpose — a device that is off, or whose cable is dead in a way the port does not
        /// report, would otherwise be re-initialized every minute for as long as the server runs, each
        /// attempt re-reading the master corrections from SQL.
        /// </summary>
        private const int Recovery_MaxAttempts = 5;

        /// <summary>
        /// The app drops an alert entirely unless EVERY field matches its regex and is non-empty
        /// (parse-alert-message.ts returns null on the first blank). A device-wide alert has no
        /// single channel and no reading, so these two carry placeholders rather than being omitted.
        /// </summary>
        private const string AlertChannelAll = "ALL";
        private const string AlertValueNone = "0";

        /// <summary>
        /// MBA-485 AC5/AC6: builds the alert line in the exact shape the web app parses.
        ///
        /// Split out from the socket write and left testable on purpose: the format is the part that
        /// breaks silently. The app matches each field with its own regex and discards the whole
        /// alert if one fails, so a stray character costs the alert with nothing logged anywhere.
        /// </summary>
        /// <param name="deviceId">Who the alert is about, as the app knows it - see <see cref="BuildAlertLine"/>.</param>
        /// <param name="loggerId">The logger, as the app knows it.</param>
        /// <param name="batchId">The run the alert belongs in.</param>
        /// <param name="localTime">Local time: the app parses with date-fns into the browser's zone.</param>
        /// <param name="channel">
        /// The channel the alert is about, or null for a device-wide alert (rendered as "ALL").
        /// MBA-962: the app groups disconnect ranges by deviceId:channel and closes a range only with a
        /// DataRestored carrying the SAME channel, so a per-channel alert must name its channel and its
        /// restore must name it again — a restore sent as "ALL" leaves the channel shaded for good.
        /// </param>
        internal static string BuildAlertMessage(string deviceId, string loggerId, string batchId,
                                                string alertType, string message, DateTime localTime,
                                                string channel = null)
        {
            return string.Format(
                CultureInfo.InvariantCulture,
                "CMD:\"Alert\", DeviceID:\"{0}\", LoggerID:\"{1}\", BatchID:\"{2}\", Channel:\"{3}\", Value:\"{4}\", AlertType:\"{5}\", Message:\"{6}\", Time:\"{7}\"",
                deviceId, loggerId, batchId,
                string.IsNullOrWhiteSpace(channel) ? AlertChannelAll : channel,
                AlertValueNone, alertType, message,
                // InvariantCulture matters: the app parses 'MM/dd/yyyy HH:mm:ss', and the '/' in a
                // custom format string is the CULTURE's date separator, not a literal. A server whose
                // locale uses '.' would emit a timestamp the app cannot parse, and the alert would be
                // dropped whole.
                localTime.ToString("MM/dd/yyyy HH:mm:ss", CultureInfo.InvariantCulture));
        }

        /// <summary>
        /// MBA-967: the alert line about <paramref name="deviceSn"/> for one client, identified the way
        /// that client's LoggerData lines are - the app files alerts and readings under the same ids, and
        /// on the bench an alert carrying the serial ("FLUKE,2625A") matched nothing on screen.
        /// <list type="bullet">
        /// <item>Per channel (Channel:"14"): DeviceID, LoggerID and BatchID are exactly what a LoggerData
        /// line for that channel carries (<see cref="ResolveChannelLabel"/>, the same defaults), so with
        /// two sensors on one logger each channel's alert names its own sensor.</item>
        /// <item>Logger-wide (Channel:"ALL"): DeviceID, LoggerID and BatchID are all the logger's MABA id,
        /// as in the LoggerConfiguration the app sends, whose BatchID is the logger.</item>
        /// <item>No MABA id known for this client (it never sent a LoggerConfiguration or a
        /// SensorsAssociation, or names several loggers that cannot be told apart): the serial and the
        /// client's batch (or LIVE), as before MBA-967, so an unconfigured device keeps alerting.</item>
        /// </list>
        /// <see cref="Events.DeviceAlertEventArgs.LoggerNameToken"/> in <paramref name="message"/> becomes
        /// the logger's MABA id, or the serial without one.
        /// </summary>
        /// <param name="loggerId">The logger's MABA id for this client (<see cref="ResolveAlertLoggerId"/>), or null.</param>
        /// <param name="labels">The client's per-channel labels (<see cref="WebSocketDeviceHost.ChannelLabels"/>).</param>
        /// <param name="fallback">The client's last association (its Associated* fields).</param>
        /// <param name="channel">The channel number as text, or null/"ALL" for a logger-wide alert.</param>
        /// <param name="channelIds">
        /// For a per-channel alert, the ids to send instead of resolving them from
        /// <paramref name="labels"/> - the ids that channel's disconnect went out under, so its restore
        /// closes the same range (<see cref="BuildAlertLineFor"/>). Ignored for a logger-wide alert.
        /// </param>
        internal static string BuildAlertLine(string deviceSn, string loggerId,
                                              IReadOnlyDictionary<int, ChannelLabel> labels, ChannelLabel fallback,
                                              string alertType, string message, DateTime localTime, string channel,
                                              ChannelLabel channelIds = null)
        {
            var hasLogger = !string.IsNullOrWhiteSpace(loggerId);
            var loggerName = hasLogger ? loggerId.Trim() : deviceSn;
            var text = (message ?? "").Replace(Events.DeviceAlertEventArgs.LoggerNameToken, loggerName ?? "");

            if (IsLoggerWideAlert(channel))
            {
                if (hasLogger)
                    return BuildAlertMessage(loggerName, loggerName, loggerName, alertType, text, localTime, AlertChannelAll);

                var batchId = !string.IsNullOrEmpty(fallback?.BatchId) ? fallback.BatchId : AlertBatchLive;
                return BuildAlertMessage(deviceSn, deviceSn, batchId, alertType, text, localTime, AlertChannelAll);
            }

            var resolved = channelIds ?? ResolveAlertChannelIds(deviceSn, labels, fallback, channel);
            return BuildAlertMessage(resolved.DeviceId, resolved.LoggerId, resolved.BatchId, alertType, text, localTime, channel.Trim());
        }

        private const string AlertBatchLive = "LIVE";

        /// <summary>Channel null, empty or "ALL": the alert is about the whole logger.</summary>
        private static bool IsLoggerWideAlert(string channel)
        {
            return string.IsNullOrWhiteSpace(channel)
                || string.Equals(channel.Trim(), AlertChannelAll, StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>
        /// MBA-967: the ids a per-channel alert on <paramref name="channel"/> carries - exactly those of
        /// that channel's LoggerData line. The defaults are BroadcastToWebSockets' for LoggerData;
        /// units/resolution are not in an alert.
        /// </summary>
        private static ChannelLabel ResolveAlertChannelIds(string deviceSn, IReadOnlyDictionary<int, ChannelLabel> labels,
                                                           ChannelLabel fallback, string channel)
        {
            var defaults = new ChannelLabel(deviceSn, deviceSn, AlertBatchLive, null, null);
            return ResolveChannelLabel(labels, channel, fallback, defaults);
        }

        /// <summary>
        /// MBA-967: which of the logger ids a client has named is the one <paramref name="deviceFamily"/>
        /// is driving. One id: that one - the usual station, one logger per socket, and the same
        /// assumption LoggerData already makes. Several: the one whose configuration is routed to this
        /// device's family (<see cref="HardwareBL_Settings.ResolveLiveFamilyKey"/>, via
        /// <paramref name="familyOf"/>), when exactly one is. Otherwise null - naming a logger the
        /// alert may not be about is worse than the serial (see the MBA-485 follow-up).
        /// </summary>
        internal static string ResolveAlertLoggerId(IReadOnlyList<string> knownLoggerIds, string deviceFamily,
                                                    Func<string, string> familyOf)
        {
            if (knownLoggerIds == null || knownLoggerIds.Count == 0) return null;
            if (knownLoggerIds.Count == 1) return knownLoggerIds[0];
            if (string.IsNullOrWhiteSpace(deviceFamily) || familyOf == null) return null;

            var matching = knownLoggerIds
                .Where(id => string.Equals(familyOf(id), deviceFamily, StringComparison.OrdinalIgnoreCase))
                .ToList();
            return matching.Count == 1 ? matching[0] : null;
        }

        /// <summary>
        /// MBA-967: the logger's MABA id as <paramref name="wsHost"/> names it for
        /// <paramref name="device"/> (<see cref="ResolveAlertLoggerId"/>), and what the device remembers.
        /// <list type="bullet">
        /// <item>The client names it: that id, and the device remembers it
        /// (<see cref="Device.HardwareDeviceHost.LastKnownLoggerId"/>).</item>
        /// <item>The client has named no logger at all - a browser that reconnected and has not sent its
        /// setup again: the id the device remembers from any earlier connection (review of #30). Until
        /// then a drop named "21-337" got a restore named "FLUKE,2625A", which the app does not pair.</item>
        /// <item>The client names several that cannot be told apart: none, as before - it may have
        /// meant another logger, and the device's id came from another connection.</item>
        /// </list>
        /// </summary>
        internal static string ResolveAndRememberLoggerId(WebSocketDeviceHost wsHost, Device.HardwareDeviceHost device)
        {
            // MBA-1129: a unit bound to its logger by serial is that logger, whatever the client names
            var bound = LoggerUnitBindings.LoggerIdOfDevice(device.SN);
            if (bound != null)
            {
                device.LastKnownLoggerId = bound;
                return bound;
            }

            var named = wsHost.KnownLoggerIds;
            if (named.Count == 0) return device.LastKnownLoggerId;
            var known = UnboundLoggerIds(named, device);
            if (known.Count == 0) return null;

            var loggerId = ResolveAlertLoggerId(known, device.BL?.SettingsFamily,
                known.Count > 1 ? (Func<string, string>)(id => HardwareBL_Settings.Read().ResolveLiveFamilyKey(id)) : null);
            if (loggerId != null) device.LastKnownLoggerId = loggerId.Trim();
            return loggerId;
        }

        /// <summary>
        /// MBA-1107 (review of #142): the logger id <paramref name="knownLoggerIds"/> name for a device of
        /// <paramref name="deviceFamily"/> - the one id whose configuration is routed to that family
        /// (<see cref="HardwareBL_Settings.ResolveLiveFamilyKey"/>, via <paramref name="familyOf"/>), else null.
        /// Unlike <see cref="ResolveAlertLoggerId"/>, a single id is checked too: binding writes the id into the
        /// journal, so a Confirm of 21-337 must not name a DAQ-9600 beside it.
        /// </summary>
        internal static string ResolveLoggerIdForFamily(IReadOnlyList<string> knownLoggerIds, string deviceFamily,
                                                        Func<string, string> familyOf)
        {
            if (knownLoggerIds == null || knownLoggerIds.Count == 0 || string.IsNullOrWhiteSpace(deviceFamily) || familyOf == null)
                return null;
            var matching = knownLoggerIds
                .Where(id => string.Equals(familyOf(id), deviceFamily, StringComparison.OrdinalIgnoreCase))
                .Select(id => id.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            return matching.Count == 1 ? matching[0] : null;
        }

        /// <summary>
        /// MBA-1107: the logger's MABA id, learnt before its first scan is journaled - when it is identified and when a
        /// browser confirms its configuration. Until then the id was learnt only while a scan was broadcast, after the
        /// BL had journaled it, so the first scan after Start went into the session under the serial and without units.
        /// Review of #142: only an id routed to the device's own family counts, and only when every connected client
        /// that names one agrees; otherwise nothing is learnt here and the broadcast path decides as before.
        /// </summary>
        internal void LearnLoggerIdFromClients(Device.HardwareDeviceHost device, string reason)
        {
            var family = device?.BL?.SettingsFamily;
            if (string.IsNullOrWhiteSpace(family)) return;

            // MBA-1129: a unit bound to its logger by serial needs no client to name it
            var bound = LoggerUnitBindings.LoggerIdOfDevice(device.SN);
            if (bound != null)
            {
                if (string.Equals(bound, device.LastKnownLoggerId, StringComparison.Ordinal))
                {
                    device.JournalBindingBySerial();
                    return;
                }
                device.LastKnownLoggerId = bound;
                Libs.Trace.Tracer.Info("[Journal] #{0} is {1} (by serial, {2})", device.SN, bound, reason);
                return;
            }

            var named = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            WSDeviceHost_Slim.MyReadLock(list =>
            {
                foreach (var wsHost in list.Values)
                {
                    try
                    {
                        var com = wsHost.InternalComLayer;
                        if (com == null || !com.IsConnected) continue;
                        var id = ResolveLoggerIdForFamily(UnboundLoggerIds(wsHost.KnownLoggerIds, device), family,
                            loggerId => HardwareBL_Settings.Read().ResolveLiveFamilyKey(loggerId));
                        if (id != null) named.Add(id);
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[Journal] #{0} the logger's MABA id was not resolved ({1}): {2}", device.SN, reason, ex.Message);
                    }
                }
            });

            if (named.Count > 1)
            {
                Libs.Trace.Tracer.Info("[Journal] #{0} the browsers name it differently ({1}): {2}; left to the broadcast",
                    device.SN, reason, string.Join(", ", named));
                return;
            }
            var learnt = named.FirstOrDefault();
            if (learnt == null || string.Equals(learnt, device.LastKnownLoggerId, StringComparison.Ordinal)) return;
            device.LastKnownLoggerId = learnt;
            Libs.Trace.Tracer.Info("[Journal] #{0} is {1} ({2})", device.SN, learnt, reason);
        }

        /// <summary>
        /// MBA-967: <see cref="BuildAlertLine"/> for one connected client. A channel's
        /// <c>ChannelDisconnected</c> records the ids it went out under on the client
        /// (<see cref="WebSocketDeviceHost.NoteChannelReportedDown"/>), and that channel's next
        /// <c>DataRestored</c> to the client goes out under the same ids (review of #30). The app closes
        /// a disconnect range only with a restore on the same deviceId:channel, and the labels can have
        /// changed in between: a Confirm that drops the channel clears its label, and the restore for it
        /// would otherwise go out under the client's last association - another sensor.
        /// </summary>
        internal static string BuildAlertLineFor(WebSocketDeviceHost wsHost, Device.HardwareDeviceHost device,
                                                 string alertType, string message, DateTime localTime, string channel)
        {
            var loggerId = ResolveAndRememberLoggerId(wsHost, device);

            SelectLabels(wsHost, device, out var labels, out var fallback);

            ChannelLabel channelIds = null;
            if (!IsLoggerWideAlert(channel))
            {
                if (string.Equals(alertType, "ChannelDisconnected", StringComparison.Ordinal))
                {
                    channelIds = ResolveAlertChannelIds(device.SN, labels, fallback, channel);
                    wsHost.NoteChannelReportedDown(device.SN, channel, channelIds);
                }
                else if (string.Equals(alertType, "DataRestored", StringComparison.Ordinal))
                {
                    channelIds = wsHost.TakeChannelReportedDown(device.SN, channel);
                }
            }

            return BuildAlertLine(device.SN, loggerId, labels, fallback, alertType, message, localTime, channel, channelIds);
        }

        /// <summary>
        /// MBA-1129: the labels for <paramref name="device"/>'s readings and alerts on one client. A unit bound to its
        /// logger by serial gets that logger's own labels (<see cref="WebSocketDeviceHost.ChannelLabelsFor"/>); any
        /// other device the client's labels as before.
        /// </summary>
        internal static void SelectLabels(WebSocketDeviceHost wsHost, Device.HardwareDeviceHost device,
                                          out IReadOnlyDictionary<int, ChannelLabel> labels, out ChannelLabel fallback)
        {
            var bound = LoggerUnitBindings.LoggerIdOfDevice(device?.SN);
            if (bound != null)
            {
                labels = wsHost.ChannelLabelsFor(bound);
                fallback = wsHost.FallbackFor(bound);
                return;
            }
            labels = wsHost.ChannelLabels;
            fallback = new ChannelLabel(wsHost.AssociatedDeviceId, wsHost.AssociatedLoggerId,
                wsHost.AssociatedBatchId, wsHost.AssociatedUnits, wsHost.AssociatedResolution);

            // Review of #181 (round 3): a label of a logger that cannot be this device (bound to another unit's serial,
            // or to a serial other than the one this device reports) does not label its readings.
            if (!LoggerUnitBindings.Any || device == null) return;
            if (labels.Values.Any(l => l != null && !string.IsNullOrWhiteSpace(l.LoggerId) && !CouldBeLoggerOf(l.LoggerId, device)))
            {
                labels = labels.Where(kv => kv.Value == null || string.IsNullOrWhiteSpace(kv.Value.LoggerId)
                                            || CouldBeLoggerOf(kv.Value.LoggerId, device))
                               .ToDictionary(kv => kv.Key, kv => kv.Value);
            }
            if (!string.IsNullOrWhiteSpace(fallback.LoggerId) && !CouldBeLoggerOf(fallback.LoggerId, device))
                fallback = new ChannelLabel(null, null, null, null, null);
        }

        /// <summary>
        /// MBA-1129: the ids a client names that may be this device's logger - all of them, less any bound by serial
        /// to another unit (one tab per logger: 21-337's tab must not name 21-357's unit).
        /// </summary>
        private static IReadOnlyList<string> UnboundLoggerIds(IReadOnlyList<string> known, Device.HardwareDeviceHost device)
        {
            if (known == null || known.Count == 0 || !LoggerUnitBindings.Any) return known;
            // review of #181: only an id whose serial is ANOTHER known unit's (live or unplugged) - a logger bound to a serial no live unit
            // reports (a unit with serial 0, or a database serial that differs) is still this device's candidate
            // round 3: and not one bound to a serial other than the one this device reports (CouldBeLoggerOf)
            return known.Where(id => CouldBeLoggerOf(id, device)).ToList();
        }

        /// <summary>
        /// MBA-485 AC5/AC6: sends a <c>CMD:"Alert"</c> about <paramref name="device"/> to every WS client.
        /// Every alert line the server sends is built here, by <see cref="BuildAlertLineFor"/> - the
        /// server's own (link drop, data watchdog) and the BLs' (<see cref="HardwareDeviceHost.RaiseAlert"/>).
        ///
        /// MBA-967: identified per client, as that client's LoggerData is. The MBA-485 follow-up had put
        /// the serial in DeviceID/LoggerID because a client's single association named the wrong logger
        /// with several loggers; the app, though, files readings under the MABA ids, so a serial matched
        /// nothing it shows. The ids now come from the client's per-channel labels and configured logger
        /// ids, and the serial is kept wherever no id can be told apart (<see cref="ResolveAlertLoggerId"/>).
        ///
        /// Broadcasting to all clients is deliberate and safe: the app does not filter alerts by
        /// DeviceID (BackgroundDataProcessor adds every parsed alert, and group-alerts groups by
        /// channel and type). With no client connected nothing is sent.
        /// </summary>
        [ExcludeFromCodeCoverage]
        private void BroadcastAlertToWebSockets(Device.HardwareDeviceHost device, string alertType, string message,
                                                string channel = null)
        {
            if (device == null) return;

            WSDeviceHost_Slim.MyReadLock(list =>
            {
                foreach (var wsHost in list.Values)
                {
                    try
                    {
                        var com = wsHost.InternalComLayer;
                        if (com == null || !com.IsConnected) continue;

                        var wsMessage = BuildAlertLineFor(wsHost, device, alertType, message, DateTime.Now, channel);

                        com.SendString(wsMessage);
                        Libs.Trace.Tracer.Info("[WS TX ALERT] {0}", wsMessage);
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[WS TX ALERT] Failed to broadcast alert: {0}", ex.Message);
                    }
                }
            });
        }

        /// <summary>
        /// MBA-485 AC5/AC6: per-device watchdog run on the server timer. Once a logger has started producing
        /// data, if it goes silent past <see cref="DataTimeout_TimeSpan"/> a DataTimeout alert is sent (once);
        /// when data resumes a DataRestored alert is sent. Keyed per device SN so multiple loggers are tracked
        /// independently and their alerts are not mixed.
        /// </summary>
        [ExcludeFromCodeCoverage]
        private void CheckDataTimeouts(DateTime nowUtc)
        {
            // MBA-962: devices to restart are collected under the lock and restarted after it is
            // released. ReinitializeBL runs the BL's OnCreateStates, which re-reads the master
            // corrections from SQL - holding the device read lock across that would stall the tick.
            // MBA-974: also carries the reason, since a device can land in this list either for going
            // silent (below) or for a live WS reconfiguration (TakePendingReconfigureReason) - each
            // needs its own message, and two live reconfigurations arriving before this tick coalesce
            // into the single reason the second one left, i.e. one re-init instead of two.
            var toRecover = new System.Collections.Generic.List<(Device.HardwareDeviceHost Device, string Reason)>();
            // MBA-967: stops carried out here, after the lock, for the same reasons as toRecover.
            var toStop = new System.Collections.Generic.List<(Device.HardwareDeviceHost Device, string Reason)>();

            DeviceHost_Slim.MyReadLock(list =>
            {
                foreach (var device in list.Values)
                {
                    if (device == null) continue;

                    var pendingStopReason = device.TakePendingStopReason();
                    if (pendingStopReason != null) toStop.Add((device, pendingStopReason));

                    var pendingReconfigureReason = device.TakePendingReconfigureReason();

                    // MBA-967: a stopped logger is silent on purpose. Neither the graph's re-send of the
                    // saved setup (a reconfiguration) nor the watchdog's power-cycle recovery may start
                    // it again - only the next Confirm's Status:Start does. Settings changed meanwhile
                    // are already in memory, and that resume's re-init applies them.
                    if (device.ScanStopped)
                    {
                        if (pendingReconfigureReason != null)
                            Libs.Trace.Tracer.Info("[STOP] SN={0}: not re-initializing while the scan is stopped ({1})", device.SN, pendingReconfigureReason);
                        continue;
                    }

                    if (pendingReconfigureReason != null && device.IsConnected)
                    {
                        toRecover.Add((device, pendingReconfigureReason));
                        // MBA-967: the re-init restarts the scan; the silence it causes is not a fault.
                        // The Hydra2 BL restarts the clock again once its channel setup has finished.
                        device.RestartWatchdogClockForReconfiguration(nowUtc);
                    }

                    // MBA-1012 PR 4: reading back the logger's memory - minutes with nothing live - is
                    // not a power cut. The watchdog's clock restarts when the read-back ends.
                    if (device.IsReadingBack(nowUtc)) continue;

                    switch (EvaluateDataWatchdog(device.IsConnected, device.WatchdogMeasurementUtc,
                                                 device.DataTimedOut, nowUtc, DataTimeout_TimeSpan))
                    {
                        case DataWatchdogAction.Timeout:
                            device.DataTimedOut = true;
                            BroadcastAlertToWebSockets(device, "DataTimeout",
                                DescribeDataFault(device, DataTimeout_TimeSpan, nowUtc));
                            break;

                        case DataWatchdogAction.Restored:
                            device.DataTimedOut = false;
                            device.RecoveryAttempts = 0;
                            device.LastRecoveryAttemptUtc = null;
                            BroadcastAlertToWebSockets(device, "DataRestored", "Data transmission resumed");
                            break;
                    }

                    if (ShouldAttemptRecovery(device.IsConnected, device.DataTimedOut,
                                              device.LastRecoveryAttemptUtc, device.RecoveryAttempts,
                                              Recovery_MaxAttempts, nowUtc, Recovery_RetryInterval))
                    {
                        device.RecoveryAttempts++;
                        device.LastRecoveryAttemptUtc = nowUtc;
                        toRecover.Add((device, string.Format(CultureInfo.InvariantCulture,
                            "silent for over {0}s - power-cycle recovery attempt {1}/{2}",
                            (int)DataTimeout_TimeSpan.TotalSeconds, device.RecoveryAttempts, Recovery_MaxAttempts)));
                    }
                }
            });

            foreach (var (device, reason) in toStop)
            {
                try
                {
                    device.StopScanning(reason);
                }
                catch (Exception ex)
                {
                    Libs.Trace.Tracer.Info("[STOP] SN={0} stopping the scan threw: {1}", device.SN, ex.Message);
                }
            }

            foreach (var (device, reason) in toRecover)
            {
                try
                {
                    device.ReinitializeBL(reason);
                }
                catch (Exception ex)
                {
                    // A failed restart must not take the server timer down with it: the device is
                    // already not producing data, and the next attempt is a minute away.
                    Libs.Trace.Tracer.Info("[RECOVERY] SN={0} re-initialization threw: {1}", device.SN, ex.Message);
                }
            }
        }

        /// <summary>
        /// MBA-962 (power-cycle recovery) — whether to restart one silent device's BL on this tick.
        /// Pure, for the same reason <see cref="EvaluateDataWatchdog"/> is: the interesting part is
        /// the edges and the bound, and neither is reachable in a test that needs a real instrument.
        ///
        /// A power-cycled logger is the case this exists for. It comes back with its scan
        /// configuration gone while the serial port stayed open, so it reports connected, produces
        /// nothing, and no discovery pass can find it because the port is still held.
        /// </summary>
        /// <param name="isConnected">A dropped link is a different failure with a different alert.</param>
        /// <param name="timedOut">Only a device the watchdog has already declared silent is restarted.</param>
        /// <param name="lastAttemptUtc">Null when no attempt has been made since the device last had data.</param>
        internal static bool ShouldAttemptRecovery(bool isConnected, bool timedOut, DateTime? lastAttemptUtc,
                                                   int attempts, int maxAttempts, DateTime nowUtc,
                                                   TimeSpan retryInterval)
        {
            if (!isConnected) return false;
            if (!timedOut) return false;
            if (attempts >= maxAttempts) return false;

            // First attempt goes out on the same tick the timeout was declared: a power cycle is over
            // long before the 60s watchdog fires, so there is nothing to wait for.
            if (lastAttemptUtc == null) return true;

            return nowUtc - lastAttemptUtc.Value >= retryInterval;
        }

        /// <summary>
        /// MBA-962: the two faults that stop a calibration look identical in the alert type - the app
        /// only knows DataTimeout - so the difference has to be carried by the words the operator
        /// reads. "No data" means the instrument went quiet; "the same reading" means it is still
        /// answering and repeating itself, which is what a communication interruption produced on a
        /// station: the values were live-looking and had not moved for minutes.
        /// </summary>
        internal static string DescribeDataFault(Device.HardwareDeviceHost device, TimeSpan limit, DateTime nowUtc)
        {
            var seconds = (int)limit.TotalSeconds;

            if (device != null && device.StaleDataDetectionEnabled &&
                device.LastMeasurementUtc.HasValue &&
                nowUtc - device.LastMeasurementUtc.Value <= limit)
            {
                return string.Format(CultureInfo.InvariantCulture,
                    "The logger is still answering but has repeated the same reading for {0} seconds - the scan has stalled",
                    seconds);
            }

            return string.Format(CultureInfo.InvariantCulture, "No data received for {0} seconds", seconds);
        }

        /// <summary>What the data watchdog decided for one device on one tick.</summary>
        internal enum DataWatchdogAction
        {
            None,
            Timeout,
            Restored,
        }

        /// <summary>
        /// MBA-485 AC5/AC6 — the watchdog decision for a single device, split out from the loop that
        /// holds the device lock and writes to sockets. The decision is where the edges live, and the
        /// edges are what break: alerting twice for one silence, or never announcing the recovery.
        /// Keeping it pure means those can be tested without a device, a socket or a clock.
        /// </summary>
        /// <param name="isConnected">A dropped link is the ChannelDisconnected alert's business.</param>
        /// <param name="lastMeasurementUtc">Null until the device has produced a reading.</param>
        /// <param name="alreadyTimedOut">The device's current watchdog state, for edge detection.</param>
        internal static DataWatchdogAction EvaluateDataWatchdog(bool isConnected, DateTime? lastMeasurementUtc,
                                                               bool alreadyTimedOut, DateTime nowUtc, TimeSpan limit)
        {
            // A disconnected device already produces ChannelDisconnected. Reporting silence as well
            // would put two alerts in the UI for one event.
            if (!isConnected) return DataWatchdogAction.None;

            // Never measured: the device is idle, not silent. Watching from here would fire a timeout
            // against a device that has simply not been asked to scan yet.
            if (lastMeasurementUtc == null) return DataWatchdogAction.None;

            var silent = nowUtc - lastMeasurementUtc.Value > limit;

            if (silent) return alreadyTimedOut ? DataWatchdogAction.None : DataWatchdogAction.Timeout;

            return alreadyTimedOut ? DataWatchdogAction.Restored : DataWatchdogAction.None;
        }

        #endregion

        #region public Methods

        /// <summary>
        /// Begins sending identification traffic to unidentified pending devices and applies silence timeout from this moment
        /// (or from device connection time, whichever is later). No-op if deferred mode is off.
        /// </summary>
        public void EnableHardwareIdentification()
        {
            if (!DeferHardwareIdentificationPackets)
                return;

            lock (_hardwareIdentificationLock)
            {
                if (_hardwareIdentificationStartedUtc.HasValue)
                    return;

                _hardwareIdentificationStartedUtc = DateTime.UtcNow;
            }

            Libs.Trace.Tracer.Info("[STARTUP] Hardware identification enabled — *IDN? / identification packets will be sent to pending devices.");
        }

        /// <summary>
        /// MBA-1012: opens the station's session journal - the open session from before a restart, if
        /// any - and puts it on the bus, where every logger's host writes to it. A journal that cannot
        /// be opened is logged and left off; the station still measures and broadcasts.
        /// </summary>
        internal Journal.SessionJournal StartJournal(string root)
        {
            return StartJournal(root, CurrentDatabaseTarget());
        }

        /// <summary>
        /// MBA-1012 6c-2: PROD / STAGE of the connection this run uses (after StationDatabase.Apply), else null.
        /// </summary>
        internal string CurrentDatabaseTarget()
        {
            try
            {
                var settings = System.Configuration.ConfigurationManager.ConnectionStrings;
                var name = ResolveDbSectionName(CurrentServerSettings?.GeneralDBName, settings);
                return name == null ? null : Journal.StationDatabase.TargetOf(settings[name]?.ConnectionString);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] database of this run not known: {0}", ex.Message);
                return null;
            }
        }

        internal Journal.SessionJournal StartJournal(string root, string databaseTarget)
        {
            DisposeJournal();
            try
            {
                var journal = new Journal.SessionJournal(root) { DatabaseTarget = databaseTarget };
                journal.StorageProblem += (kind, message) =>
                {
                    Console.WriteLine("[Journal] " + message);
                    Libs.Trace.Tracer.Info("[Journal] STORAGE PROBLEM ({0}): {1}", kind, message);
                };
                // MBA-1096: the network loggers loaded before the journal started, so a session resumed now records them
                journal.RecordNetworkLoggers(NetworkLoggers);
                var reopened = journal.OpenLatest();
                Libs.Trace.Tracer.Info(reopened != null
                    ? "[STARTUP] Session journal: continuing session {0} at seq {1} ({2})"
                    : "[STARTUP] Session journal: no open session ({2}); one starts with the first logger",
                    reopened, journal.LastSeq, root);
                MainEventsBus.Journal = journal;
                // MBA-1096: a list that changed while the journal was being opened (an older one is ignored)
                journal.RecordNetworkLoggers(NetworkLoggers);
                // MBA-1012 PR 5: each logger gets the session's setup back as it is identified
                // (HardwareDeviceHost.ApplyJournalOnIdentification), before any browser connects.
                // MBA-1012 PR 3: browsers that subscribe are fed from it.
                StartJournalFeed(journal);
                StartJournalHousekeeping(journal);
                return journal;
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[STARTUP] Session journal NOT started ({0}): {1}", root, ex.Message);
                MainEventsBus.Journal = null;
                return null;
            }
        }

        [ExcludeFromCodeCoverage]
        public void Start()
        {
            Start(Settings.VCTSettings.Read());
        }

        /// <summary>Startup path: serial/TCP tunnels, timers, WebSocket listener, DB. Covered by integration/E2E; excluded from unit-test line coverage.</summary>
        [ExcludeFromCodeCoverage]
        public async void Start(Settings.VCTSettings _Settings)
        {
            CurrentServerSettings = _Settings;
            _stopping = false; // MBA-1096
            WebSocketAddress = Settings.VCTSettings.NormalizeWebSocketListenPrefix(_Settings?.WebSocketListenPrefix);

            Libs.Trace.Tracer.Info("========================================");
            Libs.Trace.Tracer.Info("  SERVER STARTUP SEQUENCE");
            Libs.Trace.Tracer.Info("========================================");

            #region cache device settings

            Dic_DeviceSettings.Clear();
            foreach (var s in CurrentServerSettings.DeviceSettings)
            {
                Dic_DeviceSettings[s.SettingsName] = s;
            }
            Libs.Trace.Tracer.Info($"[STARTUP] Loaded {Dic_DeviceSettings.Count} device settings");

            #endregion

            StartJournal(string.IsNullOrWhiteSpace(_Settings?.SessionJournalRoot)
                ? Journal.SessionJournal.DefaultRoot
                : _Settings.SessionJournalRoot);

            Device_MainSockets = new List<Socket>();

            Libs.Trace.Tracer.Info($"[STARTUP] Configured tunnels: {CurrentServerSettings.Tunnels.Length}");

            var tunnelsToOpen = new List<ComLayer.Tunnel>(CurrentServerSettings.Tunnels);

            if (CurrentServerSettings.AutoDiscoverTransports)
            {
                tunnelsToOpen.AddRange(DiscoverTransportTunnels(CurrentServerSettings.Tunnels));
            }

            int serialCount = 0;
            int tcpCount = 0;

            // Network instrument tunnels (MBA-1058): one link per address and port, however often it is configured,
            // all connected at once. A unit that is off or unreachable now is retried on every rediscovery pass.
            OpenTcpInstruments(TcpTunnelsToReconnect(tunnelsToOpen, null), "STARTUP");

            foreach (var t in tunnelsToOpen)
            {
                if (t.IsTcpClient())
                {
                    continue; // opened above
                }
                else if (!string.IsNullOrWhiteSpace(t.VisaResource))
                {
                    // VISA tunnel: open a VisaCom on the configured resource (needs a VISA runtime).
                    Libs.Trace.Tracer.Info($"[STARTUP] Opening VISA resource {t.VisaResource}...");
                    try
                    {
                        var visa = new ComLayer.VisaCom(t.VisaResource, t) { TimeoutMs = t.VisaTimeoutMs };
                        AddDevice_Pending_ComLayer(visa);
                        visa.Open();
                        Libs.Trace.Tracer.Info($"[STARTUP] VISA resource {visa.ResolvedResourceName} opened OK");
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info($"[STARTUP] FAILED to open VISA resource {t.VisaResource}: {ex.Message}");
                    }
                }
                else if (t.GpibPrimaryAddress >= 0)
                {
                    // GPIB tunnel: open a GpibCom on the configured primary address (needs NI-488.2).
                    Libs.Trace.Tracer.Info($"[STARTUP] Opening GPIB board {t.GpibBoardIndex} address {t.GpibPrimaryAddress}...");
                    try
                    {
                        var gpib = new ComLayer.GpibCom(t.GpibPrimaryAddress, t.GpibBoardIndex, t);
                        AddDevice_Pending_ComLayer(gpib);
                        gpib.Open();
                        Libs.Trace.Tracer.Info($"[STARTUP] GPIB address {t.GpibPrimaryAddress} opened OK");
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info($"[STARTUP] FAILED to open GPIB address {t.GpibPrimaryAddress}: {ex.Message}");
                    }
                }
                else if (!string.IsNullOrEmpty(t.SerialPortName))
                {
                    serialCount++;

                    string actualPort;
                    if (string.Equals(t.SerialPortName, "AUTO", StringComparison.OrdinalIgnoreCase))
                    {
                        // Exclude ports another tunnel claims by name: DetectUsbToSerialPort matches
                        // on "Prolific"/"FTDI"/"CH340"/..., so without this an AUTO tunnel would grab
                        // the adapter a named tunnel already owns and open it at the wrong baud rate
                        // (the PRODIGIT 3111 is a Prolific adapter that needs 115200, not the 9600 the
                        // AUTO tunnel is configured for).
                        var claimedPorts = CurrentServerSettings.Tunnels
                            .Where(other => !string.IsNullOrWhiteSpace(other.SerialPortName)
                                         && !string.Equals(other.SerialPortName, "AUTO", StringComparison.OrdinalIgnoreCase))
                            .Select(other => other.SerialPortName.Trim())
                            .ToList();

                        var detectedPort = DetectUsbToSerialPort(claimedPorts);
                        actualPort = detectedPort ?? t.SerialPortName;

                        if (detectedPort != null)
                        {
                            Libs.Trace.Tracer.Info($"[STARTUP] Auto-detected USB-to-Serial: {detectedPort} (config had {t.SerialPortName})");
                        }
                        else
                        {
                            Libs.Trace.Tracer.Info($"[STARTUP] No USB-to-Serial detected, using config: {t.SerialPortName}");
                        }
                    }
                    else
                    {
                        actualPort = t.SerialPortName.Trim();
                        Libs.Trace.Tracer.Info($"[STARTUP] Using explicit serial port from config (no USB auto-detect): {actualPort}");
                    }

                    Libs.Trace.Tracer.Info($"[STARTUP] Opening serial port {actualPort} at {t.SerialBaudRate} baud...");

                    // Serial tunnel: open SerialCom directly
                    try
                    {
                        var serialCom = new ComLayer.SerialCom(actualPort, t.SerialBaudRate, t.SerialTimeout, t);
                        AddDevice_Pending_ComLayer(serialCom);
                        serialCom.Open();
                        Libs.Trace.Tracer.Info($"[STARTUP] Serial port {actualPort} opened OK ({t.SerialBaudRate} baud)");
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info($"[STARTUP] FAILED to open serial port {actualPort}: {ex.Message}");
                    }
                }
                else
                {
                    tcpCount++;
                    // TCP tunnel (existing behavior)
                    Device_MainSockets.AddRange(StartSockets(t, DevicesSocket_Accpet_AsyncCallback));
                }
            }

            Libs.Trace.Tracer.Info($"[STARTUP] Serial ports: {serialCount}, TCP tunnels: {tcpCount}");

            #region Device Host Timer init

            TimerManager_DeviceHost = new Timer();
            TimerManager_DeviceHost.Interval = CurrentServerSettings.ServerTimerInterval;
            TimerManager_DeviceHost.Elapsed += TimerManager_Device_Elapsed;
            TimerManager_DeviceHost.AutoReset = true;
            TimerManager_DeviceHost.Start();
            Libs.Trace.Tracer.Info($"[STARTUP] Device timer started (interval={CurrentServerSettings.ServerTimerInterval}ms)");

            // A network instrument tunnel needs the timer too, discovery or not: it is what connects it and reconnects a
            // dropped link. MBA-1071: network loggers can also arrive after startup, when a calibrator signs in and their
            // loggers are read from the database, so the timer runs even when none is configured yet. With discovery off
            // and no network tunnel a pass does nothing.
            if (CurrentServerSettings.RediscoverIntervalSeconds > 0)
            {
                TimerRediscover = new Timer();
                TimerRediscover.Interval = CurrentServerSettings.RediscoverIntervalSeconds * 1000;
                TimerRediscover.Elapsed += TimerRediscover_Elapsed;
                TimerRediscover.AutoReset = true;
                TimerRediscover.Start();
                Libs.Trace.Tracer.Info(
                    $"[STARTUP] Rediscovery timer started (every {CurrentServerSettings.RediscoverIntervalSeconds}s) - "
                    + (CurrentServerSettings.AutoDiscoverTransports
                        ? "an instrument plugged in later will be picked up without a restart."
                        : "network instruments only (discovery is off): they are connected and reconnected; a newly plugged serial/USB instrument still needs a restart."));
            }
            else
            {
                Libs.Trace.Tracer.Info("[STARTUP] Rediscovery is off; an instrument plugged in after startup needs a service restart.");
            }

            #endregion

            #region WebSocket
            Libs.Trace.Tracer.Info($"[STARTUP] Initializing WebSocket on {WebSocketAddress}...");
            WebSocketInit();
            #endregion

            #region DB connector
            /* VCT.json names the connection string "KyulanSyncDB", but the station's .exe.config
               ships it as REMOTE_DATABASE_URL - the name the web app and the rest of the host use.
               Looking up only GeneralDBName returns null, and BaseDALConnector dereferences it, so
               a perfectly healthy station reported "DB connection FAILED ... Object reference not
               set" and printed "DB: not connected" in the startup summary. That summary is what an
               installer checks to confirm the connection string points where it should, so it has
               to tell the truth. Program.GetSqlConnectionString() already falls back this way. */
            var dbSectionName = ResolveDbSectionName(
                CurrentServerSettings.GeneralDBName,
                System.Configuration.ConfigurationManager.ConnectionStrings);
            if (dbSectionName == null)
            {
                Libs.Trace.Tracer.Info(
                    $"[STARTUP] DB not configured (non-fatal): no connectionStrings entry named " +
                    $"'{CurrentServerSettings.GeneralDBName}' or 'REMOTE_DATABASE_URL' in the .exe.config.");
            }
            else
            {
                try
                {
                    var candidate = new MSSqlServer(dbSectionName);
                    await candidate.OpenAsync();
                    // Only now is it genuinely connected; assigning before the open made the
                    // summary claim "connected" whenever Open() itself failed.
                    connector = candidate;
                    Libs.Trace.Tracer.Info($"[STARTUP] DB connected OK (connectionStrings/{dbSectionName}).");
                }
                catch (Exception dbEx)
                {
                    Libs.Trace.Tracer.Info(
                        $"[STARTUP] DB connection FAILED (non-fatal) using connectionStrings/{dbSectionName}: {dbEx.Message}");
                }
            }
            #endregion

            Libs.Trace.Tracer.Info("========================================");
            Libs.Trace.Tracer.Info("  STARTUP SUMMARY");
            Libs.Trace.Tracer.Info($"  Serial ports: {serialCount}");
            Libs.Trace.Tracer.Info($"  TCP tunnels:  {tcpCount}");
            Libs.Trace.Tracer.Info($"  WebSocket:    {WebSocketAddress}");
            Libs.Trace.Tracer.Info($"  DB:           {(connector != null ? "connected" : "not connected")}");
            Libs.Trace.Tracer.Info("========================================");
        }

        [ExcludeFromCodeCoverage]
        private async void WebSocketInit()
        {
            try
            {
                _listener = new HttpListener();
                _listener.Prefixes.Add(WebSocketAddress);
                var wsHint = WebSocketAddress.Replace("http://", "ws://").Replace("https://", "wss://");
                Libs.Trace.Tracer.Info("[WS] Web app .env (must match listener path, usually trailing slash): NEXT_PUBLIC_WEBSOCKET_URL={0}", wsHint);

                Libs.Trace.Tracer.Info($"[WS] Starting HttpListener on {WebSocketAddress}...");
                _listener.Start();
                Libs.Trace.Tracer.Info($"[WS] WebSocket server LISTENING on {WebSocketAddress}");

                while (_listener.IsListening)
                {
                    try
                    {
                        var localContext = await _listener.GetContextAsync();
                        var ctx = localContext;
                        Libs.Trace.Tracer.Info($"[WS] Incoming connection from {ctx.Request.RemoteEndPoint} path={ctx.Request.Url.AbsolutePath}");
                        _ = Task.Run(async () => { await HandleWebSocketConnectionAsync(ctx); });
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[WS] Accept error: {0}", ex.Message);
                    }
                }
            }
            catch (HttpListenerException hlex)
            {
                Libs.Trace.Tracer.Info($"[WS] FAILED to start listener: {hlex.Message} (ErrorCode={hlex.ErrorCode})");
                Libs.Trace.Tracer.Info($"[WS] HINT: Run 'netsh http add urlacl url={WebSocketAddress} user=Everyone' as admin");
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info($"[WS] Init error: {ex.GetType().Name}: {ex.Message}");
            }
        }

        [ExcludeFromCodeCoverage]
        private async Task HandleWebSocketConnectionAsync(HttpListenerContext ctx)
        {
            if (ctx == null) return;

            if (!ctx.Request.IsWebSocketRequest)
            {
                try { ctx.Response.StatusCode = 400; ctx.Response.Close(); }
                catch (Exception ex)
                {
                    Libs.Trace.Tracer.Info("[WS] Non-WebSocket request: failed to send 400: {0}", ex.Message);
                }
                return;
            }

            HttpListenerWebSocketContext wsCtx;
            try
            {
                wsCtx = await ctx.AcceptWebSocketAsync(null);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[WS] Upgrade failed: {0}", ex.Message);
                return;
            }

            if (wsCtx == null || wsCtx.WebSocket == null)
            {
                Libs.Trace.Tracer.Info("[WS] Upgrade returned null");
                return;
            }

            var webSocket = wsCtx.WebSocket;
            if (webSocket.State != WebSocketState.Open)
            {
                Libs.Trace.Tracer.Info("[WS] Socket state after upgrade: {0}", webSocket.State.ToString());
                return;
            }

            WebSocketCom wsc = null;
            WebSocketDeviceHost wsdh = null;
            // Unique key per connection. Previously every client was registered under the constant
            // key "Eliran", so a second connection (e.g. the /ws/rfid client that connects at startup,
            // or a second browser tab) overwrote the first, and either socket's disconnect removed the
            // survivor from the broadcast list — the browser would silently stop receiving LoggerData.
            string wsKey = Guid.NewGuid().ToString("N");
            try
            {
                wsc = new WebSocketCom(webSocket);
                wsdh = new WebSocketDeviceHost(MainEventsBus, wsc, wsKey);
                RegisterWebSocketClient(wsKey, wsdh);
                MainEventsBus.Fire_WebSocketConnection(this, new Events.DeviceConnectionEventArgs(wsdh));
                Libs.Trace.Tracer.Info("[WS] Client connected (key={0}, path={1}, state={2})",
                    wsKey, ctx.Request.Url.AbsolutePath, webSocket.State.ToString());

                await wsc.RunReceiveLoopAsync(wsc.ReadLoopCancellation).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[WS] Host/receive error: {0}", ex.Message);
            }
            finally
            {
                WSDeviceHost_Slim.MyWriteLock(list =>
                {
                    list.TryRemove(wsKey, out _);
                });
                // MBA-1012: its journal cursor goes with it; a reconnect subscribes again from its seq.
                wsdh?.SetJournalSubscription(null);
                Libs.Trace.Tracer.Info("[WS] Client session ended (key={0}, state={1})", wsKey, webSocket?.State.ToString());
            }
        }

        /// <summary>Adds a connected client to the broadcast list (LoggerData and alerts go to every one).</summary>
        internal void RegisterWebSocketClient(string key, WebSocketDeviceHost host)
        {
            host.EnvelopeHandler = HandleEnvelope;
            WSDeviceHost_Slim.MyWriteLock(list =>
            {
                list[key] = host;
            });
        }

        public void Stop()
        {
            _stopping = true; // MBA-1096: the links closed from here on are journaled as closed by the stop
            // MBA-1129 (review of #184): a Start noted in this run is never acted on by a later one
            Device.StartsBeforeIdentification.Clear();

            lock (_hardwareIdentificationLock)
            {
                _hardwareIdentificationStartedUtc = null;
            }

            CurrentServerSettings = null;

            #region Close WebSocket HttpListener

            try
            {
                if (_listener != null)
                {
                    if (_listener.IsListening)
                        _listener.Stop();
                    _listener.Close();
                }
            }
            catch (Exception)
            {
            }
            _listener = null;

            #endregion

            if (Device_MainSockets != null)
            {
                foreach (var item in Device_MainSockets)
                {
                    item.Close();
                }
            }

            Device_MainSockets = null;

            #region Device_Pending

            DeviceHost_Pending_Slim.MyWriteLock(list =>
        {
            foreach (var dev in list)
            {
                try
                {
                    dev.D.Disconnect();
                }
                catch (Exception)
                {
                }
            }
            list.Clear();
        });

            #endregion

            #region Devices

            DeviceHost_Slim.MyWriteLock(list =>
            {
                foreach (var g in list)
                {
                    try
                    {
                        g.Value.InternalComLayer.Close();
                    }
                    catch (Exception)
                    {
                    }
                }
                list.Clear();
            });

            #endregion

            #region Close Device Host Timer

            if (TimerManager_DeviceHost != null)
            {
                TimerManager_DeviceHost.Elapsed -= TimerManager_Device_Elapsed;
                TimerManager_DeviceHost.Stop();
                TimerManager_DeviceHost = null;
            }

            if (TimerRediscover != null)
            {
                TimerRediscover.Elapsed -= TimerRediscover_Elapsed;
                TimerRediscover.Stop();
                TimerRediscover = null;
            }

            #endregion

            // MBA-1012: release the session files, so a Start in the same process can reopen them
            // (they are held for append with FileShare.Read). The session itself stays open.
            DisposeJournal();
        }

        /*  MBA-1012 6c: once a minute the open session is closed when no logger has scanned for 24 h, and once an hour
            (and at start) the closed sessions whose samples are all confirmed and which closed 7 days ago are deleted. */
        private System.Threading.Timer _journalHousekeeping;
        private int _journalHousekeepingTicks;
        internal static readonly TimeSpan JournalHousekeepingEvery = TimeSpan.FromMinutes(1);
        internal const int JournalDeleteEveryTicks = 60;

        private void StartJournalHousekeeping(Journal.SessionJournal journal)
        {
            _journalHousekeeping?.Dispose();
            _journalHousekeepingTicks = 0;
            _journalHousekeeping = new System.Threading.Timer(_ => JournalHousekeeping(journal), null, JournalHousekeepingEvery, JournalHousekeepingEvery);
        }

        /// <summary>One housekeeping pass (the timer's; tests call it directly).</summary>
        internal void JournalHousekeeping(Journal.SessionJournal journal)
        {
            try
            {
                if (journal.CloseIfIdle())
                {
                    Libs.Trace.Tracer.Info("[Journal] session closed: no logger scanned for {0}", journal.IdleClose);
                }
                if (_journalHousekeepingTicks++ % JournalDeleteEveryTicks == 0)
                {
                    journal.DeleteRetiredSessions();
                }
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] housekeeping failed: {0}", ex.Message);
            }
        }

        private void DisposeJournal()
        {
            _journalHousekeeping?.Dispose();
            _journalHousekeeping = null;
            StopJournalFeed();
            var journal = MainEventsBus.Journal;
            MainEventsBus.Journal = null;
            try
            {
                journal?.Dispose();
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Journal] Dispose: {0}", ex.Message);
            }
        }

        private DeviceSettings Lookup4Settings(string name)
        {
            return LookupSettings(Dic_DeviceSettings, name);
        }

        /// <summary>
        /// The device settings named <paramref name="name"/>, or the defaults. A tunnel with no Name (null) gets the
        /// defaults too: a null key used to throw ArgumentNullException out of AddDevice_Pending_ComLayer (PR #87 review).
        /// </summary>
        internal static DeviceSettings LookupSettings(IDictionary<string, DeviceSettings> settings, string name)
        {
            DeviceSettings value;
            if (name != null && settings != null && settings.TryGetValue(name, out value) && value != null)
                return value;
            return new DeviceSettings();
        }

        public void AddDevice_Pending_ComLayer(ComLayer.IComLayer layer, string SN = "")
        {
            var deviceSettings = Lookup4Settings(layer.ParentTunnel.Name);

            var g = new Device.DeviceHostPending();

            g = new Device.DeviceHostPending()
            {
                D = new Device.HardwareDeviceHost(MainEventsBus, layer, deviceSettings.Clone())
            };
            DeviceHost_Pending_Slim.MyWriteLock(list =>
                    {
                        list.Add(g);
                    });

            //MainEventsBus.Fire_DeviceConnection(this, new Events.DeviceConnectionEventArgs(g.D));
        }

        public Task<Device.HardwareDeviceHost> GetDeviceAsync(string sn)
        {
            return Task.Run<Device.HardwareDeviceHost>(() => GetDevice(sn));
        }

        public Device.HardwareDeviceHost GetDevice(string sn)
        {
            Device.HardwareDeviceHost dev = null;

            DeviceHost_Slim.MyReadLock(list =>
            {
                list.TryGetValue(sn, out dev);
            });

            return dev;
        }

        #endregion

        #region Private methods

        /// <summary>
        /// Opens one discovered transport and hands it to the pending list. Returns false if it
        /// could not be opened, which for a rediscovery pass is the normal answer for a port
        /// something else already holds.
        /// </summary>
        [ExcludeFromCodeCoverage]
        private bool OpenDiscoveredTunnel(ComLayer.Tunnel t, string phase)
        {
            try
            {
                if (t.IsTcpClient())
                {
                    return OpenTcpInstrument(t, phase);
                }
                else if (!string.IsNullOrWhiteSpace(t.VisaResource))
                {
                    var visa = new ComLayer.VisaCom(t.VisaResource, t) { TimeoutMs = t.VisaTimeoutMs };
                    AddDevice_Pending_ComLayer(visa);
                    visa.Open();
                    Libs.Trace.Tracer.Info("[{0}] VISA resource {1} opened OK", phase, visa.ResolvedResourceName);
                }
                else if (t.GpibPrimaryAddress >= 0)
                {
                    var gpib = new ComLayer.GpibCom(t.GpibPrimaryAddress, t.GpibBoardIndex, t);
                    AddDevice_Pending_ComLayer(gpib);
                    gpib.Open();
                    Libs.Trace.Tracer.Info("[{0}] GPIB address {1} opened OK", phase, t.GpibPrimaryAddress);
                }
                else if (!string.IsNullOrEmpty(t.SerialPortName))
                {
                    var serialCom = new ComLayer.SerialCom(t.SerialPortName, t.SerialBaudRate, t.SerialTimeout, t);
                    AddDevice_Pending_ComLayer(serialCom);
                    serialCom.Open();
                    Libs.Trace.Tracer.Info("[{0}] Serial port {1} opened OK ({2} baud)", phase, t.SerialPortName, t.SerialBaudRate);
                }
                else
                {
                    return false;
                }

                return true;
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[{0}] FAILED to open {1}: {2}", phase, t.Name ?? "?", ex.Message);
                return false;
            }
        }

        /// <summary>
        /// The transports we are already holding, as a tunnel array shaped like the configured one,
        /// so <see cref="DiscoverTransportTunnels"/> can treat them as claimed and leave them alone.
        /// <para>
        /// A serial port we hold would fail to reopen anyway - Windows refuses a second open, even
        /// from the same process - so for serial this only saves a pointless probe. For GPIB and
        /// VISA it is load-bearing: enumeration does not open anything, so without this a
        /// rediscovery pass would add a second tunnel for an address that is already live.
        /// </para>
        /// <para>
        /// MBA-967: "would fail to reopen anyway" stopped being true on 2026-10-08. The logger was on
        /// the AUTO tunnel, whose tunnel says "AUTO" while the port it opened is COM6, so COM6 was never
        /// claimed and every pass probed it, kept out only by Windows refusing the open. When the
        /// adapter dropped, a probe got through and opened a second link to the same logger.
        /// </para>
        /// </summary>
        internal ComLayer.Tunnel[] CurrentlyHeldTransports()
        {
            var held = new List<ComLayer.Tunnel>();

            Action<ComLayer.IComLayer> take = (layer) =>
            {
                var t = HeldTransport(layer);
                if (t != null) held.Add(t);
            };

            DeviceHost_Pending_Slim.MyReadLock((list) =>
            {
                foreach (var pending in list) take(pending.D?.InternalComLayer);
            });

            DeviceHost_Slim.MyReadLock((dict) =>
            {
                foreach (var host in dict.Values) take(host?.InternalComLayer);
            });

            return held.ToArray();
        }

        /// <summary>
        /// MBA-967: what one held link claims, as a tunnel. For a serial link that is the port it
        /// actually opened, not the one its tunnel names: an AUTO tunnel says "AUTO", which claims
        /// nothing, while it holds a real COM port.
        /// </summary>
        internal static ComLayer.Tunnel HeldTransport(ComLayer.IComLayer layer)
        {
            var t = layer?.ParentTunnel;
            var serial = layer as ComLayer.SerialCom;
            if (serial == null || string.IsNullOrWhiteSpace(serial.PortName)) return t;

            return new ComLayer.Tunnel
            {
                Name = t?.Name ?? serial.Title,
                SerialPortName = serial.PortName.Trim(),
                SerialBaudRate = serial.BaudRate,
                SerialTimeout = serial.Timeout
            };
        }

        /// <summary>
        /// The serial ports that discovery must leave alone: every named port in
        /// <paramref name="claimed"/>. "AUTO" is not a port and claims nothing by itself - see
        /// <see cref="HeldTransport"/> for how the port an AUTO tunnel resolved to gets claimed.
        /// </summary>
        internal static List<string> ClaimedSerialPorts(IEnumerable<ComLayer.Tunnel> claimed)
        {
            return (claimed ?? Enumerable.Empty<ComLayer.Tunnel>())
                .Where(t => t != null
                         && !string.IsNullOrWhiteSpace(t.SerialPortName)
                         && !string.Equals(t.SerialPortName, "AUTO", StringComparison.OrdinalIgnoreCase))
                .Select(t => t.SerialPortName.Trim())
                .ToList();
        }

        /// <summary>
        /// MBA-967: closes the link of every identified device whose link has died underneath it, so
        /// its port is let go and the next rediscovery pass can find the instrument again.
        /// <para>
        /// A USB-serial adapter that drops ends .NET's serial event loop, and from then on
        /// <c>SerialPort.IsOpen</c> is false - but nothing is closed and no event is raised. Only
        /// pending devices were ever checked for that, so an identified one stayed in the device list
        /// with a dead link: it sent nothing, raised no alert, and on 2026-10-08 sat like that from
        /// 08:09 until the service was restarted at 10:26. Collected under the lock and closed after
        /// it, because closing raises the disconnection events.
        /// </para>
        /// </summary>
        /// <returns>How many links were closed.</returns>
        internal int ReleaseDeadLinks()
        {
            var dead = new List<Device.HardwareDeviceHost>();
            DeviceHost_Slim.MyReadLock(list =>
            {
                foreach (var host in list.Values)
                {
                    if (host != null && host.InternalComLayer != null && !host.IsConnected) dead.Add(host);
                }
            });

            // Counts what was closed, not what was found: a link replaced between the read lock and
            // here is no longer dead by the time ReleaseDeadLink looks, and it says so by returning false.
            var closed = 0;
            foreach (var host in dead)
            {
                try
                {
                    if (host.ReleaseDeadLink()) closed++;
                }
                catch (Exception ex)
                {
                    Libs.Trace.Tracer.Info("[LINK] SN={0}: closing the dead link threw: {1}", host.SN, ex.Message);
                }
            }

            return closed;
        }

        /// <summary>
        /// Looks for instruments that appeared since startup and brings them in. This is what makes
        /// unplugging a logger and plugging it back in recoverable without restarting the service
        /// (MBA-962 item 4).
        /// </summary>
        [ExcludeFromCodeCoverage]
        private void RediscoverTick()
        {
            // MBA-1071 (review of #166): a network logger set up on another station leaves this one first
            CloseUnlistedNetworkLinks();

            var held = CurrentlyHeldTransports();

            // MBA-1058: a network instrument is never discovered, only configured - so a configured one that is not
            // held (off at startup, or its link dropped and was released) is connected again here.
            OpenTcpInstruments(TcpTunnelsToReconnect(CurrentServerSettings.Tunnels, held), "RECONNECT");

            if (!CurrentServerSettings.AutoDiscoverTransports) return;

            // The configured tunnels stay claimed too, or a static tunnel that is merely closed at
            // this instant would be rediscovered and opened a second time.
            var claimed = new List<ComLayer.Tunnel>(CurrentServerSettings.Tunnels);
            claimed.AddRange(held);

            var found = DiscoverTransportTunnels(claimed.ToArray(), "REDISCOVER");
            if (found.Count == 0) return;

            Libs.Trace.Tracer.Info("[REDISCOVER] {0} new transport(s) appeared since startup.", found.Count);
            foreach (var t in found) OpenDiscoveredTunnel(t, "REDISCOVER");
        }

        /// <summary>
        /// MBA-1058: the configured network instrument tunnels with no link held to their address and port - the ones
        /// the next rediscovery pass connects. A link is held from the moment it opens (pending, not yet identified)
        /// until it is released as dead, so a unit is never dialled twice.
        /// </summary>
        internal static List<ComLayer.Tunnel> TcpTunnelsToReconnect(IEnumerable<ComLayer.Tunnel> configured, IEnumerable<ComLayer.Tunnel> held)
        {
            var heldEndpoints = new HashSet<string>(
                (held ?? Enumerable.Empty<ComLayer.Tunnel>()).Where(t => t != null && t.IsTcpClient()).Select(TcpEndpointKey),
                StringComparer.OrdinalIgnoreCase);

            return (configured ?? Enumerable.Empty<ComLayer.Tunnel>())
                .Where(t => t != null && t.IsTcpClient())
                .GroupBy(TcpEndpointKey, StringComparer.OrdinalIgnoreCase)
                .Select(g => g.First())
                .Where(t => !heldEndpoints.Contains(TcpEndpointKey(t)))
                .ToList();
        }

        /// <summary>
        /// MBA-1071 (review of #166): closes the link of every database network logger that is no longer in this
        /// station's list - it was set up on another station. A DAQ-9600 takes one client, so while this station kept the
        /// link the new station could never connect, and a logger on the office network never drops it by itself.
        /// Closing raises LayerClosed, which detaches the device (pending or identified) and journals the drop with the
        /// reason (MBA-1096). Collected under the locks, closed after them.
        /// </summary>
        /// <returns>How many links were closed.</returns>
        [ExcludeFromCodeCoverage]
        internal int CloseUnlistedNetworkLinks()
        {
            var configured = CurrentServerSettings?.Tunnels;
            var toClose = new List<ComLayer.TcpInstrumentCom>();
            Action<ComLayer.IComLayer> check = layer =>
            {
                var tcp = layer as ComLayer.TcpInstrumentCom;
                if (tcp != null && IsUnlistedNetworkLink(tcp.ParentTunnel, configured)) toClose.Add(tcp);
            };

            DeviceHost_Pending_Slim.MyReadLock(list =>
            {
                foreach (var pending in list) check(pending.D?.InternalComLayer);
            });
            DeviceHost_Slim.MyReadLock(dict =>
            {
                foreach (var host in dict.Values) check(host?.InternalComLayer);
            });

            foreach (var tcp in toClose)
            {
                var t = tcp.ParentTunnel;
                Libs.Trace.Tracer.Info("[RECONNECT] Network logger {0} ({1}) is no longer set up on this station - closing its link.",
                    Settings.DatabaseTunnels.MabaIdOf(t), TcpEndpointKey(t));
                try
                {
                    tcp.Close(UnlistedLinkCloseReason);
                }
                catch (Exception ex)
                {
                    Libs.Trace.Tracer.Info("[RECONNECT] Closing {0}: {1}", TcpEndpointKey(t), ex.Message);
                }
            }
            return toClose.Count;
        }

        /// <summary>MBA-1071: the reason journaled for a link closed by <see cref="CloseUnlistedNetworkLinks"/>.</summary>
        internal const string UnlistedLinkCloseReason = "no longer set up on this station";

        /// <summary>
        /// MBA-1071 (review of #166): true for the link of a database network logger whose address no configured network
        /// tunnel dials any more. Compared by address, not by tunnel object: a new list makes new tunnel objects for the
        /// loggers that stayed too. A VCT.json tunnel's link, or a link whose address is still configured (by a VCT.json
        /// tunnel or the logger's new DB tunnel), is kept.
        /// </summary>
        internal static bool IsUnlistedNetworkLink(ComLayer.Tunnel linkTunnel, IEnumerable<ComLayer.Tunnel> configured)
        {
            if (linkTunnel == null || !linkTunnel.IsTcpClient() || !Settings.DatabaseTunnels.IsFromDatabase(linkTunnel)) return false;
            var endpoint = TcpEndpointKey(linkTunnel);
            return !(configured ?? Enumerable.Empty<ComLayer.Tunnel>())
                .Any(t => t != null && t.IsTcpClient() && string.Equals(TcpEndpointKey(t), endpoint, StringComparison.OrdinalIgnoreCase));
        }

        internal static string TcpEndpointKey(ComLayer.Tunnel t)
        {
            return t.TcpClientAddress.Trim() + ":" + t.TcpClientPort.ToString(System.Globalization.CultureInfo.InvariantCulture);
        }

        /// <summary>
        /// MBA-1058: whether a failed connect is logged. The first failure and every 10th after it: with a 30 s pass, a
        /// unit left switched off writes one line every five minutes instead of 120 an hour.
        /// </summary>
        internal static bool LogTcpConnectFailure(int failuresInARow)
        {
            return failuresInARow == 1 || failuresInARow % 10 == 0;
        }

        /// <summary>
        /// Connects every given network instrument at the same time, so N units that are switched off cost one connect
        /// timeout, not N of them (PR #87 review). Waits for all of them before returning.
        /// </summary>
        [ExcludeFromCodeCoverage]
        private void OpenTcpInstruments(List<ComLayer.Tunnel> tunnels, string phase)
        {
            if (tunnels == null || tunnels.Count == 0) return;
            if (tunnels.Count == 1)
            {
                OpenTcpInstrument(tunnels[0], phase);
                return;
            }
            Task.WaitAll(tunnels.Select(t => Task.Run(() => OpenTcpInstrument(t, phase))).ToArray());
        }

        /// <summary>Connects one network instrument and hands the link to the pending list, where identification takes over.</summary>
        [ExcludeFromCodeCoverage]
        private bool OpenTcpInstrument(ComLayer.Tunnel t, string phase)
        {
            var key = TcpEndpointKey(t);
            var tcp = new ComLayer.TcpInstrumentCom(t.TcpClientAddress, t.TcpClientPort, t) { ConnectTimeoutMs = t.TcpConnectTimeoutMs };
            try
            {
                tcp.Open();
            }
            catch (Exception ex)
            {
                tcp.Dispose();
                var failures = _tcpConnectFailures.AddOrUpdate(key, 1, (_, n) => n + 1);
                NetworkLinkFailed(t, failures, ex.Message); // MBA-1096
                if (LogTcpConnectFailure(failures))
                    Libs.Trace.Tracer.Info("[{0}] Network instrument {1} ({2}) not reachable ({3} in a row): {4} - retrying every {5} s",
                        phase, key, t.Name ?? "?", failures, ex.Message, CurrentServerSettings.RediscoverIntervalSeconds);
                return false;
            }

            // MBA-1096: journaled before the device takes the link, so a link that drops at once is journaled in order
            int failedBefore;
            _tcpConnectFailures.TryGetValue(key, out failedBefore);
            NetworkLinkOpened(t, tcp, failedBefore);

            try
            {
                AddDevice_Pending_ComLayer(tcp);
            }
            catch (Exception ex)
            {
                // never leave a connected socket behind: an instrument that takes one SCPI client would stay blocked
                tcp.Close("could not be added: " + ex.Message); // MBA-1096: the reason the journal's drop gives
                tcp.Dispose();
                // MBA-1096 (review of #147): the connect ended the run of failures and was journaled with its count, so
                // the next connect does not repeat it, and the next failure starts a new run (and is journaled)
                int counted;
                _tcpConnectFailures.TryRemove(key, out counted);
                Libs.Trace.Tracer.Info("[{0}] Network instrument {1} ({2}) connected, but could not be added - link closed: {3}",
                    phase, key, t.Name ?? "?", ex.Message);
                return false;
            }

            int before;
            _tcpConnectFailures.TryRemove(key, out before);
            Libs.Trace.Tracer.Info("[{0}] Network instrument {1} ({2}) connected{3}", phase, key, t.Name ?? "?",
                before > 0 ? string.Format(" after {0} failed attempt(s)", before) : "");
            return true;
        }

        [ExcludeFromCodeCoverage]
        private void TimerRediscover_Elapsed(object sender, ElapsedEventArgs e)
        {
            // Same one-at-a-time guard as the device tick: a serial pass opens ports and waits for
            // *IDN?, and two overlapping passes would fight over the same candidate port.
            if (System.Threading.Interlocked.CompareExchange(ref _rediscoverRunning, 1, 0) != 0)
                return;

            try
            {
                RediscoverTick();
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[REDISCOVER] pass failed (will retry): {0}", ex.Message);
            }
            finally
            {
                System.Threading.Interlocked.Exchange(ref _rediscoverRunning, 0);
            }
        }

        /// <summary>
        /// Turns everything <see cref="ComLayer.TransportDiscovery"/> can find into tunnels, skipping
        /// anything the static configuration already covers.
        /// <para>
        /// A configured tunnel always wins: its VISA resource, GPIB address or serial port is left to
        /// it, so discovery can never open a second link to the same instrument.
        /// </para>
        /// </summary>
        [ExcludeFromCodeCoverage]
        private List<ComLayer.Tunnel> DiscoverTransportTunnels(ComLayer.Tunnel[] configured)
        {
            return DiscoverTransportTunnels(configured, "STARTUP");
        }

        /// <summary>
        /// As above, with the phase named in the log so a startup pass and a rediscovery pass can be
        /// told apart in `server.log` — they do the same work for entirely different reasons.
        /// </summary>
        [ExcludeFromCodeCoverage]
        private List<ComLayer.Tunnel> DiscoverTransportTunnels(ComLayer.Tunnel[] configured, string phase)
        {
            var discovered = new List<ComLayer.Tunnel>();

            try
            {
                var anyVisaConfigured = configured.Any(t => !string.IsNullOrWhiteSpace(t.VisaResource));
                var claimedGpib = new HashSet<int>(
                    configured.Where(t => t.GpibPrimaryAddress >= 0).Select(t => t.GpibPrimaryAddress));
                var claimedSerial = ClaimedSerialPorts(configured);

                Libs.Trace.Tracer.Info("[{0}] Discovering attached instruments...", phase);

                // A configured VISA entry may be a find expression rather than a literal resource, so
                // matching names is not reliable. If any USB tunnel is configured at all, that
                // configuration stands and USB discovery stays out of the way.
                if (!anyVisaConfigured)
                {
                    foreach (var usb in ComLayer.TransportDiscovery.DiscoverUsb())
                        discovered.Add(new ComLayer.Tunnel { Name = usb.Name, VisaResource = usb.VisaResource });
                }

                foreach (var gpib in ComLayer.TransportDiscovery.DiscoverGpib())
                {
                    if (claimedGpib.Contains(gpib.GpibPrimaryAddress)) continue;
                    discovered.Add(new ComLayer.Tunnel { Name = gpib.Name, GpibPrimaryAddress = gpib.GpibPrimaryAddress });
                }

                var probeable = ListProbeableSerialPorts();
                var answered = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (var serial in ComLayer.TransportDiscovery.DiscoverSerial(claimedSerial, probeable))
                {
                    RememberDiscoveredIdentity(serial.SerialPortName, serial.Identification, serial.UnitReply);
                    if (serial.SerialPortName != null) answered.Add(serial.SerialPortName);
                    discovered.Add(new ComLayer.Tunnel
                    {
                        Name = serial.Name,
                        SerialPortName = serial.SerialPortName,
                        SerialBaudRate = serial.SerialBaudRate,
                        SerialTimeout = 100
                    });
                }

                // review of #181: a port probed this pass that did not answer no longer holds the unit it held
                if (probeable != null)
                {
                    var claimedPorts = new HashSet<string>(claimedSerial ?? new List<string>(), StringComparer.OrdinalIgnoreCase);
                    foreach (var port in probeable.Where(p => !claimedPorts.Contains(p) && !answered.Contains(p)))
                        ForgetDiscoveredIdentity(port);
                }

                Libs.Trace.Tracer.Info("[{0}] Discovery added {1} tunnel(s).", phase, discovered.Count);
            }
            catch (Exception ex)
            {
                // Discovery is an optimisation, never a prerequisite: a failure here must not stop the
                // configured tunnels from opening.
                Libs.Trace.Tracer.Info("[{0}] Transport discovery failed (continuing with configured tunnels): {1}", phase, ex.Message);
            }

            return discovered;
        }

        /// <summary>
        /// The name of the connectionStrings entry to open the startup DB check with: the one
        /// VCT.json asks for, else REMOTE_DATABASE_URL, else null when neither is configured.
        /// Returning the name rather than the string keeps the connection string itself - which
        /// carries a password - out of every log line and exception message.
        /// </summary>
        /// <remarks>
        /// Takes the collection rather than reading ConfigurationManager itself so a test can hand
        /// it an empty one - the "nothing is configured" case is otherwise unreachable, because the
        /// test host's own App.config always defines REMOTE_DATABASE_URL.
        /// </remarks>
        internal static string ResolveDbSectionName(
            string preferredName, System.Configuration.ConnectionStringSettingsCollection configured)
        {
            if (!string.IsNullOrWhiteSpace(preferredName) && configured[preferredName] != null)
            {
                return preferredName;
            }

            return configured["REMOTE_DATABASE_URL"] != null ? "REMOTE_DATABASE_URL" : null;
        }

        /// <summary>
        /// The COM ports worth probing for an instrument: everything the OS reports except Bluetooth
        /// serial links, which are never instruments and can block for many seconds on open - probing
        /// the two on this bench stretched startup from a few seconds to 46.
        /// Returns null when the ports cannot be classified, which leaves discovery to probe them all.
        /// </summary>
        [ExcludeFromCodeCoverage]
        private List<string> ListProbeableSerialPorts()
        {
            try
            {
                var probeable = new List<string>();
                using (var searcher = new ManagementObjectSearcher("SELECT * FROM Win32_PnPEntity WHERE Name LIKE '%(COM%'"))
                {
                    foreach (ManagementObject obj in searcher.Get())
                    {
                        var name = obj["Name"]?.ToString();
                        if (string.IsNullOrEmpty(name)) continue;

                        var match = System.Text.RegularExpressions.Regex.Match(name, @"\(COM(\d+)\)");
                        if (!match.Success) continue;

                        if (name.IndexOf("Bluetooth", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            Libs.Trace.Tracer.Info("[Discovery] COM{0} is a Bluetooth link - not probed.", match.Groups[1].Value);
                            continue;
                        }

                        probeable.Add("COM" + match.Groups[1].Value);
                    }
                }
                return probeable;
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[Discovery] Could not classify serial ports ({0}); probing all of them.", ex.Message);
                return null;
            }
        }

        /// <summary>Device-name fragments that mark a COM port as a USB-to-serial adapter.</summary>
        internal static readonly string[] UsbToSerialKeywords =
            { "USB-to-Serial", "USB Serial", "FTDI", "CH340", "CP210", "Prolific" };

        /// <summary>
        /// Chooses the port an AUTO serial tunnel should open, given every COM port the OS reported.
        /// <para>
        /// Pure decision logic, deliberately separated from the WMI query in
        /// <see cref="DetectUsbToSerialPort"/> so it can be tested without hardware. The order is:
        /// drop anything another tunnel claims by name, prefer a USB-to-serial adapter, then fall back
        /// to the first non-Bluetooth port.
        /// </para>
        /// <para>
        /// The exclusion is what keeps AUTO off a port that already belongs to someone: the keyword
        /// list matches "Prolific", so without it the AUTO tunnel would take the PRODIGIT 3111's
        /// adapter and open it at its own 9600 instead of the load's 115200.
        /// </para>
        /// </summary>
        /// <param name="ports">Reported ports as portName -> device name, in the order the OS listed them.</param>
        /// <param name="excludePorts">Ports another tunnel claims by name; never returned.</param>
        /// <returns>The port to open, or null when nothing is suitable.</returns>
        internal static string SelectAutoSerialPort(
            IEnumerable<KeyValuePair<string, string>> ports,
            IEnumerable<string> excludePorts)
        {
            if (ports == null)
                return null;

            var excluded = excludePorts != null
                ? new HashSet<string>(excludePorts.Where(p => !string.IsNullOrWhiteSpace(p)).Select(p => p.Trim()),
                                      StringComparer.OrdinalIgnoreCase)
                : new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            var candidates = ports
                .Where(p => !string.IsNullOrWhiteSpace(p.Key) && !excluded.Contains(p.Key.Trim()))
                .ToList();

            foreach (var port in candidates)
            {
                var name = port.Value ?? "";
                if (UsbToSerialKeywords.Any(k => name.IndexOf(k, StringComparison.OrdinalIgnoreCase) >= 0))
                    return port.Key;
            }

            foreach (var port in candidates)
            {
                var name = port.Value ?? "";
                if (name.IndexOf("Bluetooth", StringComparison.OrdinalIgnoreCase) < 0)
                    return port.Key;
            }

            return null;
        }

        /// <summary>
        /// Auto-detects the COM port for an AUTO serial tunnel: asks WMI which ports exist, then
        /// applies <see cref="SelectAutoSerialPort"/>. Only the WMI query lives here — the choice
        /// itself is pure and unit-tested.
        /// </summary>
        /// <param name="excludePorts">Ports another tunnel already claims by name; never returned.</param>
        [ExcludeFromCodeCoverage]
        private string DetectUsbToSerialPort(List<string> excludePorts = null)
        {
            try
            {
                using (var searcher = new ManagementObjectSearcher("SELECT * FROM Win32_PnPEntity WHERE Name LIKE '%(COM%'"))
                {
                    var ports = new List<KeyValuePair<string, string>>(); // portName -> device name
                    foreach (ManagementObject obj in searcher.Get())
                    {
                        var name = obj["Name"]?.ToString();
                        if (string.IsNullOrEmpty(name)) continue;

                        // Extract COM port number from name like "Prolific USB-to-Serial Comm Port (COM9)"
                        var match = System.Text.RegularExpressions.Regex.Match(name, @"\(COM(\d+)\)");
                        if (!match.Success) continue;

                        var portName = "COM" + match.Groups[1].Value;
                        ports.Add(new KeyValuePair<string, string>(portName, name));
                        Libs.Trace.Tracer.Info("[AutoDetect] Found: {0} = {1}", portName, name);
                    }

                    if (excludePorts != null && excludePorts.Count > 0)
                    {
                        Libs.Trace.Tracer.Info("[AutoDetect] Excluded (claimed by a named tunnel): {0}",
                            string.Join(", ", excludePorts));
                    }

                    var selected = SelectAutoSerialPort(ports, excludePorts);
                    if (selected != null)
                    {
                        var deviceName = ports.First(p => p.Key == selected).Value;
                        Libs.Trace.Tracer.Info("[AutoDetect] Selected: {0} ({1})", selected, deviceName);
                    }
                    return selected;
                }
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[AutoDetect] WMI query failed: {0}", ex.Message);
            }
            return null;
        }

        [ExcludeFromCodeCoverage]
        private void DevicesSocket_Accpet_AsyncCallback(IAsyncResult ar)
        {
            try
            {
                //var _state = (Tuple<ComLayer.Tunnel, Socket>)ar.AsyncState;
                var _state = (Socket)ar.AsyncState;

                try
                {
                    var newSocket = _state.EndAccept(ar);
                    var s = new ComLayer.SocketCom(newSocket);
                    this.AddDevice_Pending_ComLayer(s);
                    s.Open();
                }
                catch
                {
                }

                _state.BeginAccept(new AsyncCallback(DevicesSocket_Accpet_AsyncCallback), _state);
            }
            catch
            {

            }
        }

        [ExcludeFromCodeCoverage]
        private Socket[] StartSockets(ComLayer.Tunnel tunnel, AsyncCallback acceptCallback)
        {
            var sockets = new List<Socket>();
            if (tunnel.Ports != null && tunnel.Ports.Length > 0)
            {
                foreach (var t in tunnel.Ports)
                {
                    try
                    {
                        //var ip = String.IsNullOrEmpty(tunnel.Address) ? IPAddress.Any : Dns.GetHostEntry(tunnel.Address).AddressList.FirstOrDefault();
                        var ip = String.IsNullOrEmpty(tunnel.Address) ? IPAddress.Any : Dns.GetHostEntry(tunnel.Address).AddressList.Where(a => a.AddressFamily == AddressFamily.InterNetwork).FirstOrDefault();

                        var ep = new IPEndPoint(ip, t);
                        var s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
                        s.Bind(ep);
                        s.Listen(tunnel.BacklogClients);
                        s.BeginAccept(new AsyncCallback(acceptCallback), new Tuple<ComLayer.Tunnel, Socket>(tunnel, s));
                        sockets.Add(s);
                    }
                    catch
                    {
                    }
                }
                return sockets.ToArray();
            }
            else
            {
                return new Socket[0];
            }
        }

        #endregion

        #region Timer Members

        List<Device.DeviceHostPending> _TempDeviceHost = new List<Device.DeviceHostPending>();

        /// <summary>0 when no device tick is running, 1 while one is. See TimerManager_Device_Elapsed.</summary>
        private int _deviceTickRunning;

        /// <summary>Long-running timer orchestration; validated in integration/manual runs.</summary>
        [ExcludeFromCodeCoverage]
        void TimerManager_Device_Elapsed(object sender, ElapsedEventArgs e)
        {
            if (TimerManager_DeviceHost == null)
                return;

            // One tick at a time. System.Timers.Timer fires again on a new thread whether or not the
            // previous callback has finished, and _TempDeviceHost is a shared field that each tick
            // Clear()s at the start and reads at the end. Overlapping ticks therefore raced: one tick
            // queued an identified device for promotion, a second cleared the list before the first
            // got to it, and the device was re-queued forever and never promoted - silently, since
            // nothing threw. A tick gets slow enough for this whenever a tunnel is answering slowly,
            // e.g. a GPIB address with no listener burning its timeout on every pass.
            if (System.Threading.Interlocked.CompareExchange(ref _deviceTickRunning, 1, 0) != 0)
            {
                Libs.Trace.Tracer.Info("[PENDING] Previous device tick still running - skipping this one.");
                return;
            }

            try
            {
                DeviceTick();
            }
            finally
            {
                System.Threading.Interlocked.Exchange(ref _deviceTickRunning, 0);
            }
        }

        /// <summary>The device timer's actual work. Only ever entered by one thread at a time.</summary>
        [ExcludeFromCodeCoverage]
        private void DeviceTick()
        {
            DateTime NowTime = DateTime.UtcNow;

            #region Pending

            bool ScanRemoved = true;
            try
            {
                _TempDeviceHost.Clear();
                DeviceHost_Pending_Slim.MyReadLock((list) =>
                {
                    Device.DeviceHostPending dev = null;
                    TimeSpan pendinHydra2lenceTime;
                    for (int i = list.Count - 1; i >= 0; i--)
                    {
                        dev = list[i];
                        if (!dev.D.IsConnected)
                        {
                            Libs.Trace.Tracer.Info(
                                "[PENDING] Dropping pending device (tunnel={0}, SN={1}): its link reports disconnected.",
                                dev.D.InternalComLayer?.ParentTunnel?.Name ?? "?",
                                dev.D.SN ?? "unset");
                            dev.D.Disconnect();
                            dev.Remove = true;
                        }
                        else
                        {
                            if (dev.D.SN == null)
                            {
                                DateTime? idnStartedUtc;
                                lock (_hardwareIdentificationLock)
                                {
                                    idnStartedUtc = _hardwareIdentificationStartedUtc;
                                }

                                if (DeferHardwareIdentificationPackets && !idnStartedUtc.HasValue)
                                {
                                    // Operator has not confirmed yet: do not send *IDN? / identification, do not disconnect for silence.
                                }
                                else
                                {
                                    DateTime silenceBaseline = dev.D.InternalComLayer.CreationTime;
                                    if (DeferHardwareIdentificationPackets && idnStartedUtc.HasValue)
                                    {
                                        silenceBaseline = dev.D.InternalComLayer.CreationTime > idnStartedUtc.Value
                                            ? dev.D.InternalComLayer.CreationTime
                                            : idnStartedUtc.Value;
                                    }

                                    pendinHydra2lenceTime = NowTime - silenceBaseline;

                                    // MBA-1149 (review of #190, round 3): a 34401A that answered *IDN? and waits for its
                                    // CAL:STR? answer is not silent - never drop it mid-wait (it ends within ~6 s anyway)
                                    if (pendinHydra2lenceTime > CurrentServerSettings.PendingDevice_MaximumSilence_TimeSpan
                                        && (dev.D as Device.HardwareDeviceHost)?.AwaitingCalibrationMessage != true)
                                    {
                                        dev.D.Disconnect();
                                        dev.Remove = true;
                                    }
                                    else
                                    {
                                        var hwPending = dev.D as Device.HardwareDeviceHost;
                                        var idPacket = hwPending?.DeviceSettings?.IdentificationPacket
                                            ?? CurrentServerSettings.DeviceSettings?.FirstOrDefault()?.IdentificationPacket;
                                        if (hwPending != null && hwPending.HoldIdentificationQuery())
                                        {
                                            // MBA-1149: a 34401A's CAL:STR? answer is awaited; another *IDN? would cancel it
                                        }
                                        else if (idPacket == null)
                                        {
                                            Libs.Trace.Tracer.Info(
                                                "[PENDING] No IdentificationPacket (check DeviceSettings / JSON). Tunnel={0}, SN unset.",
                                                dev.D.InternalComLayer?.ParentTunnel?.Name ?? "?");
                                        }
                                        else
                                        {
                                            Libs.Trace.Tracer.Info(
                                                "[PENDING] Sending identification to pending device (tunnel={0}, defer={1})",
                                                dev.D.InternalComLayer?.ParentTunnel?.Name ?? "?",
                                                DeferHardwareIdentificationPackets);
                                            dev.D.SendPacket(idPacket);
                                        }
                                    }
                                }
                            }
                            else
                            {
                                dev.Remove = true;
                                //look for another device in _TempDeviceHost with the same SN
                                for (int j = 0; j < _TempDeviceHost.Count; j++)
                                {
                                    if (_TempDeviceHost[j].D.SN == dev.D.SN)
                                    {
                                        if (_TempDeviceHost[j].D.IdentificationDate < dev.D.IdentificationDate)
                                        {
                                            _TempDeviceHost[j] = dev;
                                        }

                                        dev = null;
                                        break;
                                    }
                                }
                                if (dev != null)
                                {
                                    _TempDeviceHost.Add(dev);
                                }
                            }
                        }
                        ScanRemoved = ScanRemoved || dev == null || dev.Remove;
                    }
                });
            }
            catch (Exception ex)
            {
                Libs.Trace.Tracer.Info("[PENDING] Timer pending-device pass failed: {0}", ex.Message);
            }

            try
            {
                #region Remove closed (Parallel)

                if (ScanRemoved)
                {
                    DeviceHost_Pending_Slim.MyWriteLock((list) =>
                    {
                        for (int i = list.Count - 1; i >= 0; i--)
                        {
                            if (list[i].Remove)
                            {
                                list[i].Remove = false;
                                list.RemoveAt(i);
                            }
                        }
                    });
                }
                #endregion
            }

            catch
            {
            }

            #endregion

            #region Device timer

            try
            {
                // MBA-967: before anything is promoted, so a device that comes back on a new link is
                // handed to a host that has already let go of the dead one.
                ReleaseDeadLinks();

                Device.HardwareDeviceHost _DeviceHost = null;
                foreach (var newPending in _TempDeviceHost)
                {
                    _DeviceHost = null;
                    DeviceHost_Slim.MyReadLock(list =>
                    {
                        list.TryGetValue(newPending.D.SN, out _DeviceHost);
                    });

                    // MBA-1012 PR 5: the session's setup back, or the logger held stopped when it was removed
                    // from the session - before its BL starts or its link is set up again below.
                    try
                    {
                        (_DeviceHost ?? newPending.D as HardwareDeviceHost)?.ApplyJournalOnIdentification();
                    }
                    catch (Exception ex)
                    {
                        Libs.Trace.Tracer.Info("[Journal] #{0} the session's setup was not checked: {1}", newPending.D.SN, ex.Message);
                    }

                    //for exists device, update ComLayer
                    if (_DeviceHost != null)
                    {
                        _DeviceHost.InitSessions(newPending.D as HardwareDeviceHost);
                        newPending.D.ReplaceComLayer(null);
                    }

                    else
                    {
                        _DeviceHost = (HardwareDeviceHost)newPending.D;
                        DeviceHost_Slim.MyWriteLock(list =>
                        {
                            list.TryAdd(_DeviceHost.SN, _DeviceHost);
                        });

                        _DeviceHost.InitSessions();
                    }
                    var _connectionEventArgs = new Events.DeviceConnectionEventArgs(_DeviceHost);
                    MainEventsBus.Fire_DeviceConnection(this, _connectionEventArgs);

                    // MBA-1107: the MABA id the browsers name this logger by, once its BL claimed it (its family
                    // decides between several ids) and before its first scan is journaled.
                    if (_connectionEventArgs.Handled) LearnLoggerIdFromClients(_DeviceHost, "identified");

                    if (!_connectionEventArgs.Handled)
                    {
                        // No BL core claimed it. Say so: otherwise an SN that matches no
                        // DeviceIdToken - or a module missing from ComServerSettings.Modules - looks
                        // exactly like a device that answered *IDN? and then silently went away.
                        Libs.Trace.Tracer.Info(
                            "[PENDING] No BL module claimed SN='{0}' (tunnel={1}) - disconnecting it. " +
                            "Check the BLCore DeviceIdToken against this SN, and that the module is listed " +
                            "in Settings/ComServerSettings.json.",
                            _DeviceHost.SN,
                            _DeviceHost.InternalComLayer?.ParentTunnel?.Name ?? "?");
                        _connectionEventArgs.Device.Disconnect();
                    }
                    else
                    {
                        //for new device, add to list

                    }
                }

                #region DeviceHost start internal timers (Parallel)

                DeviceHost_Slim.MyReadLock(list =>
                {
                    Parallel.ForEach(list, item =>
                    {
                        item.Value.Timer();
                    });
                });
                WSDeviceHost_Slim.MyReadLock(list =>
                {
                    Parallel.ForEach(list, item =>
                    {
                        item.Value.Timer();
                    });
                });

                // MBA-485 AC5/AC6: per-device data-timeout / restore watchdog.
                CheckDataTimeouts(NowTime);
                #endregion
            }
            catch (Exception ex)
            {
                // Was a bare catch: a device could answer *IDN?, fail to promote, and vanish without
                // a single line of explanation. Whatever goes wrong here, say what it was.
                Libs.Trace.Tracer.Info("[PENDING] Device promotion pass failed: {0}: {1}",
                    ex.GetType().Name, ex.Message);
            }

            #endregion


            var t = TimerManager_DeviceHost;

            if (t != null)
            {
                t.Start();
            }
        }

        #endregion
    }
}
