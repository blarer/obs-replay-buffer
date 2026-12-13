# Shared code for the OBS replay-buffer watchdog.
# Dot-sourced by obs-replay-watchdog.ps1, obs-watchdog-action.ps1 and
# test-watchdog.ps1. Keep this file plain ASCII: Windows PowerShell 5.1
# misreads UTF-8 files that have no BOM.
#
# State file fields (obs-watchdog-state.json):
#   lastSeenBoot  raw WMI LastBootUpTime of the boot we last handled. The
#                 raw string (e.g. 20260924085141.500000-240) is used so the
#                 VBS gate can compare it without date parsing.
#   graceUntil    set when the "OBS closed" toast is shown. When it passes
#                 with no answer, OBS is relaunched.
#   snoozeUntil   set by the "Stay off 5 min" button.
#   pauseUntil    set by the tray icon's "Pause for ..." items. OBS is closed
#                 and stays closed until then, across reboots, then relaunched
#                 without a toast. Starting OBS by hand ends the pause.
#   disabled      '1' when the tray icon's "Turn off" was picked. Nothing is
#                 launched (not even at boot) until "Resume" clears it.
#   restarts      OBS restarts done this boot because obs-replay-flush.lua
#                 asked for one (replay buffer kept failing to start).
#
# obs-restart-request (file, written by obs-replay-flush.lua) means: OBS is
# running but its replay buffer can't start, please restart OBS. Seen
# 2026-10-17: NVENC failed to load at launch, so the encoder didn't exist.

$WatchdogDir = if ($env:OBS_WATCHDOG_STATEDIR) { $env:OBS_WATCHDOG_STATEDIR } else { $PSScriptRoot }
$StateFile   = Join-Path $WatchdogDir 'obs-watchdog-state.json'
$LogFile     = Join-Path $WatchdogDir 'obs-watchdog.log'
$RequestFile = Join-Path $WatchdogDir 'obs-restart-request'

