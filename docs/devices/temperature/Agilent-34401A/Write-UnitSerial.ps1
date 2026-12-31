<#
.SYNOPSIS
    MBA-1149: writes a 34401A's manufacturer serial into its calibration message (CAL:STR), so the station
    identifies the unit ("34401A_MY41052233") and the app preselects its MABA id.

.DESCRIPTION
    Once per meter, on the bench, over RS-232 (9600 8N1, DTR/RTS, CRLF). The serial is the unit's
    MeasurementDevices.SerialNumber - check it against the rear label first.

    Without -Write it only reads: *IDN?, CAL:STR?, CAL:SEC:STAT?, CAL:COUN?, and says what it would write.
    With -Write: SYST:REM, CAL:SEC:STAT OFF,<code>, CAL:STR "<serial>", CAL:SEC:STAT ON,<code>, SYST:LOC, then it
    reads everything back and checks that the meter is secured again and CAL:COUN? did not change.

    Stop any ComServer/ConsoleHost that holds the port first. See README.md "Unit identification".

.EXAMPLE
    .\Write-UnitSerial.ps1 -Port COM4 -Serial MY41052233            # read only
    .\Write-UnitSerial.ps1 -Port COM4 -Serial MY41052233 -Write     # write
#>
param(
    [Parameter(Mandatory)] [string]$Port,
    [Parameter(Mandatory)] [ValidatePattern('^(?=[A-Za-z0-9]*[0-9])[A-Za-z0-9]{5,20}$')] [string]$Serial,
    [string]$SecurityCode = 'HP034401',   # factory default; change if the lab set another
    [switch]$Write
)
$ErrorActionPreference = 'Stop'

$sp = New-Object System.IO.Ports.SerialPort $Port, 9600, 'None', 8, 'One'
$sp.NewLine = "`r`n"; $sp.DtrEnable = $true; $sp.RtsEnable = $true; $sp.ReadTimeout = 3000; $sp.WriteTimeout = 3000

function Query([string]$q) {
    $sp.WriteLine($q)
    try { return $sp.ReadLine().Trim() } catch { return '<no reply>' }
}
function Send([string]$c) {
    $sp.WriteLine($c)
    Start-Sleep -Milliseconds 500
}
function Errors {
    $all = @()
    for ($i = 0; $i -lt 10; $i++) {
        $e = Query 'SYST:ERR?'
        if ($e -like '+0,*' -or $e -eq '<no reply>') { break }
        $all += $e
    }
    return $all
}

$sp.Open()
try {
    Start-Sleep -Milliseconds 300
    $sp.DiscardInBuffer()

    $idn = Query '*IDN?'
    if ($idn -notmatch '(HEWLETT|AGILENT).*34401A') { throw "Not a 34401A: '$idn'" }
    $before = [ordered]@{ 'CAL:STR?' = (Query 'CAL:STR?'); 'CAL:SEC:STAT?' = (Query 'CAL:SEC:STAT?'); 'CAL:COUN?' = (Query 'CAL:COUN?') }
    "*IDN?          $idn"
    $before.GetEnumerator() | ForEach-Object { '{0,-14} {1}' -f $_.Key, $_.Value }
    $old = Errors; if ($old) { "Errors already queued (cleared): $($old -join '; ')" }

    if ($before['CAL:STR?'] -eq "`"$Serial`"") { "Already written - nothing to do."; return }
    if (-not $Write) { "Read only. With -Write it would set CAL:STR `"$Serial`"."; return }

    Send 'SYST:REM'                                   # writes are refused in local over RS-232 (error 550)
    Send "CAL:SEC:STAT OFF,$SecurityCode"
    if ((Query 'CAL:SEC:STAT?') -ne '0') {
        $err = Errors; Send 'SYST:LOC'
        throw "Not unsecured - wrong security code? $($err -join '; ') Nothing was written."
    }
    try {
        Send "CAL:STR `"$Serial`""
    } finally {
        Send "CAL:SEC:STAT ON,$SecurityCode"           # always secure again, even if the write failed
    }
    $after = [ordered]@{ 'CAL:STR?' = (Query 'CAL:STR?'); 'CAL:SEC:STAT?' = (Query 'CAL:SEC:STAT?'); 'CAL:COUN?' = (Query 'CAL:COUN?') }
    $err = Errors
    Send 'SYST:LOC'

    ''
    'After:'
    $after.GetEnumerator() | ForEach-Object { '{0,-14} {1}' -f $_.Key, $_.Value }
    $ok = $true
    if ($after['CAL:STR?'] -ne "`"$Serial`"") { "FAIL: CAL:STR? is $($after['CAL:STR?'])"; $ok = $false }
    if ($after['CAL:SEC:STAT?'] -ne '1') { "FAIL: the meter is NOT secured again - secure it from the front panel"; $ok = $false }
    if ($after['CAL:COUN?'] -ne $before['CAL:COUN?']) { "NOTE: CAL:COUN? changed $($before['CAL:COUN?']) -> $($after['CAL:COUN?'])" }
    if ($err) { "Errors: $($err -join '; ')"; $ok = $false }
    if ($ok) { "OK: $Serial written; the meter is secured." }
} finally {
    if ($sp.IsOpen) { $sp.Close() }
}
