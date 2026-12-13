# Tests for the OBS watchdog. Run:
#   powershell -NoProfile -ExecutionPolicy Bypass -File test-watchdog.ps1
# Covers every decision branch, plus the runner with fake OBS / toast / clock
# in a temp folder. Never touches the real state file, log, OBS, or toasts.
$ErrorActionPreference = 'Stop'
$tmp = Join-Path $env:TEMP ("obs-watchdog-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $tmp | Out-Null
$env:OBS_WATCHDOG_STATEDIR = $tmp
. (Join-Path $PSScriptRoot '..\obs-watchdog-common.ps1')

$script:pass = 0; $script:fail = 0
function Check($name, $got, $expect) {
    if ("$got" -eq "$expect") { $script:pass++; "PASS  $name" }
    else { $script:fail++; "FAIL  $name  expected=[$expect] got=[$got]" }
}

$BOOT  = '20260924085141.500000-240'
$BOOT2 = '20260925090000.000000-240'
$NOW   = [datetime]'2026-09-24T12:00:00'
function S($boot = $BOOT, $snooze = '', $grace = '') {
    $s = New-State; $s.lastSeenBoot = $boot; $s.snoozeUntil = $snooze; $s.graceUntil = $grace; $s
}
function D($state, $running, $now = $NOW) {
    Get-WatchdogDecision -State $state -Boot $BOOT -ObsRunning $running -Now $now
}
$later  = $NOW.AddMinutes(3).ToString('o')
$before = $NOW.AddMinutes(-1).ToString('o')

'--- decisions ---'
Check 'running, state current -> none'               (D (S) $true).Action 'none'
Check 'running, new boot -> running-update'          (D (S $BOOT2) $true).Action 'running-update'
Check 'running, toast pending -> clear toast'        (D (S $BOOT '' $later) $true).Action 'running-clear-toast'
Check 'running, snoozed -> update (snooze cleared)'  (D (S $BOOT $later '') $true).State.snoozeUntil ''
Check 'fresh state file, OBS off -> launch-boot'     (D (New-State) $false).Action 'launch-boot'
Check 'new boot, OBS off -> launch-boot'             (D (S $BOOT2) $false).Action 'launch-boot'
Check 'launch-boot records boot'                     (D (S $BOOT2) $false).State.lastSeenBoot $BOOT
Check 'just closed -> toast'                         (D (S) $false).Action 'toast'
Check 'toast sets grace to now+5min'                 (D (S) $false).State.graceUntil $NOW.AddMinutes(5).ToString('o')
Check 'grace pending -> wait-grace'                  (D (S $BOOT '' $later) $false).Action 'wait-grace'
Check 'grace expired -> relaunch-grace'              (D (S $BOOT '' $before) $false).Action 'relaunch-grace'
Check 'relaunch clears grace'                        (D (S $BOOT '' $before) $false).State.graceUntil ''
Check 'snoozed -> wait-snooze'                       (D (S $BOOT $later '') $false).Action 'wait-snooze'
Check 'snooze over -> toast again'                   (D (S $BOOT $before '') $false).Action 'toast'
Check 'garbage timer -> toast (self-heals)'          (D (S $BOOT 'not-a-date' 'junk') $false).Action 'toast'
Check 'decision does not mutate input'               ($(
        $in = S $BOOT '' $later; $null = D $in $true; $in.graceUntil)) $later

'--- restart requested by Lua (replay buffer cannot start) ---'
function DR($state, $now = $NOW) {
    Get-WatchdogDecision -State $state -Boot $BOOT -ObsRunning $true -Now $now -RestartRequested $true
}
$r0 = S; $r1 = S; $r1.restarts = '1'; $r2 = S; $r2.restarts = '2'
$rOld = S $BOOT2; $rOld.restarts = '2'
Check 'request, first time -> restart-obs'           (DR $r0).Action 'restart-obs'
Check 'request counts restarts'                      (DR $r0).State.restarts '1'
Check 'request, second time -> restart-obs'          (DR $r1).Action 'restart-obs'
Check 'request after cap -> restart-giveup'          (DR $r2).Action 'restart-giveup'
Check 'cap resets on a new boot'                     (DR $rOld).Action 'restart-obs'
Check 'new boot restart count starts at 1'           (DR $rOld).State.restarts '1'
Check 'no request -> unchanged behavior'             (D $r2 $true).Action 'none'
Check 'request ignored while OBS is off'             (Get-WatchdogDecision -State (S) -Boot $BOOT -ObsRunning $false -Now $NOW -RestartRequested $true).Action 'toast'

'--- tray: pause / off ---'
function P($until, $boot = $BOOT) { $s = S $boot; $s.pauseUntil = $until; $s }
$off = S; $off.disabled = '1'
$offOld = S $BOOT2; $offOld.disabled = '1'
Check 'paused, OBS off -> wait-pause'                (D (P $later) $false).Action 'wait-pause'
Check 'paused across a reboot -> still wait-pause'   (D (P $later $BOOT2) $false).Action 'wait-pause'
Check 'pause over -> relaunch-pause (no toast)'      (D (P $before) $false).Action 'relaunch-pause'
Check 'relaunch-pause clears the pause'              (D (P $before) $false).State.pauseUntil ''
Check 'relaunch-pause records the boot'              (D (P $before $BOOT2) $false).State.lastSeenBoot $BOOT
Check 'garbage pause -> relaunch (self-heals)'       (D (P 'junk') $false).Action 'relaunch-pause'
Check 'OBS started by hand during pause -> update'   (D (P $later) $true).Action 'running-update'
Check '... and the pause is over'                    (D (P $later) $true).State.pauseUntil ''
Check 'off, OBS off -> wait-disabled'                (D $off $false).Action 'wait-disabled'
Check 'off survives a reboot (no launch-boot)'       (D $offOld $false).Action 'wait-disabled'
Check 'off, OBS opened by hand -> hands off'         (D $off $true).Action 'wait-disabled'
Check 'off ignores Lua restart requests'             (Get-WatchdogDecision -State $off -Boot $BOOT -ObsRunning $true -Now $NOW -RestartRequested $true).Action 'wait-disabled'

'--- legacy boot format migration ---'
$legacy = S '2026-09-24T08:51:41.5000000-04:00'
Check 'old ISO boot of SAME boot is migrated'        (Update-LegacyBoot $legacy $BOOT).lastSeenBoot $BOOT
Check 'migrated + OBS off -> toast, not relaunch'    (D (Update-LegacyBoot (S '2026-09-24T08:51:41.5000000-04:00') $BOOT) $false).Action 'toast'
Check 'old ISO boot of OTHER boot is left alone'     (Update-LegacyBoot (S '2026-09-20T10:00:00.0000000-04:00') $BOOT).lastSeenBoot '2026-09-20T10:00:00.0000000-04:00'

'--- runner with fakes (temp dir) ---'
$script:obsUp = $false; $script:launches = 0; $script:toasts = 0; $script:clock = $NOW
$script:toastThrows = $false
function Get-Now { $script:clock }
function Get-BootId { $BOOT }
function Test-ObsRunning { $script:obsUp }
function Start-Obs { $script:launches++; $script:obsUp = $true; Clear-RestartRequest }
function Stop-Obs { $script:stops++; $script:obsUp = $false }
function Show-Notice { $script:notices++ }
$script:stops = 0; $script:notices = 0
function Show-Toast { if ($script:toastThrows) { throw 'toast subsystem broken' }; $script:toasts++ }
function Remove-Toast { }

Save-State (S)
Invoke-Watchdog
Check 'closed: one toast'                            $script:toasts 1
Check 'closed: grace persisted'                      ([bool](Read-State).graceUntil) $true
$script:clock = $NOW.AddMinutes(2); Invoke-Watchdog
Check 'inside grace: no second toast, no launch'     "$($script:toasts)/$($script:launches)" '1/0'
$script:clock = $NOW.AddMinutes(6); Invoke-Watchdog
Check 'grace expired: relaunched once'               $script:launches 1

# The bug this rewrite fixes: a failing toast used to stop the script before
# graceUntil was saved, so OBS was never relaunched.
$script:obsUp = $false; $script:launches = 0; $script:toastThrows = $true; $script:clock = $NOW
Save-State (S)
Invoke-Watchdog
Check 'toast throws: grace STILL persisted'          ([bool](Read-State).graceUntil) $true
Check 'toast throws: failure logged'                 ([bool](Select-String -Path $LogFile -Pattern 'TOAST FAILED' -Quiet)) $true
$script:clock = $NOW.AddMinutes(6); Invoke-Watchdog
Check 'toast throws: still auto-relaunches'          $script:launches 1
$script:toastThrows = $false

'--- buttons ---'
$script:obsUp = $false; $script:launches = 0; $script:clock = $NOW
Save-State (S $BOOT '' $later)
Invoke-ToastAction 'obs-watchdog:snooze'
Check 'snooze: snoozeUntil = now+5'                  (Read-State).snoozeUntil $NOW.AddMinutes(5).ToString('o')
Check 'snooze: grace cleared'                        (Read-State).graceUntil ''
Invoke-Watchdog
Check 'snoozed: watchdog stays quiet'                "$($script:launches)" '0'
Invoke-ToastAction 'obs-watchdog:relaunch'
Check 'relaunch button: launched'                    $script:launches 1
Invoke-ToastAction 'obs-watchdog:relaunch'
Check 'relaunch button twice: no second OBS'         $script:launches 1

'--- tray actions through the runner ---'
$script:obsUp = $true; $script:launches = 0; $script:stops = 0; $script:toasts = 0; $script:notices = 0; $script:clock = $NOW
Save-State (S)
Invoke-TrayAction 'pause:30'
Check 'pause: OBS closed'                            $script:stops 1
Check 'pause: pauseUntil = now+30'                   (Read-State).pauseUntil $NOW.AddMinutes(30).ToString('o')
$script:clock = $NOW.AddMinutes(10); Invoke-Watchdog
Check 'pause: no toast, no relaunch inside pause'    "$($script:toasts)/$($script:launches)" '0/0'
$script:clock = $NOW.AddMinutes(31); Invoke-Watchdog
Check 'pause over: relaunched once, no toast'        "$($script:toasts)/$($script:launches)" '0/1'
Check 'pause over: pause cleared'                    (Read-State).pauseUntil ''
Check 'pause over: "pause is over" notice shown'     $script:notices 1
Invoke-TrayAction 'off'
Check 'off: OBS closed'                              $script:stops 2
Check 'off: flag set'                                (Read-State).disabled '1'
$script:clock = $NOW.AddDays(3); Invoke-Watchdog
Check 'off: days later still nothing'                "$($script:toasts)/$($script:launches)" '0/1'
Invoke-TrayAction 'resume'
Check 'resume: launched'                             $script:launches 2
Check 'resume: flag cleared'                         (Read-State).disabled ''
Remove-Item $LogFile -ErrorAction SilentlyContinue
Invoke-Watchdog
Check 'after resume: steady (quiet)'                 (Test-Path $LogFile) $false
Invoke-TrayAction 'resume'
Check 'resume while running: no second OBS'          $script:launches 2
Invoke-TrayAction 'pause:15'
Invoke-TrayAction 'off'
Check 'off replaces a pause'                         "$((Read-State).pauseUntil)|$((Read-State).disabled)" '|1'
Invoke-TrayAction 'pause:15'
Check 'pause replaces off'                           (Read-State).disabled ''
$threw = $false; try { Invoke-TrayAction 'pause:0' } catch { $threw = $true }
Check 'pause:0 rejected'                             $threw $true
$threw = $false; try { Invoke-TrayAction 'reboot' } catch { $threw = $true }
Check 'unknown command rejected'                     $threw $true
Invoke-TrayAction 'resume'

'--- clip retention ---'
$vid = Join-Path $tmp 'Videos'
New-Item -ItemType Directory (Join-Path $vid 'Fortnite') | Out-Null
function Clip($rel, $daysOld) {
    $p = Join-Path $vid $rel; 'x' | Set-Content $p
    (Get-Item $p).LastWriteTime = $NOW.AddDays(-$daysOld); $p
}
$script:clock = $NOW
$oldClip   = Clip 'Fortnite\rb Jul 01 09.00 PM.mp4' 200
$oldRoot   = Clip 'rb Jun 01 09.00 PM.mkv' 200
$newClip   = Clip 'Fortnite\rb Nov 01 09.00 PM.mp4' 30
$trim      = Clip 'Fortnite\rb Jul 01 09.00 PM_trim_9m49s-9m58s.mp4' 200
$rec       = Clip 'Fortnite\2026-07-01 21-00-00.mp4' 200
$notVideo  = Clip 'Fortnite\rb notes.txt' 200
$lookalike = Clip 'Fortnite\rbx Jul 01.mp4' 200
$src = @([pscustomobject]@{ Dir = $vid; Prefix = 'rb' }, [pscustomobject]@{ Dir = $vid; Prefix = 'RB' })
$would = @(Invoke-ClipRetention -Sources $src -WhatIf)
Check 'dry run lists only old replay clips'          (($would.Name | Sort-Object) -join '|') 'rb Jul 01 09.00 PM.mp4|rb Jun 01 09.00 PM.mkv'
Check 'dry run deletes nothing'                      (Test-Path $oldClip) $true
Check 'recent clip (30 days) not listed'             @($would | Where-Object { $_.Name -like 'rb Nov*' }).Count 0
Remove-Item $LogFile -ErrorAction SilentlyContinue
$gone = @(Invoke-ClipRetention -Sources $src)
Check 'deleted the 2 old clips'                      $gone.Count 2
Check 'old clip gone, old root clip gone'            "$(Test-Path $oldClip)/$(Test-Path $oldRoot)" 'False/False'
Check 'kept: new clip, trim, recording, non-video, lookalike' "$(Test-Path $newClip)/$(Test-Path $trim)/$(Test-Path $rec)/$(Test-Path $notVideo)/$(Test-Path $lookalike)" 'True/True/True/True/True'
Check 'deletion logged'                              ([bool](Select-String -Path $LogFile -Pattern 'deleted 2 replay clip' -Quiet)) $true
Remove-Item $LogFile -ErrorAction SilentlyContinue
Check 'nothing old -> nothing deleted'               @(Invoke-ClipRetention -Sources $src).Count 0
Check 'nothing old -> no log line'                   (Test-Path $LogFile) $false
$x = Clip 'Fortnite\rb Jan 01 01.00 AM.mp4' 400
Check 'Months 0 keeps everything'                    @(Invoke-ClipRetention -Sources $src -Months 0).Count 0
Check 'missing folder is skipped'                    @(Invoke-ClipRetention -Sources @([pscustomobject]@{ Dir = (Join-Path $tmp 'nope'); Prefix = 'rb' })).Count 0

'--- clip sources from OBS profiles ---'
$ObsConfigDir = Join-Path $tmp 'obs-cfg'
$prof = Join-Path $ObsConfigDir 'basic\profiles\Game'
New-Item -ItemType Directory $prof | Out-Null
@"
[Output]
Mode=Advanced

[SimpleOutput]
FilePath=D:\\Clips
RecRBPrefix=rb

[AdvOut]
RecFilePath=C:\\Users\\me\\Videos
RecRBPrefix=
"@ | Set-Content (Join-Path $prof 'basic.ini')
$srcs = @(Get-ReplayClipSources)
Check 'path unescaped, prefix read'                  (($srcs | ForEach-Object { "$($_.Dir)|$($_.Prefix)" }) -join ';') 'D:\Clips|rb'
Check 'empty prefix is skipped (cannot tell clips apart)' @($srcs | Where-Object { $_.Dir -like 'C:*' }).Count 0
$prof2 = Join-Path $ObsConfigDir 'basic\profiles\Untitled'
New-Item -ItemType Directory $prof2 | Out-Null
"[AdvOut]`nRecFilePath=E:\\V`n" | Set-Content (Join-Path $prof2 'basic.ini')
Check 'missing prefix -> OBS default Replay'         (@(Get-ReplayClipSources) | Where-Object { $_.Dir -eq 'E:\V' }).Prefix 'Replay'

'--- launch-boot runs retention ---'
$script:obsUp = $false; $script:clock = $NOW
$script:retentionRuns = 0
function Invoke-ClipRetention { $script:retentionRuns++ }
Save-State (S $BOOT2)
Invoke-Watchdog
Check 'new boot: retention ran once'                 $script:retentionRuns 1
$script:obsUp = $false; Invoke-Watchdog
Check 'same boot: retention not run again'           $script:retentionRuns 1

'--- state file robustness ---'
Set-Content $StateFile '{ this is not json'
Check 'corrupt state file -> fresh state'            (Read-State).lastSeenBoot ''
Save-State (S)
Check 'atomic save leaves no temp file'              (Test-Path "$StateFile.tmp") $false
Check 'saved file round-trips'                       (Read-State).lastSeenBoot $BOOT

'--- crash marker cleanup (Safe Mode prompt) ---'
$sd = Join-Path $tmp 'sentinel'
New-Item -ItemType Directory $sd | Out-Null
$SentinelDir = $sd
'x' | Set-Content (Join-Path $sd 'run_aaaa')
'x' | Set-Content (Join-Path $sd 'run_bbbb')
'x' | Set-Content (Join-Path $sd 'keep_me.txt')
Check 'clears both stale run_* markers'              (Clear-ObsCrashFlag) 2
Check 'no run_* markers left'                        @(Get-ChildItem $sd -Filter 'run_*').Count 0
Check 'unrelated files untouched'                    (Test-Path (Join-Path $sd 'keep_me.txt')) $true
Check 'nothing to clear -> 0'                        (Clear-ObsCrashFlag) 0
$SentinelDir = Join-Path $tmp 'does-not-exist'
Check 'missing sentinel dir -> 0, no error'          (Clear-ObsCrashFlag) 0

'--- quiet runs write nothing ---'
Remove-Item $LogFile -ErrorAction SilentlyContinue
$script:obsUp = $true; Save-State (S)
1..5 | ForEach-Object { Invoke-Watchdog }
Check 'steady state: no log lines'                   (Test-Path $LogFile) $false

'--- legacy state is migrated and SAVED even when nothing else happens ---'
$script:obsUp = $true
Save-State (S '2026-09-24T08:51:41.5000000-04:00')
Invoke-Watchdog
Check 'legacy boot persisted in new format'          (Read-State).lastSeenBoot $BOOT
Remove-Item $LogFile -ErrorAction SilentlyContinue
Invoke-Watchdog
Check 'after migration: quiet again'                 (Test-Path $LogFile) $false

'--- restart request through the runner ---'
$script:obsUp = $true; $script:launches = 0; $script:stops = 0; $script:notices = 0
$script:clock = Get-Date   # request-age check compares to the file's real mtime
Save-State (S)
'x' | Set-Content $RequestFile
Invoke-Watchdog
Check 'fresh request (<5 s) is not trusted yet'      "$($script:stops)/$($script:launches)" '0/0'
(Get-Item $RequestFile).LastWriteTime = (Get-Date).AddSeconds(-30)
Invoke-Watchdog
Check 'request: OBS stopped and relaunched'          "$($script:stops)/$($script:launches)" '1/1'
Check 'request: restart counted'                     (Read-State).restarts '1'
Check 'request: logged'                              ([bool](Select-String -Path $LogFile -Pattern 'restarted OBS \(1/2' -Quiet)) $true
'x' | Set-Content $RequestFile; (Get-Item $RequestFile).LastWriteTime = (Get-Date).AddSeconds(-30)
Invoke-Watchdog
'x' | Set-Content $RequestFile; (Get-Item $RequestFile).LastWriteTime = (Get-Date).AddSeconds(-30)
Invoke-Watchdog
Check 'third request this boot: no third restart'    "$($script:stops)/$($script:launches)" '2/2'
Check 'gave up: user notified once'                  $script:notices 1
Check 'gave up: request file removed'                (Test-Path $RequestFile) $false
Invoke-Watchdog
Check 'after giving up: quiet again'                 "$($script:stops)/$($script:notices)" '2/1'

'--- NVENC readiness wait ---'
$origNvencReady = ${function:Test-NvencReady}
$script:waits = 0; $script:nvencOkAfter = 2; $script:nvencCalls = 0
function Test-NvencReady { $script:nvencCalls++; $script:nvencCalls -gt $script:nvencOkAfter }
function Wait-Seconds([int]$n) { $script:waits += $n }
Check 'NVENC ready after 2 failed checks -> waited 10 s' (Wait-NvencReady) 10
$script:nvencCalls = 0; $script:nvencOkAfter = 0; $script:waits = 0
Check 'NVENC ready at once -> no wait'               (Wait-NvencReady) 0
$script:nvencCalls = 0; $script:nvencOkAfter = 1000; $script:waits = 0
Check 'NVENC never ready -> -1 (launch anyway)'      (Wait-NvencReady) -1
Check 'NVENC never ready -> bounded wait'            $script:waits $NvencWaitSec

'--- portability: OBS location + GPU gate ---'
# Restore the real Test-NvencReady, then prove it does not block without an NVIDIA GPU.
Set-Item Function:\Test-NvencReady $origNvencReady
function Test-HasNvidiaGpu { $false }
$NvencTest = Join-Path $tmp 'obs-nvenc-test.exe'; 'x' | Set-Content $NvencTest
Check 'no NVIDIA GPU -> NVENC check passes at once'   (Test-NvencReady) $true
Check 'no nvenc test exe -> passes'                   ($(
        $NvencTest = Join-Path $tmp 'missing.exe'; Test-NvencReady)) $true
$fake = Join-Path $tmp 'fake-obs\bin\64bit'; New-Item -ItemType Directory $fake | Out-Null
$fakeExe = Join-Path $fake 'obs64.exe'; 'x' | Set-Content $fakeExe
$env:OBS_WATCHDOG_OBSEXE = $fakeExe
Check 'OBS_WATCHDOG_OBSEXE override wins'             (Find-ObsExe) $fakeExe
$env:OBS_WATCHDOG_OBSEXE = Join-Path $tmp 'nope.exe'
Check 'bad override is ignored'                       ((Find-ObsExe) -ne (Join-Path $tmp 'nope.exe')) $true
Check 'detection always returns an obs64.exe path'    ((Find-ObsExe) -like '*\obs64.exe') $true
Remove-Item Env:\OBS_WATCHDOG_OBSEXE

Remove-Item $tmp -Recurse -Force
Remove-Item Env:\OBS_WATCHDOG_STATEDIR
"`n$($script:pass) passed, $($script:fail) failed"
if ($script:fail) { exit 1 }
