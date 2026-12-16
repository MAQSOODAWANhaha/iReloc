<div align="center">
  <img src="docs/icon.png" alt="iReloc Icon" width="96" height="96" />
  <h1>iReloc</h1>
  <p><strong>On-Device Virtual Accessory GPS Location Simulator for iPhone &amp; iPad</strong></p>
  <p>
    Built with Swift &amp; Objective-C · 6 Languages (English, Simplified/Traditional Chinese, Japanese, Korean, Arabic) · Accessory-Level Location Injection via Native Virtual Accessory
  </p>
  <p>
    <a href="./README.md">中文</a> · <strong>English</strong> · <a href="./README_ja.md">日本語</a> · <a href="./README_ar.md">العربية</a> · <a href="https://ireloc.com">Website iReloc.com ↗</a>
  </p>
  <p>
    <a href="https://ireloc.com"><img src="https://img.shields.io/badge/Website-iReloc.com-33B8FF?style=flat-square" height="20" /></a>
    <a href="#system-compatibility"><img src="https://img.shields.io/badge/Platform-iOS%20%7C%20iPadOS%2016.0%2B-0A84FF?style=flat-square" height="20" /></a>
    <a href="#building-from-source"><img src="https://img.shields.io/badge/Stack-Swift%20%7C%20ObjC-F05138?style=flat-square" height="20" /></a>
    <a href="#disclaimer--license"><img src="https://img.shields.io/badge/License-AGPL--3.0-red?style=flat-square" height="20" /></a>
  </p>
</div>

---

## Update Notes

