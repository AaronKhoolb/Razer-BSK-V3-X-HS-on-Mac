<h1 align="center">Razer BSK V3 X HS on Mac</h1>

<p align="center">
  Open source native macOS app for configuring Razer Basilisk V3 X
  HyperSpeed on Mac.<br/>
  DPI, report rate, button remap, lighting, scroll smoothing, battery,
  and per-app profile auto-switch — no Synapse needed.
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#features">Features</a> ·
  <a href="#dongle-or-bluetooth">Dongle or Bluetooth</a> ·
  <a href="#permissions">Permissions</a> ·
  <a href="#build-from-source">Build</a> ·
  <a href="README.zh-Hans.md">中文</a>
</p>

---

## Overview

Razer's Synapse app doesn't ship a macOS build for the Basilisk V3 X
HyperSpeed. This app fills that gap. It talks to the mouse the way
Synapse does, over the HyperSpeed dongle or over Bluetooth.

DPI, report rate, lighting, idle sleep, Low Power Mode and button
bindings are stored in the mouse's **onboard memory**, so they survive
sleep, unplugging and switching to a Windows machine. Scroll smoothing,
per-app profiles, switch-off lighting and the low-battery warning run in
the app.

<p align="center">
  <img src="screenshots/tray.png" width="360" alt="Menu bar window" />
</p>

---

## Screenshots

| Sensitivity | Report rate |
|:---:|:---:|
| ![Sensitivity](screenshots/sensitivity.png) | ![Report rate](screenshots/report-rate.png) |

| Scroll | Buttons |
|:---:|:---:|
| ![Scroll](screenshots/scroll.png) | ![Buttons](screenshots/buttons.png) |

| Lighting | Power |
|:---:|:---:|
| ![Lighting](screenshots/lighting.png) | ![Power](screenshots/power.png) |

| Profiles | General (full page) |
|:---:|:---:|
| ![Profiles](screenshots/profiles.png) | ![General](screenshots/general.png) |

| Over Bluetooth |
|:---:|
| ![Over Bluetooth](screenshots/bluetooth.png) |

---

## Features

- **Sensitivity** — up to 5 DPI stages (100–18000 dpi), per-stage X/Y
  split. Pressing the DPI button on the mouse updates the app.
- **Report rate** — 125 / 500 / 1000 Hz.
- **Scroll** — reverse direction per axis, speed multiplier (0.25–3×),
  glide of up to ~400 ms. Trackpad untouched.
- **Buttons** — remap right / scroll / side buttons to keystrokes, mouse
  clicks, media keys, DPI stage, launch a link / app / Terminal command,
  type text, hold modifiers, boss key, DPI Clutch. Bindings are written
  to the mouse like Synapse does, including a Hypershift layer. Turbo
  (rate-fire) 1–20 Hz runs in the mouse firmware.
- **Lighting** — scroll-wheel LED: Off, Static, Breath, Spectrum, Wave,
  Reactive, with full RGB, wave direction and reactive speed. Edits
  while dragging go to RAM so flash wear stays bounded. Switch the LED
  off when the display sleeps or after an idle period.
- **Power** — battery smoothed over 30 min (hides AA voltage recovery),
  idle-sleep timer with read-back check, Synapse's Low Power Mode, and a
  low-battery level that shows an on-screen warning and dims the LED.
- **Profiles** — switch by the app in front (pick apps from a searchable
  list), or turn auto-switch off and pick by hand. A default profile
  covers every other app. Import / export `.bskprofile.json`; buttons
  set to run a command or open a file are cleared on import.
- **General** — menu bar and Dock options, battery percentage, quick
  controls, launch at login, language (Follow system / English /
  简体中文), hardware info (firmware, serial, VID/PID), in-app updates,
  debug log and settings.json.
- **Menu bar** — mouse icon with battery %, dimmed while the mouse
  sleeps. Click it for a window with battery and profiles, plus
  optional quick DPI and report-rate controls; right-click for
  Settings / About / Quit (plus Install update when one is out).

---

## Dongle or Bluetooth

| | HyperSpeed dongle | Bluetooth |
|---|:---:|:---:|
| DPI stages, active stage | ✓ | ✓ |
| Lighting, switch-off lighting, low-battery dim | ✓ | ✓ |
| Battery, serial number | ✓ | ✓ |
| Scroll, button remap, profiles | ✓ | ✓ |
| Report rate (500 / 1000 Hz) | ✓ | — (about 125 Hz) |
| Idle sleep, Low Power Mode | ✓ | — |
| On-board bindings (Hypershift, Turbo, DPI button) | ✓ | saved, written on next dongle connection |

Over Bluetooth the app uses the same Razer service Synapse uses. The
mouse doesn't accept the dongle-only settings over Bluetooth, and
Synapse doesn't offer them there either. The Report rate page is hidden
while on Bluetooth.

---

## Install

1. Download the latest `Razer-BSK-V3-X-HS-<ver>.dmg` or `.app.zip` from
   the [Releases](https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac/releases)
   page.
2. Open the DMG (or unzip) and drag the app to `/Applications`.
3. First launch: the app is signed with the project's own certificate,
   not an Apple Developer ID, so macOS blocks it once. Open it, then go
   to System Settings → Privacy & Security and click **Open Anyway**.
   Or run once:
   ```
   xattr -dr com.apple.quarantine "/Applications/BSK V3 X HS.app"
   ```
4. Grant *Accessibility* and *Input Monitoring* when the app asks (see
   below).

Requires macOS 14 (Sonoma) or newer, Apple Silicon.

Updates: the app checks GitHub for new releases and installs them in
place (General → Updates, or the menu bar icon's right-click menu).

---

## Permissions

- **Input Monitoring** — talks to the mouse through the dongle.
- **Accessibility** — button remap and scroll smoothing (both use a
  CGEventTap). Granting it also covers Input Monitoring after a relaunch.
- **Bluetooth** — battery, DPI and lighting over Bluetooth.
- **Automation** (asked only when used) — opens Terminal for a button
  set to run a command.

Pages that need a missing permission show a card with a **Grant
Accessibility** or **Grant Input Monitoring** button that opens the
right System Settings screen.

Releases from 0.5.1 on are signed with the same project certificate,
so macOS keeps the permissions across updates. If a permission is stuck
(System Settings shows it on but the app says it's missing, usually
after updating from 0.5.0 or older), click the card's button: it clears
the stale record and asks again.

---

## Build from Source

```bash
git clone https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac.git
cd Razer-BSK-V3-X-HS-on-Mac

# One-time: create a stable self-signed cert so TCC permissions stick
# across rebuilds. No Apple Developer account needed.
bash setup-cert.sh

# Build
bash build.sh

# Run
open "build/BSK V3 X HS.app"
```

---

## Trademarks

**Razer™, Basilisk™, and HyperSpeed™** are trademarks of Razer USA
Ltd. This project is not affiliated with, endorsed by, or sponsored by
Razer. Product names appear only to identify the specific device this
software supports. See [NOTICE.md](NOTICE.md) for full attributions.

---

## License

MIT — see [LICENSE](LICENSE).

---

## Contributors

<a href="https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac&v=1" alt="Contributors" />
</a>
