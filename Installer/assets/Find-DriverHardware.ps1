# Lists the connected hardware that needs an NI driver (MBA-1131). setup.iss runs it after the files
# are copied, and only when NI-VISA or NI-488.2 is missing, to decide whether to install that driver
# without asking.
#
# One line per device in -OutFile, pipe-separated:
#   USBTMC|<name>|<PnP device id>|<Device Manager error code>
#   GPIB|<name>|<PnP device id>|<Device Manager error code>
#   ERROR|<message>
# Error code 28 is "no driver installed"; 0 means the device already has one.
#
# USBTMC is recognised by its USB class (FE/03 - Keysight EDU-X, Siglent SDG6052X and GW Instek
# DAQ-9600 all report it), not by vendor, so an instrument added later is covered too. The class is
# in the device's compatible IDs, which Windows records before any driver is installed.
#
# GPIB means a National Instruments adapter: USB vendor 3923 with a known GPIB product id (the
# GPIB-USB-HS+ on the bench is 7618), or any NI USB/PCI device whose name says GPIB. NI's vendor id
# alone is not enough: it also covers NI's DAQ hardware, which NI-488.2 does nothing for.
#
# Only present devices count: Win32_PnPEntity holds no unplugged ones. The query selects three
# columns and reads the IDs from the registry, because asking WMI for CompatibleID took 13-15 s on a
# dev laptop; this way it is about 7 s there.
#
# Never throws, always exits 0: a failure here must not stop a station install. It becomes an ERROR
# line instead.

param([Parameter(Mandatory = $true)][string]$OutFile)

$gpibUsbProductIds = @(
    '702A',   # GPIB-USB-B
    '709B',   # GPIB-USB-HS
    '7618'    # GPIB-USB-HS+ (docs/devices/electronics/Datron-9100/README.md)
)

function Get-DriverHardwareKind([string[]]$Ids, [string]$Name) {
    foreach ($id in $Ids) {
        if ($id -match '^USB\\Class_FE&SubClass_03') { return 'USBTMC' }
    }
    foreach ($id in $Ids) {
        if ($id -match '^USB\\VID_3923&PID_([0-9A-F]{4})' -and $gpibUsbProductIds -contains $Matches[1]) { return 'GPIB' }
    }
    foreach ($id in $Ids) {
        if ($id -match '^(USB\\VID_3923|PCI\\VEN_1093)' -and $Name -match 'GPIB') { return 'GPIB' }
    }
    return $null
}

$lines = New-Object System.Collections.Generic.List[string]
try {
    $devices = @(Get-CimInstance -ErrorAction Stop -Query ("SELECT Name, Description, PNPDeviceID, ConfigManagerErrorCode " +
        "FROM Win32_PnPEntity WHERE PNPDeviceID LIKE 'USB%' OR PNPDeviceID LIKE 'PCI%'"))
    foreach ($d in $devices) {
        $key = Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Enum\' + $d.PNPDeviceID) -ErrorAction SilentlyContinue
        $ids = @(@($key.HardwareID) + @($key.CompatibleIDs) | Where-Object { $_ })
        $name = if ($d.Name) { $d.Name } else { $d.Description }
        $kind = Get-DriverHardwareKind $ids "$name $($d.Description)"
        if ($kind) {
            $lines.Add(('{0}|{1}|{2}|{3}' -f $kind, ($name -replace '\|', '/'), $d.PNPDeviceID, $d.ConfigManagerErrorCode))
        }
    }
}
catch {
    $lines.Add('ERROR|' + ($_.Exception.Message -replace '[\r\n|]+', ' '))
}

try {
    [IO.File]::WriteAllLines($OutFile, $lines.ToArray(), (New-Object Text.UTF8Encoding $false))
}
catch { }
exit 0
