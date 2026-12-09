@echo off
rem =========================================================================
rem Wazuh History Collector - Polyglot Wrapper
rem =========================================================================
C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$f=[System.IO.File]::ReadAllLines('%~f0');$c=($f[6..($f.Length-1)] -join [Environment]::NewLine);Invoke-Expression $c"
exit /b %ERRORLEVEL%
# --- POWERSHELL LOGIC STARTS HERE ---

[CmdletBinding()]
param (
    [string]$SqlitePath = "C:\tools\sqlite3.exe",
    [string]$LogOutputPath = "C:\Windows\Temp\SystemInfoCollect\browsing_history.json",
    [string]$StateFilePath = "$env:ProgramData\WazuhAgent\history_state.json",
    [int]$InitialLookbackMinutes = 60,
    [int]$BatchLimit = 500
)

# Ensure required directory structures exist
$stateDir = [System.IO.Path]::GetDirectoryName($StateFilePath)
if (-not (Test-Path -Path $stateDir)) {
    [System.IO.Directory]::CreateDirectory($stateDir) | Out-Null
}

$logDir = [System.IO.Path]::GetDirectoryName($LogOutputPath)
if (-not (Test-Path -Path $logDir)) {
    [System.IO.Directory]::CreateDirectory($logDir) | Out-Null
}

