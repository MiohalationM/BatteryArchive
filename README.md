<div align="center">

<img src="Sources/BatteryArchive/Resources/AppIcon.png" width="92" height="92" alt="BatteryArchive" />

<h1>BatteryArchive</h1>

<p>
  <strong>原生 macOS 菜单栏电池健康、离电使用与功耗记录工具</strong><br />
  <sub>Native macOS menu-bar battery health, usage &amp; power monitor — 100% local, zero dependencies.</sub>
</p>

<p>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-0071E3?logo=apple&logoColor=white" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA043" alt="MIT License" /></a>
</p>

<p>
  <strong>简体中文</strong> · <a href="README_EN.md">English</a>
</p>

<p>
  <a href="../../releases/latest"><strong>下载 DMG</strong></a> ·
  <a href="#界面预览">界面预览</a> ·
  <a href="#功能">功能</a> ·
  <a href="#安装">安装</a> ·
  <a href="#源码构建">源码构建</a>
</p>

</div>

---

## 界面预览

| 概览 | 功耗 |
| :---: | :---: |
| ![概览](docs/screenshots/overview.png) | ![功耗](docs/screenshots/power.png) |

| 电池健康趋势 | 菜单栏弹窗 |
| :---: | :---: |
| ![电池健康趋势](docs/screenshots/battery.png) | ![菜单栏弹窗](docs/screenshots/popover.png) |

## 功能

- **菜单栏实时状态**：专为放在系统电池图标左侧设计的原生等宽百分比（可选附带实时功耗），点击即开零延迟控制中心风格浮窗，一眼查看供电状态、整机功耗、电池温度与热压力、今日离电与电池健康。
- **休眠控制**：采用「屏幕策略（允许息屏 / 保持常亮）」与「合盖不休眠」两组直观独立开关：默认零特权防休眠；MacBook 开启「合盖不休眠」后，无论插电或离电、有无外接屏，合盖均继续运行，并严格按屏幕策略合盖立即息屏或保持亮屏。支持快捷预设、自定义时长（1 分钟至 24 小时）、按结束时刻定时、运行中一键延长（`+15分` / `+30分`）与实时结束时间（ETA）显示；内置统一供电范围与低电量/过热自动保护，崩溃或重启自动恢复系统默认休眠。
- **剩余时间估算**：离电时估算剩余续航；充电时结合 CC–CV 恒流/恒压衰减模型并自动适配无上限（100%）与 `80% / 85% / 90% / 95% / 100%` 系统充电上限，更准确地预估充满或到达上限的剩余时间。
- **功耗分析与热状态**：实时监控整机功耗、系统热压力与降频风险、24 小时功耗/温度趋势（直观标示已知休眠时段并区分活跃覆盖率），按需零权限识别持续高耗电用户应用；可选在「设置」中开启高级采样查看 CPU / GPU / 内存分项功耗。
- **离电使用与健康趋势**：记录每日亮屏/息屏离电时长、主要离电时段与休眠掉电摘要（支持跨午夜休眠统计）；按天**永久保存**电池最大容量、满充容量与循环次数变化曲线。
- **纯本机存储**：默认不联网、无统计上报，全部数据保存在本机（健康记录与日汇总永久保留，使用明细保留 30 天，功耗快照保留 24 小时）；「关于」页支持按需或可选自动检查 GitHub Releases 更新。
- **实用提醒**：支持低电量提醒、充满/到达上限通知、可选休眠定时到期提醒与开机自启。

## 安装

预构建 Release DMG 需要 **macOS 14.0 (Sonoma) 及以上版本（Apple Silicon）**；Intel Mac 请参考下方 [源码构建](#源码构建) 在本机编译。

1. 前往 [Releases](../../releases/latest) 下载最新的 `BatteryArchive-*.dmg`。
2. 打开镜像，将 **BatteryArchive** 拖入 `Applications` 文件夹即可使用。

<details>
<summary>首次打开提示「无法验证开发者」怎么办？</summary>

开源版本采用本地签名（未经过 Apple 公证），首次从网络下载打开可能会触发 macOS Gatekeeper 拦截，任选其一即可放行：

- 在终端执行：
  ```bash
  xattr -dr com.apple.quarantine /Applications/BatteryArchive.app
  ```
- 或先尝试打开一次，再前往 **系统设置 → 隐私与安全性** 底部点击 **仍要打开**。

</details>

## 权限说明

- **默认零特权**：所有基础电量、功耗、温度、使用时长与健康趋势功能均无需管理员权限，也不安装后台服务。
- **辅助服务按需授权**：首次开启「休眠控制 · 合盖继续运行」或「高级采样」时，按需请求管理员权限安装或更新同一个共享后台辅助服务。服务支持开机异常状态自愈并在空闲后自动退出，可在 **设置 → 后台辅助服务** 中随时移除。

## 源码构建

需要 Xcode（Swift 6.2+），无第三方依赖（Apple Silicon 与 Intel Mac 均可本机编译）：

```bash
swift test                    # 运行单元测试
bash scripts/build-app.sh     # 编译并签名 Release App
bash scripts/build-dmg.sh     # 打包 DMG 安装镜像
bash scripts/update.sh        # 编译验签并安全安装到 ~/Applications
```

## 开源协议

[MIT License](LICENSE)
