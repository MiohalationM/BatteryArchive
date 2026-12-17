<div align="center">

<img src="Sources/BatteryArchive/Resources/AppIcon.png" width="92" height="92" alt="BatteryArchive" />

<h1>BatteryArchive</h1>

<p>
  <strong>Native macOS menu-bar battery health, usage &amp; power monitor</strong><br />
  <sub>100% local storage, zero telemetry, zero third-party dependencies.</sub>
</p>

<p>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-0071E3?logo=apple&logoColor=white" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA043" alt="MIT License" /></a>
</p>

<p>
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

<p>
  <a href="../../releases/latest"><strong>Download DMG</strong></a> ·
  <a href="#screenshots">Screenshots</a> ·
  <a href="#features">Features</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#building-from-source">Build</a>
</p>

</div>

---

## Screenshots

| Overview | Power |
| :---: | :---: |
| ![Overview](docs/screenshots/overview.png) | ![Power](docs/screenshots/power.png) |

| Battery Health Trend | Menu Bar Popover |
| :---: | :---: |
| ![Battery Health Trend](docs/screenshots/battery.png) | ![Menu Bar Popover](docs/screenshots/popover.png) |

## Features

- **Menu Bar & Floating Panel**: Native-style tabular battery percentage crafted to sit right next to macOS's system battery icon (with an optional live wattage readout), opening an instant zero-animation Control Center–style panel with power state, system wattage, battery temperature & thermal pressure, today's usage, and battery health.
- **Sleep Control**: Clean, orthogonal **Display** (`Allow Sleep` / `Keep On`) and **Closed-Lid Mode** controls — zero-privilege keep-awake by default, and on MacBooks an independent **Closed-Lid Mode** toggle that keeps the Mac running on AC or battery with the lid closed while faithfully sleeping or keeping awake both built-in and external displays according to your chosen display setting. Supports quick presets, custom durations (1 min–24 h), wall-clock target times, one-click `+15m` / `+30m` quick extend, live ETA display, unified AC/battery scope, mandatory low-battery & thermal protection, and automatic crash/reboot sleep restoration.
- **Limit-Aware Time Estimates**: Estimates remaining runtime on battery, and uses a calibrated CC–CV charge model adapting to both unlimited (100%) and macOS charge limits (`80% / 85% / 90% / 95% / 100%`) while charging.
- **Power Analysis & Thermal Pressure**: Live system wattage, system thermal pressure & throttling-risk status, 24-hour power and temperature trends with known sleep shading and awake-period coverage, plus zero-privilege on-demand high-energy app attribution; optional Advanced Sampling in Settings unlocks CPU / GPU / DRAM breakdown.
- **Battery Usage & Health Trend**: Tracks daily screen-on/screen-off battery time, major discharge sessions, and sleep battery-drop summaries (including overnight cross-midnight sleep); permanently archives daily maximum capacity, full-charge capacity, and cycle count curves locally.
- **100% Local & Private**: Zero network requests by default and no analytics. Health history and daily summaries are stored permanently on your Mac (5-minute usage details for 30 days, 1-minute power snapshots for 24 hours); the About page offers opt-in GitHub Releases update checks.
- **Notifications & Launch at Login**: Low-battery alerts, charge-target notifications, optional sleep-timer expiry alerts, and launch at login.

## Installation

Prebuilt Release DMGs require **macOS 14.0 (Sonoma) or later (Apple Silicon)**; Intel Mac users can build locally from source (see [Building from Source](#building-from-source) below).

1. Download the latest `BatteryArchive-*.dmg` from [Releases](../../releases/latest).
2. Open the DMG and drag **BatteryArchive** into your `Applications` folder.

<details>
<summary>macOS Gatekeeper warning on first launch?</summary>

Because open-source builds are ad-hoc signed (not Apple notarized), macOS may warn when opening the app for the first time. Either option resolves it:

- Run in Terminal:
  ```bash
  xattr -dr com.apple.quarantine /Applications/BatteryArchive.app
  ```
- Or open the app once, then click **Open Anyway** at the bottom of **System Settings → Privacy & Security**.

</details>

## Permissions

- **Zero privileges by default**: Battery level, wattage, temperature, usage history, and health trends all use standard macOS `IOKit` APIs — no administrator password and no background daemon required.
- **Optional shared helper**: Enabling **Sleep Control · Closed-Lid Mode** or **Advanced Sampling** prompts for administrator authorization on demand to install or update one shared background helper. It automatically self-recovers sleep settings on boot/crash, exits when idle, and can be removed at any time under **Settings → Background Helper**.

## Building from Source

Requires Xcode (Swift 6.2+), with zero third-party dependencies (can be built locally on both Apple Silicon and Intel Macs):

```bash
swift test                    # Run unit tests
bash scripts/build-app.sh     # Build and sign the Release app
bash scripts/build-dmg.sh     # Create a verified DMG installer
bash scripts/update.sh        # Build, verify, and safely install to ~/Applications
```

## License

[MIT License](LICENSE)
