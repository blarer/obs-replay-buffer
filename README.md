<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/header-dark.svg">
  <img src="docs/header-light.svg" width="100%" alt="obs-replay-buffer">
</picture>
</p>

A replay buffer for Windows that is always on. Press one key in any game and
the last few minutes land in `Videos\<game>\`, sorted by the game that was on
screen. A small watchdog keeps OBS open and the buffer running, through reboots
and crashes.

It works on Windows 10 and 11 with OBS Studio 28 or newer. No admin rights and
no OBS plugins.

**Never used OBS or a terminal?** Follow
[docs/GETTING-STARTED.md](docs/GETTING-STARTED.md), which goes click by click.

## what it does

| Piece | What it does |
| --- | --- |
| `obs-replay-flush.lua` | Runs inside OBS. After every save it restarts the buffer (so clips never overlap), moves the clip into `Videos\<game>\`, and restarts the buffer if OBS ever drops it. The folder is chosen by sampling which app had focus during the clip, so alt-tabbing to Discord before you press the key does not matter. |
| `obs-replay-watchdog.ps1` + `obs-watchdog-gate.vbs` | Scheduled task, once a minute. First run after boot launches OBS minimized with the buffer on. If you close OBS it shows a toast with **Relaunch now** / **Stay off 5 min**, and relaunches anyway after 5 minutes of no answer. If the Lua script reports the buffer cannot start (NVENC not ready after boot, etc.) it restarts OBS, up to twice per boot. |
| `obs-tray.exe` (built from `obs-tray.cs`) | Tray icon, started at logon. Red dot: clipping. Amber: paused. Dark: off. Gray: OBS not running yet. Click it to **Pause for** 15 min to 4 h or a custom time (OBS closes and comes back by itself when the time is up, even after a reboot), **Turn off (until I resume)**, **Resume now**, or open the clips folder. |
| Notifications | All of them (OBS closed, recovery gave up, pause over) come from `obs-tray.exe` under their own name, **OBS Replay Buffer**, with the red-dot icon, so they can be muted on their own in Settings > System > Notifications. |
| Clip cleanup | Once per boot the watchdog deletes replay clips older than 4 months: files named with your replay prefix (e.g. `rb ...mp4`) in the output folder and its game subfolders. Recordings and trimmed copies (`*_trim_*`) are never touched. |
| `setup.ps1` | Installs all of the above in one go. Also `-Status` and `-Uninstall`. |
| `tools/sort_clips.py` | Optional. Re-sorts clips that were already filed under the wrong folder by looking at the video content. Needs Python with numpy and Pillow, and ffmpeg. |

## install

1. Install [OBS Studio](https://obsproject.com). Start it once, finish the
   first-run wizard (pick "Optimize just for recording"), then close it.
2. Get this repo. Either `git clone https://github.com/blarer/obs-replay-buffer`
   or download the ZIP and extract it. Put the folder somewhere permanent
   (for example `C:\Users\<you>\obs-replay-buffer`), because everything runs
   from inside it. Moving the folder later means re-running setup.
3. Double-click **`setup.cmd`** (or from a terminal:
   `powershell -ExecutionPolicy Bypass -File setup.ps1`).

Setup will:

