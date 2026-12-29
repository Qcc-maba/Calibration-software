<#
.SYNOPSIS
    Fails when a database object reads the server's clock or converts Priority dates by hand (MBA-1020).

.DESCRIPTION
    MBA-1020 moved the product to UTC. Moments are written with SYSUTCDATETIME(); "now" and "today" in
    Israel come from dbo.fnIsraelNow / dbo.fnIsraelToday; Priority's minutes-since-1988 are converted only
    by dbo.fnPriorityMinutesToUtc / dbo.fnPriorityMinutesToDate / dbo.fnUtcToPriorityMinutes.

    This script scans the object files and reports every line that breaks those rules:
      - GETDATE(), SYSDATETIME(), SYSDATETIMEOFFSET(), CURRENT_TIMESTAMP (the server's zone);
      - CURRENT_TIMEZONE() / CURRENT_TIMEZONE_ID() (logic that depends on the server's zone);
      - a 1988-01-01 literal (a hand-made Priority conversion).
    Comments are ignored; text inside string literals is not, because dynamic SQL hides calls there.

    Scanned: database\procedures, schema, constraints, jobs, sync, and DBA\sql (objects installed on PROD from there). Not scanned: tests, data and
    diagnostics (one-offs), deploy-prod and _rollback (history).

    A file that must keep a match is listed in database\TimeZone-Check.allowed.txt, one line per file:
        <file name>  <reason and ticket>

    Run it next to Compare-Schema.ps1 before a PROD deploy. Exit code 0 = clean, 1 = findings.

.PARAMETER Root
    The database folder. Defaults to the folder this script is in.

.PARAMETER Summary
    One line per file with its count, instead of every line.

.EXAMPLE
    .\database\Check-TimeZoneUsage.ps1
.EXAMPLE
    .\database\Check-TimeZoneUsage.ps1 -Summary
#>
[CmdletBinding()]
param(
    [string] $Root,
    [switch] $Summary
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }  # $PSScriptRoot is empty in a PS 5.1 param default

$folders = 'procedures', 'schema', 'constraints', 'jobs', 'sync', '..\DBA\sql'
$rules = @(
    @{ Name = 'server clock';    Pattern = '\b(GETDATE|SYSDATETIME|SYSDATETIMEOFFSET)\s*\(|\bCURRENT_TIMESTAMP\b' },
    @{ Name = 'server zone';     Pattern = '\bCURRENT_TIMEZONE(_ID)?\s*\(' },
    @{ Name = 'Priority epoch';  Pattern = "'\s*(19880101|1988-01-01|01/01/1988)" }
)

$allowed = @{}
$allowedFile = Join-Path $Root 'TimeZone-Check.allowed.txt'
if (Test-Path $allowedFile) {
    foreach ($line in Get-Content $allowedFile -Encoding UTF8) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $allowed[($t -split '\s+', 2)[0]] = $true
    }
}

# Blank out comments but keep line numbers: block comments line by line, then -- to end of line.
function Remove-SqlComments([string[]] $lines) {
    $inBlock = $false
    $inString = $false   # dynamic SQL strings span lines, so string state carries over like $inBlock
    $out = New-Object 'System.Collections.Generic.List[string]'
    foreach ($l in $lines) {
        $sb = New-Object System.Text.StringBuilder
        $i = 0
        while ($i -lt $l.Length) {
            $two = if ($i + 1 -lt $l.Length) { $l.Substring($i, 2) } else { '' }
            if ($inBlock) {
                if ($two -eq '*/') { $inBlock = $false; $i += 2 } else { $i++ }
                continue
            }
            $c = $l[$i]
            if ($inString) {
                [void]$sb.Append($c)
                if ($c -eq "'") { $inString = $false }
                $i++; continue
            }
            if ($two -eq '/*') { $inBlock = $true; $i += 2; continue }
            if ($two -eq '--') { break }
            if ($c -eq "'") { $inString = $true }
            [void]$sb.Append($c); $i++
        }
        $out.Add($sb.ToString())
    }
    return ,$out.ToArray()
}

$findings = New-Object 'System.Collections.Generic.List[object]'
foreach ($folder in $folders) {
    $dir = Join-Path $Root $folder
    if (-not (Test-Path $dir)) { continue }
    foreach ($file in Get-ChildItem $dir -Filter '*.sql' -File -Recurse) {
        if ($allowed.ContainsKey($file.Name)) { continue }
        $code = Remove-SqlComments (Get-Content $file.FullName -Encoding UTF8)
        for ($n = 0; $n -lt $code.Length; $n++) {
            foreach ($r in $rules) {
                if ($code[$n] -match $r.Pattern) {
                    $findings.Add([pscustomobject]@{
                        File = "$folder\$($file.Name)"; Line = $n + 1; Rule = $r.Name; Text = $code[$n].Trim()
                    })
                }
            }
        }
    }
}

if ($findings.Count -eq 0) {
    Write-Host 'Time zone check: clean.'
    exit 0
}

if ($Summary) {
    $findings | Group-Object File | Sort-Object Name |
        Select-Object @{ n = 'File'; e = { $_.Name } }, @{ n = 'Findings'; e = { $_.Count } },
                      @{ n = 'Rules'; e = { ($_.Group.Rule | Sort-Object -Unique) -join ', ' } } |
        Format-Table -AutoSize | Out-String -Width 200 | Write-Host
} else {
    $findings | Format-Table File, Line, Rule, Text -AutoSize -Wrap | Out-String -Width 250 | Write-Host
}
$files = ($findings | Select-Object -ExpandProperty File -Unique).Count
Write-Host ("Time zone check: {0} findings in {1} files." -f $findings.Count, $files)
exit 1
