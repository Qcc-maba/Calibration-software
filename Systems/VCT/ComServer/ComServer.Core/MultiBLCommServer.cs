using Maba.VCT.Core.Device;
using Maba.VCT.CommServer.BL.HydraDevices.Settings;
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Text;
using System.Threading.Tasks;

namespace Maba.VCT.CommServer.Core
{
    public class MultiBLCommServer
    {
        #region members

        private CommonBL.IBLCore[] _BlCores = null;

        // MBA-1071: re-reads the network loggers set up on this station, see StartNetworkLoggerRefresh
        private System.Threading.Timer _networkLoggerRefresh;
        private int _networkLoggerRefreshRunning;
        private EventHandler<string> _onEmailChanged;
        // MBA-1113: one sign-in reload at a time (see ReloadForSignIn)
        private readonly object _signInReloadGate = new object();
        // one per Start; Stop closes it, and a load still running after that changes nothing (NetworkLoggerLoads.Close)
        private VCT.Core.Settings.NetworkLoggerLoads _networkLoads;
        // MBA-1096: hands each network-logger list to the VCT server's journal; removed by StopNetworkLoggers
        private Action<VCT.Core.Settings.NetworkLoggerList> _onNetworkLoggersChanged;

        #endregion

        #region properties

        public Settings.ComServerSettings CurrentSettings { get; set; }
        //public DIGI.APIProtocol.Settings.DigiSettings Settings4DigiServer { get; set; }
        public VCT.Core.Settings.VCTSettings Settings4VCTServer { get; set; }
        //public DIGI.APIProtocol.DigiGatewayCore DigiGatewayCore { get; private set; }
        public VCT.Core.ServerCore VCTServer { get; private set; }

        #endregion

        #region Events 

        public delegate void NewDeviceConnectedDelegate(object o, VCT.Core.Events.DeviceConnectionEventArgs e);
        public event NewDeviceConnectedDelegate NewDeviceConnected;

        #endregion

        #region public methods