# Where OBS lives. Checked in order: OBS_WATCHDOG_OBSEXE (explicit override),
# the installer's registry key, then the usual install folders. Steam and
# portable installs are covered by the override or the Steam path below.
function Find-ObsExe {
    if ($env:OBS_WATCHDOG_OBSEXE -and (Test-Path $env:OBS_WATCHDOG_OBSEXE)) { return $env:OBS_WATCHDOG_OBSEXE }
    $candidates = @()
    foreach ($key in 'HKLM:\SOFTWARE\OBS Studio', 'HKLM:\SOFTWARE\WOW6432Node\OBS Studio', 'HKCU:\SOFTWARE\OBS Studio') {
        try {
            $root = (Get-ItemProperty $key -ErrorAction Stop).'(default)'
            if ($root) { $candidates += (Join-Path $root 'bin\64bit\obs64.exe') }
        } catch {}
    }
    $candidates += @(
        (Join-Path $env:ProgramFiles 'obs-studio\bin\64bit\obs64.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'obs-studio\bin\64bit\obs64.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Steam\steamapps\common\OBS Studio\bin\64bit\obs64.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\obs-studio\bin\64bit\obs64.exe')
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    # Last resort: the default path, so error messages at least name it.
    Join-Path $env:ProgramFiles 'obs-studio\bin\64bit\obs64.exe'
}

$ObsExe        = Find-ObsExe
$ObsDir        = Split-Path $ObsExe
$NvencTest     = Join-Path $ObsDir 'obs-nvenc-test.exe'
$GraceMinutes  = 5
$SnoozeMinutes = 5
$MaxRestarts   = 2       # per boot, so a broken setup can't restart-loop
$NvencWaitSec  = 60      # max wait for NVENC before launching anyway. Keep
                         # waits + test timeouts + Stop-Obs under the task's
                         # 3 min ExecutionTimeLimit (worst case ~150 s).
$LogMaxBytes   = 256KB
# Replay clips older than this many months are deleted once per boot (see
# Invoke-ClipRetention). 0 keeps clips forever.
$RetentionMonths = 4
$VideoExtensions = '.mp4', '.mkv', '.mov', '.flv', '.ts'   # OBS's replay formats
$ObsConfigDir = if ($env:OBS_WATCHDOG_OBSCONFIG) { $env:OBS_WATCHDOG_OBSCONFIG } `
                else { Join-Path $env:APPDATA 'obs-studio' }
# All notifications are shown by obs-tray.exe (built by setup.ps1) under its
# own app identity, "OBS Replay Buffer".
$TrayExe = Join-Path $PSScriptRoot 'obs-tray.exe'

# ------------------------------------------------------------ environment ---
# Small wrappers so tests can replace them.

function Get-Now { Get-Date }

function Get-BootId { [string](Get-WmiObject Win32_OperatingSystem).LastBootUpTime }

function Test-ObsRunning { [bool](Get-Process obs64 -ErrorAction SilentlyContinue) }

# The Lua deletes the request within ~1 s if the start it made right after
# writing it succeeded, so only trust a request that has stood for 5 s.
function Test-RestartRequested {
    $f = Get-Item $RequestFile -ErrorAction SilentlyContinue
    [bool]($f -and ((Get-Now) - $f.LastWriteTime).TotalSeconds -ge 5)
}

function Clear-RestartRequest { Remove-Item $RequestFile -Force -ErrorAction SilentlyContinue }

function Wait-Seconds([int]$n) { Start-Sleep -Seconds $n }

# OBS checks NVENC once, at startup, by running obs-nvenc-test.exe. If that
# fails (driver still settling after boot) NVENC stays off until OBS restarts,
# and an NVENC replay buffer can never start. Run the same test first.
# Only meaningful on machines with an NVIDIA GPU; everyone else skips it.
function Test-HasNvidiaGpu {
    try { [bool](Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -match 'NVIDIA' }) }
    catch { $false }
}

function Test-NvencReady {
    if (-not (Test-Path $NvencTest)) { return $true }   # can't check: don't block
    if (-not (Test-HasNvidiaGpu)) { return $true }      # nothing to wait for
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo $NvencTest
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEndAsync()
        if (-not $p.WaitForExit(5000)) { try { $p.Kill() } catch {}; return $false }
        return [bool]($out.Result -match 'nvenc_supported=true')
    } catch { return $true }
}

# Returns seconds waited, or -1 if NVENC never became ready.
function Wait-NvencReady {
    $waited = 0
    while (-not (Test-NvencReady)) {
        if ($waited -ge $NvencWaitSec) { return -1 }
        Wait-Seconds 5; $waited += 5
    }
    $waited
}

# Polite close first (lets OBS save and remove its crash marker), then force.
# taskkill writes to stderr when OBS ignores WM_CLOSE (minimized to tray, or
# its "confirm exit" dialog is up); under $ErrorActionPreference='Stop' that
# would throw, so run it through cmd and swallow everything.
function Stop-Obs {
    $p = @(Get-Process obs64 -ErrorAction SilentlyContinue)
    if (-not $p) { return }
    try { & cmd.exe /d /c 'taskkill.exe /im obs64.exe >nul 2>&1' } catch {}
    try { $p | Wait-Process -Timeout 15 -ErrorAction Stop }
    catch { Get-Process obs64 -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
    try { Get-Process obs64 -ErrorAction SilentlyContinue | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue } catch {}
    Start-Sleep -Seconds 2
}

# OBS 32 marks a running instance with a file in .sentinel and deletes it on a
# clean exit. A leftover file (crash, force-kill, power loss, forced update
# restart) makes the next start stop at a modal "Crash Detected / Run in Safe
# Mode?" dialog, BEFORE anything loads: no replay buffer, no Lua. The old
# --disable-shutdown-check flag that skipped this was removed in OBS 32. So
# clear stale markers before each launch. Only called when no OBS is running,
# so a live instance's marker is never touched. The crash log itself stays in
# obs-studio\crashes.
$SentinelDir = if ($env:OBS_WATCHDOG_SENTINELDIR) { $env:OBS_WATCHDOG_SENTINELDIR } `
               else { Join-Path $env:APPDATA 'obs-studio\.sentinel' }

function Clear-ObsCrashFlag {
    if (-not (Test-Path $SentinelDir)) { return 0 }
    $stale = @(Get-ChildItem $SentinelDir -File -Filter 'run_*' -ErrorAction SilentlyContinue)
    foreach ($f in $stale) { Remove-Item $f.FullName -Force -ErrorAction SilentlyContinue }
    $stale.Count
}

function Start-Obs {
    if (Test-ObsRunning) { return }   # never start a second instance
    Clear-RestartRequest              # belongs to the OBS that is gone
    $w = Wait-NvencReady
    if ($w -lt 0) { Write-Log 'launch' "NVENC still not ready after $NvencWaitSec s: launching anyway" }
    elseif ($w -gt 0) { Write-Log 'launch' "waited $w s for NVENC to be ready" }
    $n = Clear-ObsCrashFlag
    if ($n) { Write-Log 'launch' "OBS last exited uncleanly: cleared $n crash marker(s) so it starts without the Safe Mode prompt" }
    Start-Process -FilePath $ObsExe -WorkingDirectory $ObsDir `
        -ArgumentList '--startreplaybuffer', '--minimize-to-tray'
}

# obs-tray.exe is a GUI program, so PowerShell would not wait for it with &.
# Throws on failure so callers can log it (see 'TOAST FAILED').
function Invoke-TrayExe([string[]]$ArgList) {
    if (-not (Test-Path $TrayExe)) { throw 'obs-tray.exe is missing (re-run setup.ps1)' }
    $p = Start-Process -FilePath $TrayExe -ArgumentList $ArgList -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "obs-tray.exe $($ArgList -join ' ') exited $($p.ExitCode)" }
}

# "OBS closed" with Relaunch now / Stay off buttons (obs-watchdog: protocol).
function Show-Toast { Invoke-TrayExe '--notify', 'closed', $GraceMinutes, $SnoozeMinutes }

function Remove-Toast { try { Invoke-TrayExe '--clear' } catch {} }

# Plain notice, no buttons: 'giveup' (automatic recovery failed) or
# 'pause-over' (a tray pause ended and OBS is back).
function Show-Notice([string]$Kind) { Invoke-TrayExe '--notify', $Kind }

# ---------------------------------------------------------------- logging ---
# One line per real action. Quiet runs write nothing. Rotates at 256 KB.

function Write-Log([string]$Source, [string]$Message) {
    try {
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt $LogMaxBytes) {
            Move-Item $LogFile "$LogFile.1" -Force
        }
        $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Source, $Message
        [IO.File]::AppendAllText($LogFile, $line + "`r`n")
    } catch {}
}

# ------------------------------------------------------------------ state ---

function New-State { [ordered]@{ lastSeenBoot = ''; snoozeUntil = ''; graceUntil = ''; restarts = ''; pauseUntil = ''; disabled = '' } }

function Read-State {
    $s = New-State
    if (Test-Path $StateFile) {
        try {
            $j = [IO.File]::ReadAllText($StateFile) | ConvertFrom-Json
            foreach ($k in @($s.Keys)) { if ($null -ne $j.$k) { $s[$k] = [string]$j.$k } }
        } catch {
            Write-Log 'state' "state file unreadable, starting fresh: $($_.Exception.Message)"
        }
    }
    $s
}

# Write to a temp file, then swap it in, so a reader (or a crash) never sees
# a half-written file. Retries briefly in case the VBS gate is reading it.
function Save-State($s) {
    $tmp  = "$StateFile.tmp"
    $json = $s | ConvertTo-Json
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    for ($i = 1; ; $i++) {
        try {
            # [NullString]: PowerShell turns a plain $null into "" for string
            # parameters, which Replace rejects as "not of a legal form".
            if (Test-Path $StateFile) { [IO.File]::Replace($tmp, $StateFile, [NullString]::Value, $true) }
            else { [IO.File]::Move($tmp, $StateFile) }
            return
        } catch {
            if ($i -ge 10) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}

function ConvertTo-Time([string]$s) {
    if (-not $s) { return $null }
    $t = [datetime]::MinValue
    $ok = [datetime]::TryParse($s, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind, [ref]$t)
    if ($ok) { $t } else { $null }
}

# Both scripts read-modify-write the state file and may launch OBS. The lock
# stops a button click and a watchdog run from racing each other.
function Invoke-Locked([scriptblock]$Body) {
    $m = New-Object Threading.Mutex($false, 'Local\obs-watchdog')
    $held = $false
    try {
        try { $held = $m.WaitOne(10000) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { Write-Log 'lock' 'timed out waiting for lock, skipped this run'; return }
        & $Body
    } finally {
        if ($held) { $m.ReleaseMutex() }
        $m.Dispose()
    }
}

# --------------------------------------------------------------- decision ---
# Before 2026-09-24 lastSeenBoot was stored as ISO time
# (2026-09-24T08:51:41.5000000-04:00). It is now the raw WMI string. If an old
# value names the SAME boot, rewrite it in the new format instead of treating
# it as a new boot (which would silently relaunch OBS instead of asking).
function Update-LegacyBoot($State, [string]$Boot) {
    $old = [string]$State.lastSeenBoot
    if ($old -notmatch 'T') { return $State }
    try {
        $then = ConvertTo-Time $old
        $now  = [Management.ManagementDateTimeConverter]::ToDateTime($Boot)
        if ($then -and [math]::Abs(($then.ToUniversalTime() - $now.ToUniversalTime()).TotalSeconds) -lt 2) {
            $State.lastSeenBoot = $Boot
        }
    } catch {}
    $State
}

# Pure: no side effects, so every branch is unit-tested.
# Returns @{ Action = ...; State = <new state> }.
#
#   Turned off from the tray            -> wait-disabled (hands off, OBS
#                                          running or not)
#   OBS running:
#     restart requested by Lua         -> restart-obs, or restart-giveup
#                                          once $MaxRestarts were done this boot
#     state already current            -> none
#     otherwise (new boot / timers set) -> running-update, or
#                                          running-clear-toast if a toast was pending
#   OBS not running:
#     paused from the tray, not over   -> wait-pause    (even across a reboot)
#     paused from the tray, over       -> relaunch-pause
#     boot differs                     -> launch-boot   (silent, no question)
#     snoozed                          -> wait-snooze
#     toast pending, grace not over    -> wait-grace
#     toast pending, grace over        -> relaunch-grace
#     otherwise (just closed)          -> toast
function Get-WatchdogDecision {
    param($State, [string]$Boot, [bool]$ObsRunning, [datetime]$Now, [bool]$RestartRequested = $false)

    $s = New-State
    foreach ($k in @($s.Keys)) { $s[$k] = [string]$State[$k] }
    if ($s.lastSeenBoot -ne $Boot) { $s.restarts = '' }   # the cap is per boot

    if ($s.disabled) { return @{ Action = 'wait-disabled'; State = $s } }

    if ($ObsRunning) {
        if ($RestartRequested) {
            $n = 0; $null = [int]::TryParse($s.restarts, [ref]$n)
            $s.lastSeenBoot = $Boot; $s.snoozeUntil = ''; $s.graceUntil = ''; $s.pauseUntil = ''
            if ($n -ge $MaxRestarts) { return @{ Action = 'restart-giveup'; State = $s } }
            $s.restarts = [string]($n + 1)
            return @{ Action = 'restart-obs'; State = $s }
        }
        if ($s.lastSeenBoot -eq $Boot -and -not $s.snoozeUntil -and -not $s.graceUntil -and -not $s.pauseUntil) {
            return @{ Action = 'none'; State = $s }
        }
        # OBS running while paused means it was started by hand: pause over.
        $action = if ($s.graceUntil) { 'running-clear-toast' } else { 'running-update' }
        $s.lastSeenBoot = $Boot; $s.snoozeUntil = ''; $s.graceUntil = ''; $s.pauseUntil = ''
        return @{ Action = $action; State = $s }
    }

    if ($s.pauseUntil) {
        $pause = ConvertTo-Time $s.pauseUntil
        if ($pause -and $Now -lt $pause) { return @{ Action = 'wait-pause'; State = $s } }
        # Over (or an unreadable time, which self-heals here): back to normal.
        $s.lastSeenBoot = $Boot; $s.pauseUntil = ''; $s.snoozeUntil = ''; $s.graceUntil = ''
        return @{ Action = 'relaunch-pause'; State = $s }
    }

    if ($s.lastSeenBoot -ne $Boot) {
        $s.lastSeenBoot = $Boot; $s.snoozeUntil = ''; $s.graceUntil = ''
        return @{ Action = 'launch-boot'; State = $s }
    }

    $snooze = ConvertTo-Time $s.snoozeUntil
    if ($snooze -and $Now -lt $snooze) { return @{ Action = 'wait-snooze'; State = $s } }

    $grace = ConvertTo-Time $s.graceUntil
    if ($grace) {
        if ($Now -lt $grace) { return @{ Action = 'wait-grace'; State = $s } }
        $s.snoozeUntil = ''; $s.graceUntil = ''
        return @{ Action = 'relaunch-grace'; State = $s }
    }

    # Just closed (or an unreadable timer, which self-heals here).
    $s.snoozeUntil = ''
    $s.graceUntil = $Now.AddMinutes($GraceMinutes).ToString('o')
    return @{ Action = 'toast'; State = $s }
}

# ---------------------------------------------------------------- runners ---

function Invoke-Watchdog {
    Invoke-Locked {
        $boot  = Get-BootId
        $raw   = Read-State
        $before = $raw.lastSeenBoot
        $state = Update-LegacyBoot $raw $boot
        $d = Get-WatchdogDecision -State $state -Boot $boot `
                -ObsRunning (Test-ObsRunning) -Now (Get-Now) `
                -RestartRequested (Test-RestartRequested)
        if ($d.Action -in 'none', 'wait-snooze', 'wait-grace', 'wait-pause', 'wait-disabled') {
            # A migrated legacy boot must still be written, or the VBS gate
            # never sees a match and starts PowerShell every minute.
            if ($d.State.lastSeenBoot -ne $before) {
                Save-State $d.State
                Write-Log 'watchdog' 'migrated lastSeenBoot to the new format'
            }
            return
        }

        # Persist BEFORE any side effect: if the toast or launch fails, the
        # timers are already saved and the next run still does the right thing.
        Save-State $d.State

        switch ($d.Action) {
            'launch-boot' {
                Start-Obs
                Write-Log 'watchdog' 'first run this boot: launched OBS'
                try { $null = Invoke-ClipRetention }
                catch { Write-Log 'retention' "ERROR: $($_.Exception.Message)" }
            }
            'relaunch-pause' {
                Start-Obs
                Write-Log 'watchdog' 'pause is over: relaunched OBS'
                try { Show-Notice 'pause-over' }
                catch { Write-Log 'watchdog' "NOTICE FAILED ($($_.Exception.Message))" }
            }
            'toast' {
                try {
                    Show-Toast
                    Write-Log 'watchdog' "OBS closed: toast shown, auto-relaunch at $($d.State.graceUntil)"
                } catch {
                    Write-Log 'watchdog' "OBS closed: TOAST FAILED ($($_.Exception.Message)), auto-relaunch still at $($d.State.graceUntil)"
                }
            }
            'relaunch-grace' {
                Remove-Toast
                Start-Obs
                Write-Log 'watchdog' "no answer within $GraceMinutes min: relaunched OBS"
            }
            'running-clear-toast' {
                Remove-Toast
                Write-Log 'watchdog' 'OBS running again: cleared pending toast'
            }
            'running-update' { }   # routine bookkeeping, not worth a log line
            'restart-obs' {
                $why = Get-Content $RequestFile -TotalCount 1 -ErrorAction SilentlyContinue
                Stop-Obs
                Start-Obs   # also clears the request file
                Write-Log 'watchdog' "replay buffer could not start ($why): restarted OBS ($($d.State.restarts)/$MaxRestarts this boot)"
            }
            'restart-giveup' {
                Clear-RestartRequest
                Write-Log 'watchdog' "replay buffer still failing after $MaxRestarts OBS restarts this boot: gave up, notified user"
                try { Show-Notice 'giveup' }
                catch { Write-Log 'watchdog' "NOTICE FAILED ($($_.Exception.Message))" }
            }
        }
    }
}

# Tray icon menu (obs-tray.exe runs obs-watchdog-action.ps1 -Tray <command>).
# Deliberately not reachable through the obs-watchdog: URL protocol, so a web
# page can't turn clipping off.
#   pause:<minutes>  close OBS, relaunch it when the time is up
#   off              close OBS, launch nothing until resume
#   resume           clear pause/off, launch OBS now
# OBS is closed while holding the lock: a watchdog run in between would see
# OBS still up and take that as "started by hand", ending the pause.
function Invoke-TrayAction([string]$Command) {
    Invoke-Locked {
        $s = Read-State
        $s.snoozeUntil = ''; $s.graceUntil = ''
        if ($Command -match '^pause:(\d{1,6})$' -and [int]$Matches[1] -ge 1) {
            $min = [int]$Matches[1]
            $s.pauseUntil = (Get-Now).AddMinutes($min).ToString('o'); $s.disabled = ''
            Save-State $s
            Remove-Toast
            Stop-Obs
            Write-Log 'tray' "paused for $min min: OBS closed until $($s.pauseUntil)"
        } elseif ($Command -eq 'off') {
            $s.pauseUntil = ''; $s.disabled = '1'
            Save-State $s
            Remove-Toast
            Stop-Obs
            Write-Log 'tray' 'turned off: OBS closed, nothing relaunches until Resume'
        } elseif ($Command -eq 'resume') {
            $s.pauseUntil = ''; $s.disabled = ''; $s.lastSeenBoot = Get-BootId
            Save-State $s
            Remove-Toast
            if (Test-ObsRunning) { Write-Log 'tray' 'resumed: OBS was already running' }
            else { Start-Obs; Write-Log 'tray' 'resumed: launched OBS' }
        } else {
            throw "unknown tray command '$Command'"
        }
    }
}

# --------------------------------------------------------- clip retention ---
# Where replay clips land, read from every OBS profile: the output folder and
# the replay filename prefix. Clips sit in that folder or one level down
# (obs-replay-flush.lua moves them into <folder>\<game>\). OBS writes
# backslashes doubled in basic.ini.
function Get-ReplayClipSources {
    $found = @{}
    $profiles = Join-Path $ObsConfigDir 'basic\profiles'
    foreach ($dir in @(Get-ChildItem $profiles -Directory -ErrorAction SilentlyContinue)) {
        $ini = Join-Path $dir.FullName 'basic.ini'
        if (-not (Test-Path $ini)) { continue }
        $vals = @{}; $section = ''
        foreach ($line in [IO.File]::ReadAllLines($ini)) {
            if ($line -match '^\[(.+)\]\s*$') { $section = $Matches[1]; continue }
            if ($line -match '^([^=]+)=(.*)$') { $vals["$section.$($Matches[1].Trim())"] = $Matches[2].Trim() }
        }
        foreach ($pair in @(@('SimpleOutput.FilePath', 'SimpleOutput.RecRBPrefix'), @('AdvOut.RecFilePath', 'AdvOut.RecRBPrefix'))) {
            $path = $vals[$pair[0]]
            $path = if ($path) { $path -replace '\\\\', '\' } else { [Environment]::GetFolderPath('MyVideos') }
            $prefix = $vals[$pair[1]]
            if ($null -eq $prefix) { $prefix = 'Replay' }     # OBS's default
            if (-not $prefix) { continue }                     # no prefix: can't tell clips apart, skip
            $found["$path|$prefix".ToLowerInvariant()] = [pscustomobject]@{ Dir = $path; Prefix = $prefix }
        }
    }
    @($found.Values)
}

# Deletes replay clips (name starts with the replay prefix and a space, video
# extension) last written more than $Months months ago. Recordings (no replay
# prefix) and trimmed copies (*_trim_*) are kept. Returns the files deleted,
# or with -WhatIf the files that would be.
function Invoke-ClipRetention {
    param([int]$Months = $RetentionMonths, $Sources = (Get-ReplayClipSources), [switch]$WhatIf)
    if ($Months -le 0) { return @() }
    $cutoff = (Get-Now).AddMonths(-$Months)
    $seen = @{}
    $old = New-Object Collections.Generic.List[IO.FileInfo]
    foreach ($src in @($Sources)) {
        if (-not (Test-Path -LiteralPath $src.Dir -PathType Container)) { continue }
        $start = $src.Prefix + ' '
        $files = @(Get-ChildItem -LiteralPath $src.Dir -File -ErrorAction SilentlyContinue) +
                 @(Get-ChildItem -LiteralPath $src.Dir -Directory -ErrorAction SilentlyContinue |
                   ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -ErrorAction SilentlyContinue })
        foreach ($f in $files) {
            if ($f.LastWriteTime -ge $cutoff) { continue }
            if (-not $f.Name.StartsWith($start, [StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($f.Name -match '_trim_') { continue }
            if ($VideoExtensions -notcontains $f.Extension.ToLowerInvariant()) { continue }
            if ($seen.ContainsKey($f.FullName)) { continue }
            $seen[$f.FullName] = $true
            $old.Add($f)
        }
    }
    if ($WhatIf -or $old.Count -eq 0) { return @($old) }

    $deleted = @(); $bytes = 0; $failed = 0
    foreach ($f in $old) {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $deleted += $f; $bytes += $f.Length }
        catch { $failed++ }
    }
    $msg = 'deleted {0} replay clip(s) older than {1} months ({2:N1} GB)' -f $deleted.Count, $Months, ($bytes / 1GB)
    if ($failed) { $msg += ", $failed could not be deleted (in use?)" }
    Write-Log 'retention' $msg
    $deleted
}

function Invoke-ToastAction([string]$Uri) {
    Invoke-Locked {
        $s = Read-State
        if ($Uri -match 'snooze') {
            $s.snoozeUntil = (Get-Now).AddMinutes($SnoozeMinutes).ToString('o')
            $s.graceUntil  = ''
            Save-State $s
            Write-Log 'button' "Stay off: snoozed until $($s.snoozeUntil)"
        } else {
            $s.snoozeUntil = ''
            $s.graceUntil  = ''
            Save-State $s
            if (Test-ObsRunning) {
                Write-Log 'button' 'Relaunch now: OBS was already running'
            } else {
                Start-Obs
                Write-Log 'button' 'Relaunch now: launched OBS'
            }
        }
    }
    Remove-Toast
}
