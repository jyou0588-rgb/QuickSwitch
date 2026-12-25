# QuickSwitch

A free, open-source Mac menu bar utility for hiding desktop icons and widgets, toggling Dock auto-hide, and controlling sleep. The interface is in Simplified Chinese.

[简体中文](README.md) · [MIT license](LICENSE)

<img src="docs/panel.png" width="330" alt="SwiftUI preview of the QuickSwitch menu with example switch states">

## Why QuickSwitch?

I started QuickSwitch because I wanted a completely free alternative to One Switch with a clean interface and fast responses. My long-term goal is to surpass One Switch across the board. Even as more features arrive, I want you to find the right switch at a glance and see the result as soon as you click.

**What should the next switch do?** Choose **Issues → New issue → 功能建议 (Feature request)** and tell me what you wish you could do in one click. A single sentence in English or Chinese is enough.

## Two ways to stay awake

- **保持亮屏唤醒** keeps the display awake during idle time without administrator approval. Choose 30 minutes, 1 hour, 2 hours or no time limit. A badge appears in the menu bar. Turning it off, quitting or reaching the time limit releases the display assertion.
- **合盖不休眠** disables system sleep and shows a coffee cup in the menu bar. It stays active after quitting. The display timer cannot turn it off. Read the permission details below.

## Install or build v0.4.1

Deployment target: macOS 14 or later. Apple Silicon was tested for launch. The Intel build was cross-compiled but has not been run on Intel hardware. If available under Releases, extract `QuickSwitch-v0.4.1-macOS-Universal.zip` and move the app to Applications. Quit any earlier copy before updating. macOS may block downloaded builds because they are not notarized.

For local builds, install Xcode or Command Line Tools. The script targets the host architecture and deletes any existing `work/` folder and `QuickSwitch.app` in the project root. Use a clean source directory.

Download and extract the source, then run these commands from the repository root.

```sh
bash build.sh
open QuickSwitch.app
```

The app is locally ad hoc signed and has not been notarized. Click the two switches in the menu bar. For launch at login, quit and move the app to Applications first.

## What changes

Desktop switches update WindowManager preferences without moving files or deleting widgets. Stage Manager uses separate preference keys. Dock control tries CoreDock first and falls back to System Events only if the setter is unavailable. The fallback may request Automation access. Some settings depend on undocumented macOS behavior.

**Optional sleep control** disables both lid and idle sleep on battery and AC power. Quitting the app leaves this setting in place. Turn it off before putting a laptop in a bag.

The first toggle requests administrator approval to install a sudoers rule. Any process under the same user account can then run `/usr/bin/pmset disablesleep 0` and `/usr/bin/pmset disablesleep 1` as root without a password. QuickSwitch does not store your password.

Before uninstalling, restore the desktop and Dock settings you want, disable launch at login, turn sleep prevention off, then click **撤销免密授权** to revoke the rule if present. Quit and delete the app.

If the app is unavailable, restore sleep with `sudo /usr/bin/pmset disablesleep 0` and check that `pmset -g` shows `SleepDisabled 0`. To revoke access separately, use the original account and inspect `/private/etc/sudoers.d/quickswitch-sleep-$(id -u)` before removing only that QuickSwitch rule.

## Feedback

Open an issue in English or Chinese. Tell us which switch you tried, what you expected and what happened. For Dock delays, distinguish the first click from repeated clicks and edge reveal. Include the macOS version and chip family. Please redact personal information and follow [the security policy](SECURITY.md) for sensitive reports.