        /// <param name="deferHardwareIdentificationUntilEnabled">
        /// When true (interactive console host), pending devices do not get *IDN? until <see cref="EnableHardwareIdentification"/> is called after operator OK.
        /// </param>
        public void Start(bool deferHardwareIdentificationUntilEnabled = false)
        {
            Console.ForegroundColor = ConsoleColor.Blue;
            VCT.Libs.Trace.Tracer.Info("CommServer - Starting....");
            Console.ForegroundColor = ConsoleColor.Gray;

            #region VCT

            // a second Start without a Stop: retire the previous sign-in handler, refresh timer and load state first
            StopNetworkLoggers();
            var loads = _networkLoads = CalibratorLoggerSettingsFromDb.CreateNetworkLoads();

            this.Settings4VCTServer = VCT.Core.Settings.VCTSettings.Read();
            // MBA-1071: this station's network loggers; MBA-1129: serial tunnels stay as VCT.json has them
            CalibratorLoggerSettingsFromDb.LoadNetworkLoggersAtStartup(this.Settings4VCTServer, loads);

            /*  At this point nobody has signed in yet - the ComServer starts before the browser
                does - so the measurement config load below falls back to App.config and usually finds nothing.
                When the web app announces the signed-in calibrator it is run again for that
                user. HardwareBL_Settings.Read() is a process-wide singleton, so a later load is
                seen by everything that reads it from then on, and a live logger whose family the
                reload changed is re-initialised with it (MBA-1113, see ReloadForSignIn). */
            // kept in a field so Stop() can unsubscribe it: CalibratorSession is process-wide, and a service
            // stopped and started in the same process must not leave this instance reloading on every sign-in
            /*  MBA-1113 (review of app #314): EmailChanged is raised on the WebSocket's receive thread, while the
                web app's message is still being handled, and the reload opens two SQL connections one after the
                other. With SQL slow or unreachable (15 s connect timeout each) that held the socket for up to
                ~30 s: the page's journal Subscribe, GetEvents and any Start/Stop waited behind it and timed out.
                The reload now runs on a pool thread; one at a time, so two quick sign-ins do not overlap. Each
                reads CalibratorSession.Email when it runs, so the last one leaves the latest calibrator loaded.
                The 30 s network-logger refresh already runs these loads off the receive thread.
                Running in the background, the reload can finish after the page has configured the logger, so the
                web-config stamp is taken here, still on the receive thread, before the next message is read - and
                before the message that carried the address applies its own configuration, since WebSocketDeviceHost
                records the address first (review of CS #150): a field the page set after it keeps the page's value
                (review of app #314, re-check). */
            _onEmailChanged = (sender, email) =>
            {
                if (loads.IsClosed) return; // Stop() ran; a sign-in that raced it changes nothing
                var signedInAt = HardwareBL_Settings.CurrentWebConfigStamp;
                System.Threading.ThreadPool.QueueUserWorkItem(_ => ReloadForSignIn(loads, email, signedInAt));
            };
            Maba.VCT.Common.CalibratorSession.EmailChanged += _onEmailChanged;
            StartNetworkLoggerRefresh(loads);

            // Override the per-family measurement config (scan rate / interval / channels) with what
            // the coordinator saved for this station's masters (dbo.AssignMeasurmentDevicesToCalibrator).
            // Must run BEFORE the BL modules start, since BaseBLCore.Start caches HardwareBL_Settings.Read().
            CalibratorDeviceConfigFromDb.TryApplyToHardwareSettings(HardwareBL_Settings.Read());

            Console.ForegroundColor = ConsoleColor.Green;
            VCT.Libs.Trace.Tracer.Info("VCT Server Starting.");
            Console.ForegroundColor = ConsoleColor.Gray;

            if (this.Settings4VCTServer != null)
            {
                if (this.Settings4VCTServer.Tunnels == null || this.Settings4VCTServer.Tunnels.Length == 0)
                {
                    VCT.Libs.Trace.Tracer.Info("VCT Server Enabled without Tunnels.");
                }
                else
                {
                    VCT.Libs.Trace.Tracer.Info("-- Starting VCT Server...");

                    try
                    {
                        //VCT server
                        VCTServer = new VCT.Core.ServerCore();
                        VCTServer.MainEventsBus.DeviceOnIncomingEvent += VCT_MainEventsBus_DeviceOnIncomingEvent;
                        VCTServer.MainEventsBus.DeviceConnnection += VCT_MainEventsBus_DeviceConnnection;
                        VCTServer.MainEventsBus.WebsocketDeviceConnnection += MainEventsBus_WebsocketDeviceConnnection;
                        VCTServer.MainEventsBus.AutoHandleNewDevices = true;
                        VCTServer.DeferHardwareIdentificationPackets = deferHardwareIdentificationUntilEnabled;
                        // MBA-1096: the station journal records the network-logger list. Subscribed first, then the list
                        // as it stands, so no change falls between; ServerCore ignores a list older than one it has.
                        var server = VCTServer;
                        _onNetworkLoggersChanged = server.NetworkLoggersChanged;
                        loads.Changed += _onNetworkLoggersChanged;
                        server.NetworkLoggersChanged(loads.Current);
                        VCTServer.Start(Settings4VCTServer);

                        VCT.Libs.Trace.Tracer.Info("-- VCT Started!");

                        VCT.Libs.Trace.Tracer.Info("-- >VCT Tunnels");
                        for (int i = 0; i < this.Settings4VCTServer.Tunnels.Length; i++)
                        {
                            var t = this.Settings4VCTServer.Tunnels[i];
                            VCT.Libs.Trace.Tracer.Info("-- -- >#{0} [{1}]", i, t.Name);
                            VCT.Libs.Trace.Tracer.Info("-- -- ----Address : {0}", t.Address ?? "");
                            // Serial/GPIB tunnels have no Ports (null) — guard so the diagnostic print does not
                            // throw a NullReferenceException that gets mislogged as "VCT Failed to start".
                            var portsText = t.Ports == null ? "(none)" : String.Concat(t.Ports.Select(p => p.ToString() + ','));
                            if (t.GpibPrimaryAddress >= 0) portsText = "GPIB PAD " + t.GpibPrimaryAddress;
                            else if (!string.IsNullOrEmpty(t.SerialPortName)) portsText = "serial " + t.SerialPortName;
                            VCT.Libs.Trace.Tracer.Info("-- -- ----Ports : {0}", portsText);
                        }

                        VCT.Libs.Trace.Tracer.Info();

                        VCT.Libs.Trace.Tracer.Info("-- >VCT Device Settings");

                        if (this.Settings4VCTServer.DeviceSettings != null && this.Settings4VCTServer.DeviceSettings.Length > 0)
                        {
                            for (int i = 0; i < this.Settings4VCTServer.DeviceSettings.Length; i++)
                            {
                                VCT.Libs.Trace.Tracer.Info("-- -- >VCT DeviceSettings #{0} [{1}]", i, this.Settings4VCTServer.DeviceSettings[i].SettingsName);
                            }
                            VCT.Libs.Trace.Tracer.Info();
                        }
                    }
                    catch (System.Exception e)
                    {
                        VCT.Libs.Trace.Tracer.Info("VCT Failed to start !", e);
                    }
                }

                VCT.Libs.Trace.Tracer.Info();
            }

            #endregion

            #region Modules

            CurrentSettings = Settings.ComServerSettings.Read();

            if (CurrentSettings.Modules != null && CurrentSettings.Modules.Length > 0)
            {
                Console.ForegroundColor = ConsoleColor.Green;
                VCT.Libs.Trace.Tracer.Info("->Multi CommServer Modules:");
                Console.ForegroundColor = ConsoleColor.Gray;

                var _list = new List<CommonBL.IBLCore>();
                foreach (var m in CurrentSettings.Modules)
                {
                    CommonBL.IBLCore loaded = null;
                    try
                    {
                        loaded = Activator.CreateInstance(m.AssemblyName, m.TypeName).Unwrap() as CommonBL.IBLCore;
                        if (loaded == null)
                        {
                            VCT.Libs.Trace.Tracer.Info("- Failed! Module does not implement IBLCore or activation returned null (Type={0}).", m.TypeName);
                            continue;
                        }

                        _list.Add(loaded);
                    }
                    catch (Exception e)
                    {
                        VCT.Libs.Trace.Tracer.Info("- Failed!");
                        VCT.Libs.Trace.Tracer.Info("-- ----Exception : {0} : {1}", e.GetType().Name, e.Message);
                        continue;
                    }

                    try
                    {
                        loaded.Start(VCTServer);
                    }
                    catch (Exception e)
                    {
                        VCT.Libs.Trace.Tracer.Exception("Failed to run ComServer", e);
                    }
                }

                _BlCores = _list.ToArray();

                VCT.Libs.Trace.Tracer.Info();
            }
            else
            {
                VCT.Libs.Trace.Tracer.Info("->Multi CommServer :: No Modules were found!");
            }

            #endregion

            Console.ForegroundColor = ConsoleColor.Blue;
            VCT.Libs.Trace.Tracer.Info();
            VCT.Libs.Trace.Tracer.Info("CommServer was Started!");
            Console.ForegroundColor = ConsoleColor.Gray;
        }

