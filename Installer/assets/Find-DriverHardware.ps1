# Lists the connected hardware that needs an NI driver (MBA-1131). setup.iss runs it after the files
# are copied, and only when NI-VISA or NI-488.2 is missing (or a device has no driver), to decide
# whether to install that driver without asking.
#
# One line per device in -OutFile, pipe-separated:
#   USBTMC|<name>|<PnP device id>|<Device Manager error code>|<bound driver service>
#   GPIB|<name>|<PnP device id>|<Device Manager error code>|<bound driver service>
#   REPAIR|<what -RepairGpib did>
#   ERROR|<message>
# An empty service means no driver is bound to the device. A USBTMC instrument without a driver also
# shows error code 28; an NI GPIB adapter can have NO driver bound and still show 0 (below).
#
# USBTMC is recognised by its USB class (FE/03 - Keysight EDU-X, Siglent SDG6052X and GW Instek
# DAQ-9600 all report it), not by vendor, so an instrument added later is covered too. The class is
# in the device's compatible IDs, which Windows records before any driver is installed.
#
# GPIB means a National Instruments USB adapter: USB vendor 3923 with a known GPIB product id (the
# GPIB-USB-HS+ on the bench is 7618), or any NI USB device whose name says GPIB. NI's vendor id
# alone is not enough: it also covers NI's DAQ hardware, which NI-488.2 does nothing for. PCI GPIB
# cards are not detected: without a driver Windows gives them a generic name, and no station has one.
#
# -RepairGpib: run after NI-488.2 was installed with the adapter plugged in. Then the driver often
# never binds to it: status OK, error code 0, but no service, and GPIB is dead
# (.claude/skills/bringing-up-an-instrument/transport-faults.md). For each NI GPIB adapter with no
# service, it installs NI's staged ni488.inf from the driver store (pnputil /add-driver ... /install,
# then /scan-devices), and lists the devices again afterwards. Needs an elevated process - Setup is.
#
# Only present devices count: Win32_PnPEntity holds no unplugged ones. The query selects three
# columns and reads the IDs from the registry, because asking WMI for CompatibleID took 13-15 s on a
# dev laptop; this way it is about 7 s there.
#
# Never throws, always exits 0: a failure here must not stop a station install. It becomes an ERROR
# line instead.

param(
    [Parameter(Mandatory = $true)][string]$OutFile,
    [switch]$RepairGpib
)

$gpibUsbProductIds = @(
    '702A',   # GPIB-USB-B
    '702B',   # GPIB-USB-B before its firmware is loaded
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
        if ($id -match '^USB\\VID_3923' -and $Name -match 'GPIB') { return 'GPIB' }
    }
    return $null
}

# The devices that need an NI driver, as objects: Kind, Name, Id, ErrorCode, Service.
function Get-DriverHardware {
    $found = @()
    $devices = @(Get-CimInstance -ErrorAction Stop -Query ("SELECT Name, Description, PNPDeviceID, ConfigManagerErrorCode " +
        "FROM Win32_PnPEntity WHERE PNPDeviceID LIKE 'USB%'"))
    foreach ($d in $devices) {
        $key = Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Enum\' + $d.PNPDeviceID) -ErrorAction SilentlyContinue
        $ids = @(@($key.HardwareID) + @($key.CompatibleIDs) | Where-Object { $_ })
        $name = if ($d.Name) { $d.Name } else { $d.Description }
        $kind = Get-DriverHardwareKind $ids "$name $($d.Description)"
        if ($kind) {
            $found += [pscustomobject]@{
                Kind = $kind; Name = "$name"; Id = $d.PNPDeviceID
                ErrorCode = $d.ConfigManagerErrorCode; Service = "$($key.Service)"
            }
        }
    }
    return $found
}

# The driver-store copy of NI's ni488.inf (oemNN.inf), found through the driver database in the
# registry rather than pnputil's output, which Windows translates.
function Find-StagedNi488Inf {
    $root = 'HKLM:\SYSTEM\DriverDatabase\DriverInfFiles'
    foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        if ($k.PSChildName -notmatch '^oem\d+\.inf$') { continue }
        $packages = @($k.GetValue(''))
        if ($packages | Where-Object { $_ -match '^ni488\.inf_' }) {
            return (Join-Path $env:windir ('INF\' + $k.PSChildName))
        }
    }
    return $null
}

$lines = New-Object System.Collections.Generic.List[string]
try {
    $hardware = @(Get-DriverHardware)

    if ($RepairGpib) {
        $unbound = @($hardware | Where-Object { $_.Kind -eq 'GPIB' -and -not $_.Service })
        if ($unbound.Count -eq 0) {
            $lines.Add('REPAIR|nothing to repair - every NI GPIB adapter has a driver bound')
        }
        else {
            $inf = Find-StagedNi488Inf
            if (-not $inf) {
                $lines.Add('REPAIR|an NI GPIB adapter has no driver bound, and no staged ni488.inf was found in the driver store')
            }
            else {
                $pnputil = Join-Path $env:windir 'System32\pnputil.exe'
                $out = & $pnputil /add-driver $inf /install 2>&1 | Out-String
                $lines.Add(('REPAIR|pnputil /add-driver {0} /install - exit {1}: {2}' -f $inf, $LASTEXITCODE, ($out -replace '\s+', ' ').Trim()))
                $out = & $pnputil /scan-devices 2>&1 | Out-String
                $lines.Add(('REPAIR|pnputil /scan-devices - exit {0}' -f $LASTEXITCODE))
                Start-Sleep -Seconds 3
                $hardware = @(Get-DriverHardware)
            }
        }
    }

    foreach ($h in $hardware) {
        $lines.Add(('{0}|{1}|{2}|{3}|{4}' -f $h.Kind, ($h.Name -replace '\|', '/'), $h.Id, $h.ErrorCode, $h.Service))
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
