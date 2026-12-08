<p align="center">
  <img src="docs/icon.png" width="128" alt="Joule app icon">
</p>

<h1 align="center">Joule</h1>

<p align="center">
  <b>See where your MacBook’s battery actually goes.</b><br>
  Live power, per-app energy, a plain-language explanation of every lost percent – and alerts when something drains it.
</p>

<p align="center">
  <a href="https://github.com/DysphoDE/joule/releases/latest">Download</a> ·
  <a href="#how-joule-measures">How it measures</a> ·
  <a href="#build-from-source">Build from source</a>
</p>

![Joule showing where the battery went, with the menu bar panel](docs/screenshots/hero.png)

<sub>All screenshots use Joule’s built-in sample data.</sub>

## What it does

- **Where did the battery go?** Since you unplugged, Joule splits every lost percent between your apps (processor, graphics and Neural Engine), macOS services, the display, the rest of the hardware and sleep – and the parts add up to exactly what you lost. A short paragraph explains it in plain words: *“Most of it went to the display. Among apps, Safari led. At this rate a full charge lasts about 6 h 44 min.”*
- **Session timeline.** Battery level, power draw, which app was in front, when the screen was locked and when the Mac slept – in one view.
- **Live in the menu bar.** Whole-Mac watts from the power sensors, the split into apps / services / display / other hardware, a live power curve and the apps drawing right now – including what they make the graphics chip burn, so a game or a local AI model shows up with its real draw.
- **Alerts that matter.** An app pulling a lot of power (in the foreground or quietly in the background), high total drain, something keeping your Mac from sleeping, or battery lost overnight. Thresholds are adjustable, apps can be muted.
- **History.** Days as timelines (battery, charging, adapter, sleep), energy by source, top consumers, battery sessions with projected runtime, sleep drain per night and battery health.
- **Light on the battery itself.** Around 5–10 mW in the background – a full charge would run that for more than a year. Nothing is sent anywhere.
- **Languages:** English, Deutsch, Français, Español.

| History | Apps |
|---|---|
| ![History](docs/screenshots/history.png) | ![Apps](docs/screenshots/apps.png) |
| **Battery** | **Alerts** |
| ![Battery](docs/screenshots/battery.png) | ![Alerts](docs/screenshots/alerts.png) |

<details>
<summary>Dark mode</summary>

![Now, in dark mode](docs/screenshots/now-dark.png)
</details>

## Install

1. Download `Joule-x.y.z.dmg` from the [latest release](https://github.com/DysphoDE/joule/releases/latest) and drag **Joule** into **Applications**.
2. Joule is open source and not notarized by Apple, so macOS blocks the first launch. Open it once anyway:
   - **macOS 15 and later:** try to open Joule, then go to **System Settings › Privacy & Security** and click **Open Anyway**.
   - **macOS 14:** right-click Joule in Applications and choose **Open**.
   - Or in Terminal: `xattr -dr com.apple.quarantine /Applications/Joule.app`
3. Joule lives in the menu bar. Turn on **Open at login** in its settings (⌘,) so it never misses a minute.

**Requirements:** a MacBook with Apple silicon, macOS 14 Sonoma or later. No administrator rights needed.

## How Joule measures

Joule needs no root privileges and no helper daemon. It reads what macOS already exposes to a normal app:

| What | Source | Accuracy |
|---|---|---|
| Whole-Mac power | SMC power sensors (`PPBR` on battery, `PSTR` on the adapter), every 5 s (every second while you look) | Measured, reacts within seconds |
| Processor energy per app | The kernel’s counters per resource coalition (`coalition_info_resource_usage`: an app with its helpers, XPC services and child processes, or one daemon), every minute (every 3 s while you look), scaled up to the processor rail sensor (`PPMC`) | Measured counter × measured factor (1–2); includes exited processes, root daemons and `kernel_task` |
| Graphics energy per app | `gpu_energy_nj` of the same coalitions, cross-checked against the GPU driver’s own counter (IOReport `Energy Model › GPU Energy`) | Measured |
| Neural Engine energy per app | `ane_energy_nj` of the same coalitions | As billed by the kernel; no second counter exists to check it against |
| Display | SMC backlight sensor (`PDBR`) | Measured |
| Which process within an app | `proc_pid_rusage(RUSAGE_INFO_V6).ri_energy_nj` and GPU time per process (`IOAccelerator` user clients); what exited or unreadable processes used shows as “Other processes” | Measured for the processes still running |
| What keeps the Mac awake | `IOPMCopyAssertionsByProcess` | Exact |
| Other hardware | Whole-Mac power minus all apps and the display | Computed remainder |

Why not just the battery gauge? `AppleSmartBattery › PowerTelemetryData.SystemLoad` publishes one snapshot roughly once a minute: it can show 5 W during half a minute of full load and 50 W long after the load is gone. Joule only falls back to it on Macs where the sensors above are missing.

A few honest limits:

- All of these interfaces are undocumented, and their details differ between Mac models and macOS versions. Each has a fallback: no `PSTR`/`PPBR` → battery gauge; no `PPMC` → unscaled processor counters; no `PDBR` → the display stays part of “Display & hardware”; no coalition counters → per-process counters (other users’ processes estimated from `/bin/ps` CPU time and marked “≈”, exited processes lost); coalition graphics energy missing or contradicting the chip’s counter → the chip’s energy shared out by GPU time with a learned cost per app.
- Apps are grouped the way the kernel groups them: a program started from Terminal counts for Terminal, a tool an app spawns counts for that app.
- The processor counters are exact, the rails are sampled every 1–5 seconds, so very short bursts can be scaled slightly off.
- “Other hardware” grows under load: memory, voltage conversion losses and fans draw more when processor or graphics work hard, and no sensor attributes that to an app.
- Intervals that span sleep (including Power Nap dark wakes) are discarded, so sleep is never counted as awake time.
- Data recorded by versions before this split has no display and graphics values; for those periods the old “Display & hardware” remainder is shown.

## Privacy

Everything stays on your Mac in `~/Library/Application Support/Joule/history.sqlite` – per-minute data for 7 days, hourly data for 90 days. Joule makes no network connections.

## Build from source

Only the Command Line Tools are needed (`xcode-select --install`), no Xcode.

```bash
./scripts/install.sh            # check, build and install to /Applications (or update it)
./scripts/install.sh --login    # same, and turn on open at login
./scripts/check.sh              # run the checks for the measuring core
./scripts/release.sh            # build dist/Joule-x.y.z.dmg and .zip
python3 scripts/l10n.py         # extract strings, verify translations, write *.lproj
```

Useful flags:

```bash
open -n .build/Joule.app --args --demo                  # two weeks of sample data, records nothing
.build/Joule.app/Contents/MacOS/Joule --probe           # one 5 s measurement printed to the terminal
.build/Joule.app/Contents/MacOS/Joule --probe 6         # six in a row, to watch a load come and go
.build/Joule.app/Contents/MacOS/Joule --demo --snapshot shots -AppleLanguages "(en)"   # screenshots of every page
```

### Translations

The source strings are German. `scripts/l10n.py` uses the Swift compiler to extract every localizable string, checks it against [`Localization/translations.json`](Localization/translations.json) (including placeholders) and writes `Resources/*.lproj`. Adding a language means adding one column there.

### Project layout

```
Sources/JouleCore   measuring, storage, reports, alerts, explanations (no UI)
Sources/Joule       SwiftUI app: window, menu bar panel, settings
Sources/JouleChecks the checks (the Command Line Tools ship no XCTest)
scripts/            build, install, release, localization, icon and screenshot helpers
```

## License

[MIT](LICENSE)