        /// <summary>After operator confirmation in console mode — starts *IDN? / identification polling for pending hardware.</summary>
        public void EnableHardwareIdentification()
        {
            VCTServer?.EnableHardwareIdentification();
        }

        /// <summary>
        /// MBA-1113: re-reads the station configuration for a newly signed-in calibrator. Runs on a pool thread, never
        /// on the WebSocket's receive thread (see Start), one at a time; it must never throw, since nothing on a pool
        /// thread would catch it and an unhandled exception there ends the process. <paramref name="signedInAt"/> is
        /// <see cref="HardwareBL_Settings.CurrentWebConfigStamp"/> when the sign-in arrived: a family the web app
        /// configured after it keeps the page's setup (review of app #314).
        /// </summary>
        private void ReloadForSignIn(VCT.Core.Settings.NetworkLoggerLoads loads, string email, long signedInAt)
        {
            lock (_signInReloadGate)
            {
                if (loads.IsClosed) return; // Stop() ran while this waited
                try
                {
                    VCT.Libs.Trace.Tracer.Info("[DB->HW] Reloading station configuration for {0}.", email);
                    /*  MBA-1129: a sign-in used to apply the calibrator's saved COM port here, after the serial ports
                        were already open, so it changed nothing but the port rediscovery skipped. Gone with the saved
                        port. The network loggers are this station's (MBA-1071), so a sign-in does not reload them. */
                    /*  MBA-1113 (review of CS #150): a logger may already be programmed or scanning - a Start can come
                        while this reload waits on SQL - and its readings are mapped by index into the live channel
                        list, so changing that list under it reports readings on the wrong channels. A family this
                        changes is re-initialised exactly as a web LoggerConfiguration's change is: ServerCore marks
                        the live device and re-inits it on its next tick, not on this thread. Requested as soon as
                        that family is written, not after the other families' queries (round 2): those can take up
                        to their command timeout. */
                    var bus = VCTServer?.MainEventsBus;
                    var changed = CalibratorDeviceConfigFromDb.TryApplyToHardwareSettings(
                        HardwareBL_Settings.Read(), signedInAt, () => loads.IsClosed,
                        family => bus?.Fire_LiveHardwareReconfigured(this,
                            new VCT.Core.Events.LiveHardwareReconfiguredEventArgs(family, "sign-in reload from the database")));

                    VCT.Libs.Trace.Tracer.Info("[DB->HW] Reload done; re-initialising {0}.",
                        changed.Count == 0 ? "nothing" : string.Join(", ", changed));
                }
                catch (Exception ex)
                {
                    // a failed reload must never take the server down
                    VCT.Libs.Trace.Tracer.Info("[DB->HW] Reload for {0} failed: {1}", email, ex.Message);
                }
            }
        }

