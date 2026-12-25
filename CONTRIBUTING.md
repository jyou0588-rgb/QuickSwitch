# 参与 QuickSwitch

欢迎用中文或英文反馈。你不需要会写 Swift，也不需要为测试开启合盖免密授权。

## 提一个新功能

在 **Issues → New issue → 功能建议** 里，说说你想让 QuickSwitch 帮你完成什么。可以是 One Switch 里你常用的功能，也可以是其他工具还没解决的需求。只描述场景就可以，技术方案交给大家一起讨论。

## 一条有帮助的反馈

> 示例：我把 Dock 放在左边，第一次打开面板后立即点「Dock 自动隐藏」，开关变了，Dock 要过一会儿才收起来。第二次点就很快。指针移到左侧时唤出正常。

如果方便，请带上 QuickSwitch 版本、macOS 版本和芯片型号。反馈合盖行为时，补充是否接电、是否连接外接显示器。不要上传完整系统日志、序列号、用户名或授权凭据。敏感问题请看 [SECURITY.md](SECURITY.md)。

## 修改代码

从默认分支新建分支，每个 PR 尽量只解决一个问题。先写清楚用户看到的变化，再说明实现。涉及额外权限时，请解释必要性、授权范围和撤销方式。

| 文件 | 职责 |
| --- | --- |
| [QuickSwitchApp.swift](Sources/QuickSwitch/QuickSwitchApp.swift) | 菜单栏图标和 SwiftUI 面板 |
| [QuickSwitchModel.swift](Sources/QuickSwitch/QuickSwitchModel.swift) | 刷新状态、切换失败回退、登录启动 |
| [SystemFeatureController.swift](Sources/QuickSwitch/SystemFeatureController.swift) | 台前调度偏好、CoreDock 与 AppleScript 回退 |
| [SleepControl.swift](Sources/QuickSwitch/SleepControl.swift) | IOKit 亮屏请求、合盖睡眠状态、授权和撤销 |
| [build.sh](build.sh) | 生成图标、编译和本地签名 |

## 提交前验证

请在独立副本内构建，脚本会清理根目录下的 `work/` 和 `QuickSwitch.app`。运行 `bash build.sh` 和 `codesign --verify --strict --deep QuickSwitch.app`。只测试与改动相关的功能，记录环境、实际结果和未测项。

- 亮屏测试覆盖切换时长、提前取消和退出。单独确认亮屏计时不会改变合盖开关。
- 分别开启和关闭台前调度。桌面图标和小组件分别开关一次，检查文件位置、组件布局和重新打开面板后的状态。
- Dock 分别测试第一次和连续切换，区分点击延迟、收起动画和边缘唤出。确认没有重启 Dock。
- 电源改动先模拟授权成功、取消和失败。仅在可控设备上做实机测试，记录初始状态，验证恢复与撤销，不要把仍在运行的电脑放进包里。
- 登录启动需从固定应用位置验证。测试结束后恢复原设置。

请勿提交应用包、构建缓存、签名材料或带个人信息的截图。
