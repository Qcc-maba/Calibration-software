using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Maba.VCT.Core.Events
{
    public class EventsBus
    {
        #region properties

        public bool AutoHandleNewDevices { get; set; } = false;

        /// <summary>
        /// MBA-1012: the station's session journal, set by ServerCore.Start. Null in tests and tools,
        /// where every journal call on a device host does nothing.
        /// </summary>
        public Journal.SessionJournal Journal { get; set; }
        #endregion

        #region events

        public delegate void DeviceConnnectionDelegate(object o, Events.DeviceConnectionEventArgs e);
        public event DeviceConnnectionDelegate DeviceConnnection;

        public delegate void WebsocketDeviceConnnectionDelegate(object o, Events.DeviceConnectionEventArgs e);
        public event WebsocketDeviceConnnectionDelegate WebsocketDeviceConnnection;

        public delegate void DeviceUnIdentifyConnnectionDelegate(object o, DeviceConnectionEventArgs e);
        public event DeviceUnIdentifyConnnectionDelegate DeviceUnIdentifyConnnection;

        public delegate void DeviceEventDelegate(object o, Events.DeviceEventArgs e);
        public event DeviceEventDelegate DeviceOnIncomingEvent;

        public delegate void DeviceAlertDelegate(object o, Events.DeviceAlertEventArgs e);
        /// <summary>MBA-962: raised by a device's BL for a fault only the BL can see (see DeviceAlertEventArgs).</summary>
        public event DeviceAlertDelegate DeviceAlert;

        public delegate void LiveHardwareReconfiguredDelegate(object o, Events.LiveHardwareReconfiguredEventArgs e);
        /// <summary>MBA-974: raised when a live WS config message actually changed a device's channels/rate/interval.</summary>
        public event LiveHardwareReconfiguredDelegate LiveHardwareReconfigured;

        #endregion

        #region Firing events methods

        public void Fire_OnIncomingEvent(object o, Events.DeviceEventArgs e)
        {
            if (DeviceOnIncomingEvent != null)
            {
                DeviceOnIncomingEvent(o, e);
            }
        }

        /// <summary>
        /// Fired for identified devices only (on first connection, re-connection and close)
        /// </summary>
        public void Fire_DeviceConnection(object o, DeviceConnectionEventArgs e)
        {
            if (DeviceConnnection != null)
            {
                DeviceConnnection(o, e);
            }

            if (e.Device.IsConnected && AutoHandleNewDevices)
            {
                e.Handled = true;
            }
        }

        public void Fire_WebSocketConnection(object o, DeviceConnectionEventArgs e)
        {
            if (e == null || e.Device == null) return;

            if (WebsocketDeviceConnnection != null)
            {
                WebsocketDeviceConnnection(o, e);
            }

            if (e.Device.IsConnected && AutoHandleNewDevices)
            {
                e.Handled = true;
            }
        }


        /// <summary>
        /// MBA-962. Deliberately does nothing when no one is listening: a BL raising an alert on a
        /// host with no ServerCore attached (tests, GUIMonitor before it subscribes) must not throw
        /// into the middle of a measurement loop.
        /// </summary>
        public void Fire_DeviceAlert(object o, DeviceAlertEventArgs e)
        {
            if (e == null || e.Device == null) return;

            if (DeviceAlert != null)
            {
                DeviceAlert(o, e);
            }
        }

        public void Fire_UnIdentifiedConnection(object o, DeviceConnectionEventArgs e)
        {
            if (DeviceUnIdentifyConnnection != null)
            {
                DeviceUnIdentifyConnnection(o, e);
            }
        }

        /// <summary>
        /// MBA-974. Deliberately does nothing when no one is listening, matching Fire_DeviceAlert -
        /// a WebSocketDeviceHost with no ServerCore attached (tests) must not throw here.
        /// </summary>
        public void Fire_LiveHardwareReconfigured(object o, LiveHardwareReconfiguredEventArgs e)
        {
            if (e == null || string.IsNullOrWhiteSpace(e.FamilyKey)) return;

            if (LiveHardwareReconfigured != null)
            {
                LiveHardwareReconfigured(o, e);
            }
        }

        #endregion
    }
}