        /// <summary>
        /// MBA-1071 (review of #129): a logger's setup is saved in the app while the station runs, and a save sends the
        /// station nothing. So the list of network loggers set up on this station is re-read every rediscovery interval
        /// (30 s by default): a logger saved here is dialled on the next pass after that, without a restart, and one saved
        /// on another station leaves this station's list.
        /// One small query per interval; quiet unless the list changes.
        /// </summary>
        private void StartNetworkLoggerRefresh(VCT.Core.Settings.NetworkLoggerLoads loads)
        {
            var seconds = this.Settings4VCTServer?.RediscoverIntervalSeconds ?? 0;
            if (seconds <= 0)
            {
                VCT.Libs.Trace.Tracer.Info("[DB->HW] Rediscovery is off; network loggers are read only at startup and sign-in.");
                return;
            }

            var period = TimeSpan.FromSeconds(seconds);
            _networkLoggerRefresh = new System.Threading.Timer(_ =>
            {
                if (loads.IsClosed) return;
                if (System.Threading.Interlocked.Exchange(ref _networkLoggerRefreshRunning, 1) == 1) return;
                try
                {
                    CalibratorLoggerSettingsFromDb.RefreshNetworkLoggers(this.Settings4VCTServer, loads);
                }
                catch (Exception ex)
                {
                    VCT.Libs.Trace.Tracer.Info("[DB->HW] Network logger refresh failed: {0}", ex.Message);
                }
                finally
                {
                    System.Threading.Interlocked.Exchange(ref _networkLoggerRefreshRunning, 0);
                }
            }, null, period, period);
        }

        /// <summary>
        /// MBA-1071 (review of #129): retires this start's sign-in handler, refresh timer and network-logger state.
        /// Nothing is waited for. A sign-in reload or refresh already running keeps its query, but its result goes
        /// through the closed <see cref="VCT.Core.Settings.NetworkLoggerLoads"/>, which ignores it under the same lock
        /// that guards the tunnels, so after this returns the network tunnels are no longer changed.
        /// </summary>
        private void StopNetworkLoggers()
        {
            if (_onEmailChanged != null)
            {
                Maba.VCT.Common.CalibratorSession.EmailChanged -= _onEmailChanged;
                _onEmailChanged = null;
            }

            if (_networkLoads != null && _onNetworkLoggersChanged != null)
            {
                _networkLoads.Changed -= _onNetworkLoggersChanged;
            }
            _onNetworkLoggersChanged = null;

            _networkLoads?.Close();
            _networkLoads = null;

            _networkLoggerRefresh?.Dispose();
            _networkLoggerRefresh = null;
        }

        public void Stop()
        {
            StopNetworkLoggers();

            if (_BlCores != null)
            {
                foreach (var item in _BlCores)
                {
                    if (item == null) continue;
                    try
                    {
                        item.Stop();
                    }
                    catch (Exception e)
                    {
                        VCT.Libs.Trace.Tracer.Exception("Failed to stop BL module", e);
                    }
                }

                _BlCores = null;
            }

            if (VCTServer != null)
            {
                VCTServer.MainEventsBus.DeviceOnIncomingEvent -= VCT_MainEventsBus_DeviceOnIncomingEvent;
                VCTServer.MainEventsBus.DeviceConnnection -= VCT_MainEventsBus_DeviceConnnection;
                VCTServer.MainEventsBus.WebsocketDeviceConnnection -= MainEventsBus_WebsocketDeviceConnnection;
                VCTServer.Stop();
                VCTServer = null;
            }
        }

        #endregion


        #region VCT core events

        private void MainEventsBus_WebsocketDeviceConnnection(object o, VCT.Core.Events.DeviceConnectionEventArgs e)
        {
            if (_BlCores != null && e.Device.IsConnected)
            {
                foreach (var bl in _BlCores)
                {
                    bl.OnWebSocketDeviceConnetion(e.Device as WebSocketDeviceHost);
                }
            }
        }


        private void VCT_MainEventsBus_DeviceConnnection(object o, VCT.Core.Events.DeviceConnectionEventArgs e)
        {
            if (NewDeviceConnected != null)
            {
                NewDeviceConnected(o, e);
            }

            if (_BlCores != null && e.Device.IsConnected)
            {
                foreach (var bl in _BlCores)
                {
                    if (bl.OnDeviceConnetion(e.Device as HardwareDeviceHost))
                    {
                        e.Handled = true;
                        break;
                    }
                }
            }
        }

        private void VCT_MainEventsBus_DeviceOnIncomingEvent(object o, VCT.Core.Events.DeviceEventArgs e)
        {

            if (_BlCores != null && e.Device.IsConnected)
            {
                foreach (var bl in _BlCores)
                {
                    bl.OnEvent(e);
                }
            }
        }

        #endregion
    }
}
