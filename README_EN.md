<div align="center">

<img src="Sources/BatteryArchive/Resources/AppIcon.png" width="84" height="84" alt="BatteryArchive" />

# BatteryArchive

**Native macOS menu-bar battery health, usage & power monitor**

100% Local · Zero Dependencies · Zero Privilege by Default · English & 中文 · Native macOS Feel

<p>
  <a href="https://github.com/MiohalationM/BatteryArchive/actions/workflows/build.yml">
    <img src="https://github.com/MiohalationM/BatteryArchive/actions/workflows/build.yml/badge.svg" alt="Build" />
  </a>
  <a href="https://github.com/MiohalationM/BatteryArchive/releases/latest">
    <img src="https://img.shields.io/github/v/release/MiohalationM/BatteryArchive?color=0c8f6c&label=release" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-0071E3?logo=apple&logoColor=white" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-2EA043" alt="MIT License" />
  </a>
</p>

<p>
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

<p>
  <a href="https://github.com/MiohalationM/BatteryArchive/releases/latest"><strong>Download DMG</strong></a> ·
  <a href="#highlights">Highlights</a> ·
  <a href="#screenshots">Screenshots</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#build-from-source">Build from Source</a>
</p>

<br />

<a href="docs/screenshots/overview.png">
  <img src="docs/screenshots/overview.png" alt="BatteryArchive Overview" width="92%" />
</a>

</div>

---

## Highlights

<table>
  <tr>
    <td width="50%" valign="top">
      <h4>🔋 Native Menu Bar Readout & Instant Panel</h4>
      <p>Tuned to match macOS's menu bar typography and auto light/dark inversion with three styles (Percentage, Power Only, or Both with signed <code>+W / -W</code>); click for a zero-delay floating panel.</p>
    </td>
    <td width="50%" valign="top">
      <h4>🔌 Zero-Privilege Charger Protocol & PDO Tiers</h4>
      <p>Detects active <code>USB-C</code> / <code>MagSafe 3</code> ports, <code>USB-PD 2.0 / 3.0 / 3.1 EPR / PPS</code> handshakes, E-Marker cables, negotiated wattage, and expandable adapter power tiers.</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h4>⚡ Power Analysis, Thermal State & Top Apps</h4>
      <p>Zero-privilege live system wattage, thermal pressure & throttling risk, 24h trends with sleep shading, on-demand high-energy app attribution, plus optional CPU / GPU / DRAM breakdown.</p>
    </td>
    <td width="50%" valign="top">
      <h4>☕ Intuitive Sleep & Closed-Lid Control</h4>
      <p>Three mutually exclusive modes (Prevent Idle / Keep Display On / Closed-Lid Awake) with presets, target-time timers, one-click extensions, low-battery/thermal guards, and crash recovery.</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h4>📊 Usage Timeline, Permanent Archive & Smart Estimates</h4>
      <p>Daily screen-on/off timelines with sleep-drop bridges and a permanent local health archive; EWMA discharge runtime and C-rate adaptive CC–CV charge estimates for <code>80%–100%</code> limits.</p>
    </td>
    <td width="50%" valign="top">
      <h4>🌐 Bilingual, Private & Lightweight</h4>
      <p>Follows macOS language automatically with instant English / Simplified Chinese switching in Settings. Zero telemetry and zero network traffic except opt-in GitHub update checks.</p>
    </td>
  </tr>
</table>

---

## Screenshots

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <a href="docs/screenshots/power.png">
        <img src="docs/screenshots/power.png" alt="Power Analysis" width="100%" />
      </a>
      <br />
      <b>Power & Thermal Analysis</b>
      <br />
      <sub>Live wattage, component breakdown, high-energy apps & 24h trends</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <a href="docs/screenshots/battery.png">
        <img src="docs/screenshots/battery.png" alt="Battery Usage & Health" width="100%" />
      </a>
      <br />
      <b>Usage Timeline & Health</b>
      <br />
      <sub>Daily battery timeline, sleep-drop hover & permanent health archive</sub>
    </td>
  </tr>
</table>

<p align="center">
  <a href="docs/screenshots/popover.png">
    <img src="docs/screenshots/popover.png" alt="Menu Bar Panel" width="320" />
  </a>
  <br />
  <b>Menu Bar Control Panel</b><br />
  <sub>Power state, wattage, thermal pressure & one-click keep-awake</sub>
</p>

<p align="center">
  <a href="docs/screenshots/menubar.png">
    <img src="docs/screenshots/menubar.png" alt="Menu Bar Live Screenshot" width="132" />
  </a>
  <br />
  <b>Menu Bar in Action</b><br />
  <sub>Recommended next to macOS's built-in battery icon for a seamless native look</sub>
</p>

> [!TIP]
> **Tip: Place the percentage right next to the system battery icon**
> 1. **Reorder menu bar icons**: Hold **`⌘ Command`**, drag BatteryArchive's percentage next to the system battery icon, and release.
> 2. **Avoid duplicates**: Turn off macOS's built-in **Show Percentage** in **System Settings** (Control Center / Menu Bar → Battery).

---

## Installation

Prebuilt DMG requires **macOS 14.0+ (Apple Silicon)**. Intel Macs can build locally from source below.

1. Download the latest `BatteryArchive-*.dmg` from [Releases](https://github.com/MiohalationM/BatteryArchive/releases/latest).
2. Open the DMG and drag **BatteryArchive** to `Applications`.

<details>
<summary>macOS says "cannot be verified" or "damaged" on first launch?</summary>

Open-source builds are ad-hoc signed (not notarized by Apple). Allow launch with either option:

- Run in Terminal: `xattr -dr com.apple.quarantine /Applications/BatteryArchive.app`
- Or try opening once, then click **Open Anyway** in **System Settings → Privacy & Security**

</details>

<details>
<summary>Permissions & local data retention</summary>

- **Zero privilege by default**: Battery status, charger protocol/PDO tiers, system wattage, temperature, thermal pressure, high-energy app attribution, and health history require no admin password and install no background service.
- On supported Macs, system power readings come from a 1 Hz hardware sensor. The app polls every 5 seconds while a window or popover is visible and every 15 seconds in the background. Power source changes trigger additional reads. History uses one-minute aggregates.
- **On-demand helper**: Requested only if you enable **Closed-Lid Mode** or **Advanced Sampling**. Exits automatically when idle and can be removed anytime in **Settings**.
- **Data retention**: Health history and daily summaries are kept permanently; 5-minute usage details for 30 days; 1-minute power snapshots for 24 hours—all stored locally.

</details>

---

## Build from Source

Requires Xcode (Swift 6.2+) with zero third-party dependencies (Apple Silicon & Intel):

```bash
swift test                    # Run unit tests
BA_RUN_BENCHMARKS=1 swift test -c release --filter ArchivePerformanceTests  # Benchmark archive I/O in a temporary directory
bash scripts/build-app.sh     # Build and sign Release app
bash scripts/build-dmg.sh     # Package public ad-hoc DMG
bash scripts/update.sh        # Build, verify, and install to ~/Applications
```

---

## License

[MIT License](LICENSE)