- find your OBS install (regular, Steam, or a portable one, see [troubleshooting](#troubleshooting)),
- close OBS if it is open, so its settings can be edited,
- turn on the replay buffer in every OBS profile (the last 2 minutes, unless you
  already set a length) and set **Alt+Z** as the save key if you don't already
  have one (existing hotkeys are kept),
- register `obs-replay-flush.lua` in your OBS scene collection,
- register the toast-button handler (per-user, HKCU only),
- register the scheduled task **OBS Replay Buffer Watchdog** running as you,
- build the tray icon with the C# compiler built into Windows and start it at
  logon (HKCU Run key),
- start OBS minimized to the tray,
- print a status report for every piece.

Then play something, press Alt+Z and look in `Videos\<GameName>\`.

### check it later

```
powershell -ExecutionPolicy Bypass -File setup.ps1 -Status
```

Prints the OBS path, whether the script is registered and loaded, the state of
each profile, the scheduled task's last result, and the last watchdog log lines.

### uninstall

Double-click **`uninstall.cmd`**. Removes the scheduled task, the protocol
handler, the tray icon and the script entry from OBS. Your OBS settings and
clips are left alone.

## use

Press your save key (Alt+Z by default) while you play. Everything else runs by
itself; the tray icon pauses it or turns it off.

### how the folder is chosen

The Lua script samples the foreground window once a second (cached per window
handle, so the steady-state cost is a pointer compare). When you save, it
scores only the samples inside the clip's own time window:

- real apps (games, Blender, whatever) win by weighted focus time,
- fullscreen windows count double,
- Discord, Steam, Spotify, OBS, Task Manager and similar are "pass-through":
  they only decide the folder if nothing else was focused,
- Explorer, Start menu and other shell surfaces fall back to `Desktop`.

So "desktop, launch Fortnite, play, tab to Discord, press Alt+Z" lands in
`FortniteClient-Win64-Shipping\`. Edit `DESKTOP_APPS` / `OVERLAY_APPS` at the
top of `obs-replay-flush.lua` if an app is in the wrong tier, then reload the
script in OBS (Tools > Scripts > reload icon).

### settings

Length, size and hotkey live in OBS's own settings: Settings > Output > Replay
Buffer for length and size, Settings > Hotkeys > "Save Replay" for the key. The script reads the buffer length from OBS at save time.

The watchdog's grace and snooze windows (5 min each), the per-boot restart
cap (2) and the clip retention (`$RetentionMonths = 4`; `0` keeps clips
forever) are at the top of `obs-watchdog-common.ps1`.

### without an NVIDIA GPU

That works too. The only NVIDIA-specific bit is a wait-for-NVENC check before
launching OBS after boot; it is skipped when no NVIDIA adapter is present.
Use whatever encoder OBS offers you (AMD, Intel QSV, x264).

## tests

```
run-tests.cmd
```

Seven suites. None of them touch your real OBS config. The PowerShell
suites run anywhere. The Lua suites need `lua` and `luajit` on PATH
(`scoop install lua luajit`, or any Lua 5.x + LuaJIT builds); they are skipped
if missing. `tests\test-gate.ps1` needs OBS to be running.

The [fresh-pc workflow](.github/workflows/fresh-pc.yml) tries the whole thing on
a clean Windows machine: it installs OBS, runs `setup.ps1`, saves a replay from
inside OBS, checks that it was sorted into a folder, runs the suites and
uninstalls.

## troubleshooting

- **Clips go to `Videos\` root, not a subfolder.** The script isn't loaded.
  Run `setup.ps1 -Status`; if it says the OBS log doesn't show the script,
  open OBS > Tools > Scripts and check for an error under
  `obs-replay-flush.lua`.
- **The "OBS closed" toast has no buttons / buttons do nothing.** The
  protocol handler is missing. Re-run setup.
- **OBS opens a "Safe Mode?" dialog after a crash.** The watchdog clears the
  crash marker before relaunching, so this only happens if you start OBS by
  hand. Pick "Run normally".
- **Replay buffer keeps failing to start after boot.** The script asks the
  watchdog to restart OBS after 3 failed starts (max 2 restarts per boot),
  then shows a notice. Check `obs-watchdog.log` next to the scripts and OBS's
  own log for the encoder error.
- **I use a portable OBS.** Give setup both paths, and store them for the
  watchdog, which looks them up by itself:

  ```
  setx OBS_WATCHDOG_OBSEXE "D:\obs\bin\64bit\obs64.exe"
  setx OBS_WATCHDOG_OBSCONFIG "D:\obs\config\obs-studio"
  powershell -ExecutionPolicy Bypass -File setup.ps1 -ObsExe "D:\obs\bin\64bit\obs64.exe" -ObsConfig "D:\obs\config\obs-studio"
  ```

  Then sign out of Windows and in again, so the scheduled task sees them.

## layout

```
setup.ps1 / setup.cmd / uninstall.cmd   installer
obs-replay-flush.lua                     the OBS script
obs-replay-watchdog.ps1                  watchdog entry (Task Scheduler -> gate.vbs -> this)
obs-watchdog-common.ps1                  all watchdog logic (pure decision function + runners)
obs-watchdog-gate.vbs                    25 ms pre-check so PowerShell only starts when needed
obs-watchdog-action.ps1 / run-hidden.vbs toast button + tray menu handler
obs-tray.cs                              tray icon source (setup builds obs-tray.exe)
obs-watchdog-task.template.xml           scheduled task, filled in by setup
run-tests.cmd / tests/                   test suites
tools/                                   optional after-the-fact visual clip sorter
docs/                                    design notes, flow chart, history
```

## docs

- [GETTING-STARTED.md](docs/GETTING-STARTED.md): the install, click by click.
- [CLIP-SORTING-DETECTION.md](docs/CLIP-SORTING-DETECTION.md): how clips are sorted, live and afterwards.
- [OBS-flow.mmd](docs/OBS-flow.mmd): a flow chart of the watchdog and the script.
- [OBS-REBUILD-FROM-SCRATCH.md](docs/OBS-REBUILD-FROM-SCRATCH.md): the same setup by hand. `setup.ps1` replaced it; kept for the reasoning.
- [OBS-REPLAY-SETUP.md](docs/OBS-REPLAY-SETUP.md) and [OBS-FLOW-AND-SIMPLIFY.md](docs/OBS-FLOW-AND-SIMPLIFY.md): notes on the older design, kept for history.

## licence

MIT, see [LICENSE](LICENSE).
