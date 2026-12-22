# QuickSwitch

一款完全免费的开源 Mac 菜单栏工具。把桌面、Dock 和睡眠设置放在手边。

[English](README.en.md) · [反馈与贡献](CONTRIBUTING.md) · [版本记录](CHANGELOG.md) · [MIT](LICENSE)

<img src="docs/panel.png" width="360" alt="QuickSwitch v0.4 中文面板预览，展示桌面、Dock、合盖不休眠和登录启动开关">

*用 SwiftUI 面板生成的预览，开关状态仅作示例。*

## 为什么做它

我做 QuickSwitch 的初衷很简单，就是想做一个**完全免费、界面干净整洁、响应迅速的 One Switch 平替**。

目标再大胆一点，我希望有一天 QuickSwitch 能全面超越 One Switch。对我来说，最好的体验是打开面板一眼就能找到想用的开关，点下去立刻生效。以后功能多了，我也希望它依然这么简单。

**下一个开关，你来提。** 欢迎到 **Issues → New issue → 功能建议** 留言。哪怕只写一句「我希望开会前能一键打开勿扰模式」，也能帮我了解你需要什么。

## 现在能做什么

比如共享屏幕前，可以只隐藏桌面文件图标，保留日历小组件。共享结束后再点一下，文件还在原位。

| 开关 | 打开后会发生什么 |
| --- | --- |
| 隐藏桌面文件图标 | 隐藏桌面图标，文件仍可从访达访问 |
| 隐藏桌面小组件 | 暂时隐藏小组件，保留原有配置 |
| Dock 自动隐藏 | 收起 Dock，将指针移到对应屏幕边缘可唤出 |
| 合盖不休眠 | 禁用系统睡眠，包括合盖和闲置睡眠。使用前请阅读下方说明 |
| 登录时启动 | 登录当前账户时启动 QuickSwitch |

## 在自己的 Mac 上运行

当前版本 **v0.4**，界面为简体中文。构建目标为 Apple Silicon、macOS 14 或更新版本。已在 macOS 27.2 上用 Swift 6.4 和 macOS 27 SDK 构建，其他组合欢迎反馈。构建需要含 macOS 26 或更新 SDK 的 Xcode 或命令行工具。

1. 在 GitHub 点击 **Code → Download ZIP**，解压后在项目根目录打开终端。
2. 如果尚未安装开发工具，先运行 `xcode-select --install`，等待安装完成。
3. 运行以下命令。构建无需管理员权限。

```sh
bash build.sh
open QuickSwitch.app
```

点击菜单栏里的双开关图标即可打开面板。要使用登录启动，建议先退出应用，把 `QuickSwitch.app` 移到「应用程序」后再打开。构建脚本使用本地临时签名，未做 Apple 公证。

## 权限与恢复

**桌面与 Dock** · 桌面开关修改 WindowManager 偏好。Dock 开关通过“系统事件”生效，macOS 可能询问是否允许自动化控制。面板打开时会提前准备脚本，不会重启 Dock。只使用这些功能无需设置合盖免密授权。

**合盖不休眠（可选）** · 首次切换会请求管理员授权，在 `/private/etc/sudoers.d/quickswitch-sleep-<UID>` 添加一条规则。应用不保存密码。**当前账户下的其他程序也能免密运行以下两条命令**。

```text
/usr/bin/pmset disablesleep 1
/usr/bin/pmset disablesleep 0
```

开启后接电和用电池时都会禁用系统睡眠，屏幕仍可熄灭。**退出应用不会自动恢复睡眠，也不会删除授权。** 装包前请先关闭，避免耗电和发热。部分系统设置依赖未公开的接口，升级 macOS 后行为可能改变。

**卸载前**，先把桌面和 Dock 调回想保留的状态，关闭登录启动和合盖不休眠，再点「撤销免密授权」并完成管理员验证。最后退出并删除应用。若从未授权，跳过撤销步骤。

如果应用无法打开，可在终端恢复睡眠并核对 `SleepDisabled` 为 `0`。这一步不会删除免密规则。

```sh
sudo /usr/bin/pmset disablesleep 0
/usr/bin/pmset -g | grep SleepDisabled
```

如需手动撤销，请在当初授权的账户下查看下面的文件，确认它只包含上面两条 QuickSwitch 命令，再执行最后一行。不要删除其他规则。

```sh
rule="/private/etc/sudoers.d/quickswitch-sleep-$(id -u)"
sudo cat "$rule"
sudo rm -i "$rule"
```

## 想听听你怎么用

如果你用过 One Switch，欢迎聊聊哪个功能让你一直离不开它。没用过也一样欢迎，告诉我你在 Mac 上最想一键完成的操作就好。已有功能的体验和问题可以分别提交到「使用反馈」和「问题报告」。

- 你在什么场景下打开了 QuickSwitch？哪一步让你停下来想了想？
- 如果 Dock 有延迟，是点击开关后等得久，还是指针移到边缘后等得久？
- 看到「合盖不休眠」这个名称时，你会预期它也影响闲置睡眠吗？

想改代码？请看[贡献指南](CONTRIBUTING.md)。涉及权限或隐私的问题请先看[安全说明](SECURITY.md)。