> [!IMPORTANT]
> **Origin & Credits**: The original project [Reukix/Reloc](https://github.com/Reukix/Reloc) has been discontinued. This repository is a modified and improved fork built on top of it — sincere thanks to the original author.
>
> **Anti-Reselling Notice & Disclaimer**: This project is free, open source, and **strictly for development and debugging purposes only**. Never pay anyone for this software. Do not use this project for any illicit, gray-market, or unlawful purposes; users assume full responsibility for any misuse.

Key improvements over the original project:

- **Anti-Reselling & Disclaimer**: Added clear anti-reselling notices and legal disclaimers.
- **MFi-v3 credentials** are embedded in encrypted form. The app can still use them, so keep any IPA containing credentials private.
- **Comprehensive AI-Assisted UI & UX Polish**: Refined the UI and interaction experience across all screens with AI assistance for a cleaner interface and smoother, friendlier interactions.
- **Location diagnostics and background operation** include checks for target changes, reconnections and background permissions. You can inspect location updates separately from accessory traffic.
- **Copy & Localization Refinements**: Polished user-facing copy across all 6 languages into clear, plain guidance and added Settings navigation hints to the PiP refresh overlay.
- **Global Multi-Source Search & Map Share Link Resolution**: Added Global / Nearby search scopes aggregating Apple `MKLocalSearch`, `CLGeocoder`, Komoot `Photon`, and OpenStreetMap `Nominatim` concurrently, with mixed-script & bare street address normalization (`85 Westcombe Ave`, `307 Towne Avenue South`) and street-level fallback; supports pasting shared links from Google Maps / `maps.app.goo.gl`, Apple Maps, OpenStreetMap, Amap, Baidu, and `geo:` URIs.
- **Manual update checks** run from Settings. The app does not check for or require an update at launch.
- **Architecture and testing** changes reorganized `iReloc/` into clean layered modules, decoupled high-frequency SwiftUI state (`AppChromeState`, `ProtocolLogStore`) and background GPX/backup parsing (with XXE protection), added the `iRelocTests` unit-test suite, and set up GitHub Actions workflows that build without Apple signing certificates.

---

## Overview

**iReloc** simulates location on iPhone and iPad. It creates a local accessory connection and iAP2 endpoint using `CoreAccessories`, streams NMEA-0183 (`$GPGGA` / `$GPRMC`) messages after MFi-v3 authentication, and checks the location updates that `CoreLocation` delivers to the app.

The on-device channel can run over cellular. It requires no physical accessory, computer, pairing file, VPN, proxy or Wi-Fi. Check the latest fix to see whether updates are still arriving.

**Network use and privacy**

Maps, search, address lookups and elevation queries may use the network. At launch, iReloc tries to resolve the target address. If the system lookup fails, fallback providers Nominatim or BigDataCloud may receive the target coordinates.

<p align="center">
  <img src="docs/home_en.jpg" alt="iReloc Home Screen" width="300" />
</p>

---

## Key Features

| Module | Capabilities |
| :--- | :--- |
| **Fixed Pin Location** | Tap-to-pick on map, **Global / Nearby** 4-source concurrent search (Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim`, with mixed-language & bare street normalization), direct coordinate parsing from pasted Google Maps / `maps.app.goo.gl` / Apple Maps / OSM / Amap / Baidu / `geo:` links, manual WGS-84 / GCJ-02 coordinate & altitude entry, automatic real terrain elevation lookup, multi-tier reverse geocoding fallback, distance from the last known device position with >15 km warning, and hot-swapping target pins during an active session |
| **Route Simulation** | Supports **Road Routing** (multi-waypoint road snapping with long-press drag adjustment), **Freehand Drawing** (single-finger track/park loop drawing with automatic smooth loop closure), and **GPX Import/Export** (GPX 1.0/1.1), plus **Mid-Route Start** (drag start progress slider to launch anywhere along a route); includes 4 presets (Walk / Run / Cycle / Drive), live speed control with **pace (`min/km`) display**, realistic pace fluctuation & corner deceleration, optional **brief traffic-light/rest stops**, Single / Round Trip / Closed Loop modes, and **auto-stop by target distance or lap count** |
| **Virtual Joystick** | Dedicated **360° floating virtual joystick** free-roam mode with real-time steering, 4 speed presets plus continuous speed adjustment, and **heading-locked auto-cruise** |
| **Multi-Source Maps & Datum** | Defaults to native **Apple Maps (`MapKit`)** with accurate Mainland China polygon GCJ-02 ↔ WGS-84 bidirectional correction (zero shift in HK/MO/TW and overseas); includes API-key-free pure WGS-84 tile maps (**Esri Global Street / OpenStreetMap / Esri Global Satellite**); optional ±0.6 m natural micro-jitter and toggleable Dynamic Island / status bar background indicator |
| **On-device connection and refresh** | Reconnection attempts after a disconnect, an optional Picture in Picture (PiP) guide with automatic countdowns of 7 or 18 seconds or a choice of 7, 15 or 30 seconds, and optional proxy rules |
| **Background location** | Native background location updates, an event-driven loop, a monotonic clock and attempts to recover after interruptions. Continued use consumes power. |
| **Shortcuts & Automation** | 4 native iOS **Apple Shortcuts (App Intents)**: **Start Virtual Location**, **Start Saved Route**, **Start Location at Coordinates** (WGS-84 / GCJ-02), and **Stop Virtual Location** (all with optional PiP refresh guide toggle); also supports `ireloc://start`, `ireloc://route`, `ireloc://favorite`, and `ireloc://stop` URL schemes |
| **Data & Diagnostics** | Saved places with **group tags, keyword search, and full editing (coordinates / altitude / notes)**; **JSON full-library backup/migration with deduplicated merge import**; 6 built-in UI languages (EN / zh-Hans / zh-Hant / JA / KO / AR with full RTL layout); optional manual **Check GitHub Releases** in Settings (no forced updates); live `CoreLocation` telemetry dashboard and protocol logs |

---

## Comparison with Other Location Solutions

These are typical approaches. For third-party tools, check the requirements and compatibility of the specific version.

| Feature | iReloc (virtual accessory) | Network location rewriting | Developer simulation |
| :--- | :--- | :--- | :--- |
| How it works | Sends positions over an on-device accessory channel | Processes location data at the network layer | Supplies positions through development tools |
| Dependencies | Signed app and valid MFi-v3 credentials. The channel requires no VPN. | Network tool and system configuration | Development tools and device settings |
| What to check | Connection, subscription and recent location updates | Network tool status | Development session and device connection |

The system reports `isProducedByAccessory` and `isSimulatedBySoftware` per fix. Treat missing flags as unknown.

---

## System Compatibility

| Device / OS | Status | Notes |
| :--- | :---: | :--- |
| **iPhone · iOS 16.0+** | Minimum deployment target | Verify behavior on the specific device, OS version and build. |
| **iPad · iPadOS 16.0+** | Minimum deployment target | Verify Wi-Fi and cellular models individually. |

> The local virtual accessory channel requires valid **MFi-v3** credentials to pass system accessory authentication.

---

## Usage

1. Open iReloc. In **Pin** mode, pick a spot on the map, search globally or nearby (supporting mixed-language and bare street addresses), paste a shared map link (such as `maps.app.goo.gl`, Apple Maps, Amap, or Baidu), or enter WGS-84 coordinates manually (terrain elevation is fetched automatically and can also be overridden), then tap **Start Location**.
2. Tap the status at the top left of the map to open **Telemetry & Logs**. Check the latest update time, coordinates, source and accuracy.
3. **Accessory GPS Confirmed** means iReloc recently received a qualifying accessory fix. Verify other apps separately. If a refresh is suggested, check the reason before retrying or using the PiP guide.
4. Tap **Stop & Restore** when finished and wait for a fresh fix from the device.

> The map pin represents the target or simulated progress. Handshakes and ACKs show communication progress. Without a fresh fix, the current position is unknown.
>
> The **[Anti-Snapback Proxy Rules](#anti-snapback-proxy-rules)** are optional. They cannot guarantee a stable fix.

---

## Anti-Snapback Proxy Rules

Optional rules are available in Settings. A network path change cannot confirm that a rule matched. Rules may affect other services.

**Surge (`.sgmodule`) / Shadowrocket (`.module`) / Loon (`.plugin`)**

```ini
#!name=iReloc Anti-Snapback
#!desc=Optional iReloc rules. Results and side effects depend on the network and client.

[Rule]
DOMAIN,gs-loc.apple.com,REJECT
DOMAIN,gs-loc-cn.apple.com,REJECT
```

**Clash / Stash / Mihomo**

```yaml
rules:
  - DOMAIN,gs-loc.apple.com,REJECT
  - DOMAIN,gs-loc-cn.apple.com,REJECT
```

**Quantumult X**

```ini
[filter_local]
host, gs-loc.apple.com, reject
host, gs-loc-cn.apple.com, reject
```

---

## Shortcuts

iReloc provides 4 native iOS **Apple Shortcuts (App Intents)**, all supporting an optional "Show PiP Refresh Guide" toggle as well as `ireloc://` URL schemes:

| Action | Description |
| :--- | :--- |
| **Start Virtual Location** | Select or preconfigure a favorite and start a session. Optionally show the guide or request that Settings open. |
| **Start Saved Route** | Start a saved route with an optional PiP guide or request to open Settings. |
| **Start Location at Coordinates** | Pass custom latitude/longitude (WGS-84 or GCJ-02) and altitude directly to start virtual GPS — ideal for NFC tags and automations |
| **Stop Virtual Location** | Disconnect the accessory and wait for a fresh device fix. Optionally show the recovery guide or request that Settings open. |

> Grant location access as needed. Check for fresh updates after switching apps or locking the screen.

---

## Building from Source

### Requirements

- macOS with Xcode
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

The project is written in pure Swift + Objective-C with no Rust toolchain or external bridge libraries required.

### Project Structure

```text
├── iReloc/
│   ├── App/            # App entry point & Apple Shortcuts (App Intents)
│   ├── LowLevelObjC/   # CoreAccessories virtual accessory, iAP2 wire, MFi-v3 & Mach-O integrity guard
│   ├── Core/           # Geo, Localization, Location, Protocol, Services, Simulation, State, Storage
│   ├── Features/       # Diagnostics, Map, Places, RefreshGuide, Search, Settings
│   ├── DesignSystem/   # Theme & reusable UI components
│   └── Resources/      # 6 localizations, assets, and local MFi/ vault inputs (gitignored)
├── iRelocTests/        # XCTest unit-test suite (transforms, global search/links, GPX/backup, trajectory/NMEA, update check)
├── scripts/            # MFi/brand obfuscation vault builder, Mach-O __TEXT sealer, and local IPA packager
└── .github/workflows/  # ci.yml (cert-free CI & tests) and release.yml (IPA build & GitHub Release)
```

### 1. Prepare MFi-v3 credentials

- Debug builds and Simulator tests can run when both files are absent. Release builds require both by default. For a test without credentials, pass `IRELOC_ALLOW_MISSING_MFI=YES` to `xcodebuild` or run `IRELOC_ALLOW_MISSING_MFI=YES ./scripts/build_release.sh`. The option leaves any existing credentials in place. A partial pair always fails.
- Device simulation requires valid MFi-v3 credentials. Keep these files local and out of version control.
  - `iReloc/Resources/MFi/certificate.p7b`
  - `iReloc/Resources/MFi/identity.pk8`

### 2. Generate Project, Run Tests & Build

```bash
xcodegen generate

# Run iRelocTests on iPhone Simulator (no signing required)
xcodebuild test \
  -project iReloc.xcodeproj \
  -scheme iReloc \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination "platform=iOS Simulator,name=iPhone 16" \
  CODE_SIGNING_ALLOWED=NO

# Build arm64 Release and seal __TEXT,__text
xcodebuild build \
  -project iReloc.xcodeproj \
  -scheme iReloc \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO
```

### 3. Package Unsigned IPA (Optional)

By default the script requires both MFi files. It produces `build/iReloc-v<VERSION>.ipa` and its SHA-256 checksum file.

```bash
./scripts/build_release.sh
```

Configure your own signing identity in Xcode to install directly, or sign `build/iReloc-v<VERSION>.ipa` using AltStore / SideStore / Sideloadly / TrollStore. The Bundle ID is `com.ireloc.ios` (`com.ireloc.ios.tests` for tests) and display name is `iReloc`.

### 4. GitHub Actions CI & Automated Releases

- [CI verification](./.github/workflows/ci.yml) checks scripts and translations, generates the project, runs `iRelocTests` and verifies the arm64 Release build and seal on `macos-15-intel` by default. No Apple signing certificate or repository secrets are needed. CI runs on pushes to `main` or `master` and on pull requests. It skips changes limited to `README*.md`, `docs/**` or `LICENSE`.
- [Release packaging](./.github/workflows/release.yml) produces an unsigned IPA using `CODE_SIGNING_ALLOWED=NO`, without an Apple signing certificate. For MFi-enabled builds, configure two repository secrets in **Settings → Secrets and variables → Actions**.
  - `MFI_CERTIFICATE_P7B_B64`: base64-encoded `certificate.p7b`
  - `MFI_IDENTITY_PK8_B64`: base64-encoded `identity.pk8`
  - For private delivery, supply `draft_tag` (such as `v1.0.0`) in a manual run. Only repository writers can download the IPA and SHA-256 file from the draft. Existing tags keep their original commits. The workflow stops if a draft or release already exists for that tag.
  - To test without credentials, select a branch manually, leave `draft_tag` empty and check `allow_without_mfi`. This skips decoding even when both secrets are set. Setting only one secret fails. This test package cannot start MFi location sessions.
  - In **public repositories**, a blank `draft_tag` on a branch uploads an artifact available to repository readers. Pushing a `v*` tag publishes a release. Private keys may be recoverable from an IPA containing MFi credentials. Never distribute such builds publicly.

---

## FAQ

<details>
<summary><strong>1. Why doesn't the system location switch or restore immediately after starting/stopping?</strong></summary>

When you start a session, iReloc waits for a qualifying accessory fix. Until the target is first confirmed, the app may still receive device positions. After stopping, `real_location_recovery_started` marks the start of verification. `real_location_restored` records a qualifying device fix. If the completion record is missing, recovery remains unverified.
</details>

<details>
<summary><strong>2. Protocol logs show successful handshake / ACK, yet the map position hasn't changed?</strong></summary>

iAP2 handshakes and ACKs describe the local accessory channel. Tap the status at the top left of the map and check the latest `CoreLocation` reading and `isProducedByAccessory`. Even when ACKs keep increasing, check the sample time and distance to the target.
</details>

<details>
<summary><strong>3. Why does default Apple Maps display "Amap (高德地图)" in Mainland China?</strong></summary>

In mainland China, Apple Maps may show Amap tiles and attribution. Use the layer button or Settings to switch to Esri Global Street, OpenStreetMap or Global Satellite. For display offsets, check the coordinate system and correction settings. A layer change cannot verify the source of a fix.
</details>

<details>
<summary><strong>4. Why does route simulation not start moving, stall, or snap back mid-route?</strong></summary>

1. While **waiting at the start**, iReloc requires ACKs for the current subscription and target, plus a fresh qualifying accessory fix less than 25 m from the start. Distant or unknown ranges require two consecutive qualifying fixes.
2. If **a route stops moving**, check for a manual pause first. Tolerance varies with mode and speed. Persistent deviation, degraded quality or a gap in updates can pause movement while iReloc checks again.
</details>

<details>
<summary><strong>5. Why doesn't a long-distance (cross-city / cross-country) location take effect even after refreshing?</strong></summary>

The PiP countdown guides a manual refresh. Auto uses 7 seconds, or 18 for distant targets. You can also choose 7, 15 or 30 seconds. After a failed attempt, repeating the operation in the same guide may extend the countdown to at least 25 seconds. Reopening the guide resets the retry count.

After the countdown, check permission, subscription and fresh fixes. Distant or unknown target ranges need two consecutive qualifying fixes. `awaiting_stability` means confirmation is still pending. There is no fixed refresh schedule.
</details>

<details>
<summary><strong>6. Why can't iReloc run indefinitely in the background (session may drop after a long period)?</strong></summary>

The accessory channel runs inside iReloc. iOS may suspend or terminate a background app. A gap in location updates alone cannot establish that the process terminated.

- Compare foreground and background transitions, permission, subscription and fix times within one session. Record Low Power Mode and screen lock status. Check location access and Precise Location as needed.
- The NMEA send interval can differ from the interval between system updates. Route and joystick modes adjust transmission timing based on movement. Micro-jitter changes the output. Any power benefit requires measurement.
- When reopening iReloc, use **Resume** if offered and check the new fixes.
</details>

<details>
<summary><strong>7. Why does iReloc ask for a recheck? How can I tell whether the position moved away from the target?</strong></summary>

Group events by `session_id` and `target_revision`. Before `refresh_required`, find the last `location_sample` and status changes. Compare them with the next new fix after the prompt.

- `callback_timeout` indicates that no timely callback arrived. The current position is unknown. `fix_timeout` indicates callbacks without a new usable fix. Check `ignored_*`. Compare `last_callback_s`, `last_accepted_s` and `last_match_s` for elapsed time since the last callback, accepted fix and individually qualifying fix.
- `low_accuracy` means insufficient horizontal accuracy. `location_quality_degraded` records a status change. If a position barely moves while vertical uncertainty rises, iReloc may infer `is_frozen=true` and record `quality_degraded`. This estimate uses movement and altitude uncertainty.
- `accessory_lock_lost` records withdrawal of confirmation. `recovery_timeout` means the recheck timed out. Neither proves a return to the device position. Look for successive fresh, reliable fixes far from the same previously confirmed target.

**Check the fix itself**

- `is_accessory` and `is_simulated` are source flags reported by the system. A missing flag means its value is unknown.
- `accuracy_m` and `vert_acc_m` estimate horizontal and vertical error. `fix_age_s` gives the age of the fix in seconds based on its timestamp. `distance_m` measures the gap between the reported position and the current target.
- `target_range` compares the target with the device’s last known position. iReloc classifies distances over **15 km** as `far` for its own confirmation policy. You cannot infer an iOS screening threshold from this cutoff.
- `authorization_changed` records a change to the app’s location permission. `location_batch_device_observed` indicates that an earlier reading in the same batch contained a fresh device fix that the final reading did not show. This summary alone cannot confirm a source switch.

`network` records the available path. `other` cannot establish whether a proxy is active or a rule matched. Timing alone cannot identify a particular service or iOS mechanism.

Later builds may include `position_status`, `quality_status`, `callback_status` and `initial_reason`. `awaiting_second_fix` and `since_confirmed_callback_s` distinguish a single qualifying fix from a confirmed update. For recovery after stopping, check `real_location_recovery_ended`. These additions are unavailable in 1.0.0 Build 10.
</details>

<details>
<summary><strong>8. Signing or importing the IPA fails with corruption or Bundle ID mismatch (e.g. <code>does not match "iReloc.i"</code>)?</strong></summary>

Before signing again, compare the original IPA with the SHA-256 checksum from the same build and verify that the archive opens. Download another copy from a trusted source if verification fails.

If it passes, check the version, build number, target Bundle ID, signing configuration and device environment. Re-signing can change the file hash.
</details>

<details>
<summary><strong>9. Why does "1-Tap Refresh" open the main Settings page instead of Location Services, and can it toggle automatically?</strong></summary>

Both the app and Shortcuts can request that Settings open. `settings_url_opened` means the system accepted the request. The resulting page can vary. From the Settings home page, go to **Privacy & Security → Location Services**.

iReloc cannot toggle Location Services automatically. The switch affects other apps, so check iReloc’s permissions and readings first.
</details>

<details>
<summary><strong>10. Where do I get MFi-v3 credentials? Why is there no Pairing / Device tab anymore? Does cellular data work?</strong></summary>

- A device session requires valid MFi-v3 credentials. Routine CI does not produce an installable package. IPAs containing credentials go to release drafts restricted to repository writers. Credential-free builds are for testing the build process.
- The channel works over cellular without a pairing file, proxy or Wi-Fi. Switch between Pin, Route and Joystick at the bottom. Tap the gear on the right for Settings and the status at the top left for Telemetry & Logs.
- Multiple builds may share one version. Compare the build number in Settings with `build` in `session_started`.
</details>

<details>
<summary><strong>11. How do I hide the blue status bar / Dynamic Island location pill? Why is there no "Background App Refresh" toggle in iOS Settings?</strong></summary>

Settings offers a background location indicator preference. With Always authorization, disabling the indicator also affects whether iReloc maintains a background activity session. iOS determines what appears.

The app uses background location updates. Neither Background App Refresh nor Always authorization alone guarantees uninterrupted updates.
</details>

<details>
<summary><strong>12. Importing GPX or JSON backups in LiveContainer or via "Share to iReloc" does nothing?</strong></summary>

- Confirm the import request when sharing a file from another app. If nothing happens, save a copy to Files and select it inside iReloc. Supported inputs include GPX, XML in GPX format and iReloc JSON backups.
- Stop any active session before importing a multi-point GPX. For a single point, stop route or joystick sessions first. JSON merges may update existing places and routes. Make a backup before importing.
</details>

<details>
<summary><strong>13. Are iOS 15 or jailbroken / TrollStore devices supported?</strong></summary>

The minimum deployment target is **iOS or iPadOS 16.0**. iOS 15 is unsupported. Other installation environments require separate verification.
</details>

<details>
<summary><strong>14. Why doesn't iReloc work in certain third-party apps, or why was my issue closed without response?</strong></summary>

iReloc is strictly intended for accessory location protocol research, development debugging, and standard testing. **We do not support or adapt to check-in/attendance scenarios, risk-control or policy bypasses, or any use violating applicable rules or third-party terms — related inquiries or issues will not be handled and will be closed directly.** For general usage questions, please check this README and the FAQ above first.

When reporting a problem, include the OS version, build number, mode, time window, steps, expected result and actual result. Review and redact logs before sharing. Omit IPAs, credentials, exact coordinates and personal routes.
</details>

---

## Disclaimer & License

> **Disclaimer**: This project is strictly intended for accessory location protocol research, application debugging, and automated testing. Users are solely responsible for complying with applicable local laws, regulations, and the terms of service of any target applications.

Licensed under the **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)**. See [LICENSE](./LICENSE) for full terms. Any modified version distributed or offered as a network service must publish its complete corresponding source code under AGPL-3.0.