# Load state watermark
$state = @{}
if (Test-Path -Path $StateFilePath) {
    try {
        $rawState = [System.IO.File]::ReadAllText($StateFilePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($p in $rawState.PSObject.Properties) {
            $state[$p.Name] = [long]$p.Value
        }
    } catch {
        $state = @{}
    }
}

$nowUtc = (Get-Date).ToUniversalTime()
$defaultLookback = $nowUtc.AddMinutes(-$InitialLookbackMinutes)

# Chromium epoch: microseconds since 1601-01-01 UTC
$chromeEpochStart = [datetime]::SpecifyKind([datetime]'1601-01-01T00:00:00', [System.DateTimeKind]::Utc)
# Firefox epoch: microseconds since 1970-01-01 UTC
$unixEpochStart   = [datetime]::SpecifyKind([datetime]'1970-01-01T00:00:00', [System.DateTimeKind]::Utc)

function ConvertTo-ChromeTime ([datetime]$dateUtc) {
    return [long](($dateUtc - $chromeEpochStart).TotalMilliseconds * 1000)
}

function ConvertTo-FirefoxTime ([datetime]$dateUtc) {
    return [long](($dateUtc - $unixEpochStart).TotalMilliseconds * 1000)
}

$defaultChromeWatermark = ConvertTo-ChromeTime -dateUtc $defaultLookback
$defaultFfWatermark     = ConvertTo-FirefoxTime -dateUtc $defaultLookback

# Execute isolated SQLite queries with WAL preservation
function Execute-SafeQuery ([string]$sourceDb, [string]$query) {
    if (-not (Test-Path -Path $sourceDb)) { return @() }
    
    $tempDb = Join-Path -Path $env:TEMP -ChildPath "wazuh_h_$([System.IO.Path]::GetRandomFileName()).db"
    $tempDbWal = "$tempDb-wal"

    try {
        Copy-Item -Path $sourceDb -Destination $tempDb -Force
        if (Test-Path -Path "$sourceDb-wal") {
            Copy-Item -Path "$sourceDb-wal" -Destination $tempDbWal -Force
        }

        $results = & $SqlitePath -separator "`t" $tempDb $query
        return $results
    } finally {
        Remove-Item -Path "$tempDb*" -Force -ErrorAction SilentlyContinue
    }
}

$allEvents = [System.Collections.Generic.List[PSObject]]::new()

# --- 1. CHROMIUM BROWSERS (Edge, Chrome, Yandex, Brave, Vivaldi, Opera, Opera GX) ---
$chromiumBrowsers = @(
    @{ Name = "Edge";     Root = "$env:LOCALAPPDATA\Microsoft\Edge\User Data" },
    @{ Name = "Chrome";   Root = "$env:LOCALAPPDATA\Google\Chrome\User Data" },
    @{ Name = "Yandex";   Root = "$env:LOCALAPPDATA\Yandex\YandexBrowser\User Data" },
    @{ Name = "Brave";    Root = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data" },
    @{ Name = "Vivaldi";  Root = "$env:LOCALAPPDATA\Vivaldi\User Data" },
    @{ Name = "Opera";    Root = "$env:APPDATA\Opera Software\Opera Stable" },
    @{ Name = "OperaGX";  Root = "$env:APPDATA\Opera Software\Opera GX Stable" }
)

foreach ($browser in $chromiumBrowsers) {
    if (-not (Test-Path -Path $browser.Root)) { continue }

    $targetProfiles = [System.Collections.Generic.List[PSCustomObject]]::new()

    # Check root level layout (Opera / Opera GX)
    $rootHist = Join-Path -Path $browser.Root -ChildPath "History"
    if (Test-Path -Path $rootHist) {
        $targetProfiles.Add([PSCustomObject]@{ Name = "Default"; DbPath = $rootHist })
    }

    # Check subdirectory layout (Chrome, Edge, Brave, Vivaldi, Yandex)
    $subProfiles = Get-ChildItem -Path $browser.Root -Directory -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -eq "Default" -or $_.Name -like "Profile*"
    }
    foreach ($sp in $subProfiles) {
        $histPath = Join-Path -Path $sp.FullName -ChildPath "History"
        if (Test-Path -Path $histPath) {
            $targetProfiles.Add([PSCustomObject]@{ Name = $sp.Name; DbPath = $histPath })
        }
    }

    foreach ($prof in $targetProfiles) {
        $stateKey = "$($browser.Name)_$($prof.Name)"
        $lastWatermark = if ($state.ContainsKey($stateKey)) { [long]$state[$stateKey] } else { $defaultChromeWatermark }

        $query = @"
SELECT 
    v.visit_time,
    strftime('%Y-%m-%dT%H:%M:%SZ', datetime((v.visit_time/1000000)-11644473600, 'unixepoch')) AS visit_utc,
    COALESCE(u.url, ''),
    COALESCE(u.title, '')
FROM visits v
JOIN urls u ON v.url = u.id
WHERE v.visit_time > $lastWatermark
ORDER BY v.visit_time ASC
LIMIT $BatchLimit;
"@

        $rows = Execute-SafeQuery -sourceDb $prof.DbPath -query $query
        $maxSeenWatermark = $lastWatermark

        foreach ($row in $rows) {
            $parts = $row -split "`t", 4
            if ($parts.Count -lt 4) { continue }

            $vTime = [long]$parts[0]
            if ($vTime -gt $maxSeenWatermark) { $maxSeenWatermark = $vTime }

            $allEvents.Add([PSCustomObject]@{
                timestamp = $parts[1]
                browser   = $browser.Name
                profile   = $prof.Name
                url       = $parts[2]
                title     = $parts[3]
                user      = $env:USERNAME
            })
        }
        $state[$stateKey] = $maxSeenWatermark
    }
}

# --- 2. MOZILLA FIREFOX ---
$ffBase = "$env:APPDATA\Mozilla\Firefox\Profiles"
if (Test-Path -Path $ffBase) {
    $ffProfiles = Get-ChildItem -Path $ffBase -Filter "places.sqlite" -Recurse | Where-Object { $_.Length -gt 0 }

    foreach ($file in $ffProfiles) {
        $profName = $file.Directory.Name
        $stateKey = "Firefox_$profName"
        $lastWatermark = if ($state.ContainsKey($stateKey)) { [long]$state[$stateKey] } else { $defaultFfWatermark }

        $query = @"
SELECT 
    v.visit_date,
    strftime('%Y-%m-%dT%H:%M:%SZ', datetime(v.visit_date/1000000, 'unixepoch')) AS visit_utc,
    COALESCE(p.url, ''),
    COALESCE(p.title, '')
FROM moz_historyvisits v
JOIN moz_places p ON v.place_id = p.id
WHERE v.visit_date > $lastWatermark
ORDER BY v.visit_date ASC
LIMIT $BatchLimit;
"@

        $rows = Execute-SafeQuery -sourceDb $file.FullName -query $query
        $maxSeenWatermark = $lastWatermark

        foreach ($row in $rows) {
            $parts = $row -split "`t", 4
            if ($parts.Count -lt 4) { continue }

            $vTime = [long]$parts[0]
            if ($vTime -gt $maxSeenWatermark) { $maxSeenWatermark = $vTime }

            $allEvents.Add([PSCustomObject]@{
                timestamp = $parts[1]
                browser   = "Firefox"
                profile   = $profName
                url       = $parts[2]
                title     = $parts[3]
                user      = $env:USERNAME
            })
        }
        $state[$stateKey] = $maxSeenWatermark
    }
}

# --- 3. FLUSH LOGS AND SAVE STATE ---
if ($allEvents.Count -gt 0) {
    $jsonLines = foreach ($item in $allEvents) {
        $item | ConvertTo-Json -Compress
    }
    $payload = ($jsonLines -join [Environment]::NewLine) + [Environment]::NewLine
    [System.IO.File]::AppendAllText($LogOutputPath, $payload, [System.Text.Encoding]::UTF8)
}

$stateJson = $state | ConvertTo-Json -Depth 3
[System.IO.File]::WriteAllText($StateFilePath, $stateJson, [System.Text.Encoding]::UTF8)
