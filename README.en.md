# QuickSwitch

A free, open-source Mac menu bar utility for system appearance, desktop icons & widgets, Dock auto-hide, sleep control, and system / per-app sound controls. The interface is in Simplified Chinese.

[简体中文](README.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [MIT license](LICENSE)

<img src="docs/panel.png" width="340" alt="QuickSwitch v1.1.0 modular Liquid Glass panel preview">

## Why QuickSwitch?

I started QuickSwitch because I wanted a completely free alternative to One Switch with a clean interface and fast responses. My long-term goal is to surpass One Switch across the board. Even as more features arrive, I want you to find the right switch at a glance and see the result as soon as you click—and hide any modules you don't need in **设置 → 功能显示**.

**What should the next switch do?** Choose **Issues → New issue → 功能建议 (Feature request)** and tell me what you wish you could do in one click. A single sentence in English or Chinese is enough.

## What’s in v1.1.0

- **System appearance** — Use 深色模式 to switch between light and dark. Expand 定时切换 to set two daily start times. A manual override lasts until the next transition. Hiding the row leaves the schedule enabled. QuickSwitch needs to be running to switch on time and checks the current period on launch.
- **Automatic appearance and permissions** — Follow the prompt if macOS manages appearance automatically. The System Events fallback may request Automation access. Resume the schedule after resolving a conflict.
- **Optional display sleep on lid close** — Off by default. Enable this separately under 合盖不休眠 to request display sleep with the built-in screen alone. Connected displays suppress the request.

- **Modular Liquid Glass UI & Settings**: Native clear Liquid Glass on macOS 26+ (graceful translucent fallback on macOS 14–15), real-time `0%–100%` glass tint opacity control with 3 presets, smooth droplet switches, automatic scrolling on smaller displays, and per-module visibility toggles.
- **Sound Controls & Per-App Volume**:
  - **System audio & device switcher (no permissions required)**: Master volume, alert volume, per-device volume memory, inline output device picker, and one-click default microphone mute.
  - **Per-app volume (macOS 14.2+, native CoreAudio Process Tap)**: No kernel drivers or admin password. On-demand tapping (zero audio overhead at 100% unmuted), multi-process browser/Electron grouping, perceptual volume curve, automatic migration on output switch, and clean release on reset or quit. May prompt for System Audio Recording access; no audio is recorded or uploaded.
  - **Microphone software gain note**: Devices without hardware mute fall back to per-channel gain reduction labeled **「增益 0%」**. Verify the input device and mute indicator in your meeting app as well. Gain history is kept in memory only; restore before quitting if you want to keep previous levels.
- **Desktop & Dock**: Toggle desktop icons and widgets (Stage Manager aware) and Dock auto-hide without restarting the Dock.
- **Two Ways to Stay Awake**:
  - **保持亮屏唤醒** keeps the display awake during idle time without admin approval (30m / 1h / 2h / indefinite). Turning it off, quitting, or reaching the timer releases the assertion.
  - **合盖不休眠** disables system sleep (lid + idle) and shows a coffee cup in the menu bar. It stays active after quitting and is independent from the display timer.

## Install or build v1.1.0

Deployment target: macOS 14 or later (per-app volume requires macOS 14.2+; native Liquid Glass requires macOS 26+). Apple Silicon has been built and tested on-device. The Intel slice is cross-compiled and merged into the Universal binary, but has not been run on physical Intel hardware.

Extract `QuickSwitch-v1.1.0-macOS-Universal.zip`, and move `QuickSwitch.app` to Applications. Quit any earlier copy before updating. Because the app is locally ad hoc signed and not notarized by Apple, macOS may ask you to allow it in System Settings → Privacy & Security.

For local builds, install Xcode or Command Line Tools. The script targets the host architecture and deletes any existing `work/` folder and `QuickSwitch.app` in the project root. Use a clean source directory:

```sh
bash build.sh
open QuickSwitch.app
```

Click the two switches in the menu bar. For launch at login, move the app to Applications first and enable it in **设置 → 通用**.

## Permissions & Recovery

Desktop switches update WindowManager preferences without moving files or deleting widgets (separate keys for Stage Manager). Dock control tries CoreDock first and falls back to System Events if direct control is unavailable or unsuccessful (which may request Automation access). Per-app volume uses CoreAudio Process Taps and may request System Audio Recording permission.

**Optional sleep control** disables both lid and idle sleep on battery and AC power. Quitting the app leaves this setting in place—turn it off before putting a laptop in a bag. The first toggle requests administrator approval to install a sudoers rule allowing any process under your user account to run `/usr/bin/pmset disablesleep 0` and `/usr/bin/pmset disablesleep 1` without a password. QuickSwitch does not store your password.

Before uninstalling, restore desktop/Dock settings, disable launch at login, turn sleep prevention off, then revoke the rule in **设置 → 通用** if present. If the app is unavailable, restore sleep with `sudo /usr/bin/pmset disablesleep 0` and verify `SleepDisabled 0` via `pmset -g`.

## Feedback

Open an issue in English or Chinese. Include your macOS version, chip family, and reproduction steps. Please follow [the security policy](SECURITY.md) for sensitive reports.
