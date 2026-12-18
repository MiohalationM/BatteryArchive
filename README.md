<div align="center">

<img src="Sources/BatteryArchive/Resources/AppIcon.png" width="84" height="84" alt="BatteryArchive" />

# BatteryArchive

**原生 macOS 菜单栏电池健康、离电使用与功耗记录工具**

纯本地存储 · 默认零特权 · 零第三方依赖 · 中英双语 · 贴合系统原生体验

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
  <strong>简体中文</strong> · <a href="README_EN.md">English</a>
</p>

<p>
  <a href="https://github.com/MiohalationM/BatteryArchive/releases/latest"><strong>下载 DMG</strong></a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#界面预览">界面预览</a> ·
  <a href="#安装">安装</a> ·
  <a href="#源码构建">源码构建</a>
</p>

<br />

<a href="docs/screenshots/overview.png">
  <img src="docs/screenshots/overview.png" alt="BatteryArchive 概览" width="92%" />
</a>

</div>

---

## 核心特性

<table>
  <tr>
    <td width="50%" valign="top">
      <h4>🔋 状态栏读数与瞬开控制浮窗</h4>
      <p>对齐系统时钟字型与壁纸反色，支持「仅百分比 / 仅功耗 / 百分比与功耗」三种样式（带正负号实时充放电瓦数）；点击瞬开控制中心风格浮窗。</p>
    </td>
    <td width="50%" valign="top">
      <h4>🔌 零特权充电协议与档位检测</h4>
      <p>自动识别 <code>USB-C</code> / <code>MagSafe 3</code> 供电接口、<code>USB-PD 2.0 / 3.0 / 3.1 EPR / PPS</code> 协议、E-Marker 线缆与当前握手功率，可展开查看充电器全部支持档位。</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h4>⚡ 功耗分析、热压力与高耗电归因</h4>
      <p>零特权实时整机功耗、热压力与降频风险提示、24 小时曲线（标示休眠时段），按需揪出持续高耗电应用；可选开启 CPU / GPU / 内存分项。</p>
    </td>
    <td width="50%" valign="top">
      <h4>☕ 直观的休眠与合盖控制</h4>
      <p>三选一互斥模式（仅防休眠 / 保持亮屏 / 合盖不休眠），支持预设、按时间点定时与一键延签，内置低电量/过热保护及异常重启自愈。</p>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h4>📊 离电轨迹、永久健康档案与智能预估</h4>
      <p>每日亮/息屏时间轴（休眠期虚线连接与掉电摘要）、永久电池健康日台账；EWMA 离电续航与 C-Rate 自适应 CC–CV 充电倒计时（适配 <code>80%–100%</code> 上限）。</p>
    </td>
    <td width="50%" valign="top">
      <h4>🌐 纯本地、中英双语、低开销</h4>
      <p>默认跟随系统语言（支持简体中文 / English 实时切换），零特权、不联网、无统计上报；「关于」页按需检查更新，提醒与开机自启按需开启。</p>
    </td>
  </tr>
</table>

---

## 界面预览

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <a href="docs/screenshots/power.png">
        <img src="docs/screenshots/power.png" alt="功耗分析" width="100%" />
      </a>
      <br />
      <b>功耗与热状态</b>
      <br />
      <sub>整机与分项功耗、高耗电应用与 24 小时趋势</sub>
    </td>
    <td width="50%" align="center" valign="top">
      <a href="docs/screenshots/battery.png">
        <img src="docs/screenshots/battery.png" alt="电池使用与健康" width="100%" />
      </a>
      <br />
      <b>电池使用与健康</b>
      <br />
      <sub>离电时间轴、休眠掉电摘要与永久健康趋势</sub>
    </td>
  </tr>
</table>

<p align="center">
  <a href="docs/screenshots/popover.png">
    <img src="docs/screenshots/popover.png" alt="菜单栏浮窗" width="320" />
  </a>
  <br />
  <b>菜单栏控制浮窗</b><br />
  <sub>供电状态、实时功耗、热压力状态与一键保持唤醒</sub>
</p>

<p align="center">
  <a href="docs/screenshots/menubar.png">
    <img src="docs/screenshots/menubar.png" alt="状态栏实拍效果" width="132" />
  </a>
  <br />
  <b>状态栏实拍效果</b><br />
  <sub>推荐放到系统电池图标旁边，观感与系统原生融为一体</sub>
</p>

> [!TIP]
> **推荐：把百分比移到系统电池图标旁边**
> 1. **拖动排序**：按住键盘上的 **`⌘ Command`** 键不放，用鼠标直接拖动菜单栏里的电量数字到系统电池图标旁边，松开即可固定顺序。
> 2. **避免重复**：建议在 **系统设置**（控制中心 / 菜单栏 → 电池）中关闭系统自带的「显示百分比」。

---

## 安装

预构建 DMG 支持 **macOS 14.0+（Apple Silicon）**，Intel Mac 请使用下方源码构建。

1. 前往 [Releases](https://github.com/MiohalationM/BatteryArchive/releases/latest) 下载最新的 `BatteryArchive-*.dmg`。
2. 打开镜像，将 **BatteryArchive** 拖入 `Applications` 文件夹即可使用。

<details>
<summary>首次打开提示「无法验证开发者」或「已损坏」？</summary>

开源发行版采用本地 ad-hoc 签名（未经 Apple 公证），任选其一即可放行：

- 终端执行：`xattr -dr com.apple.quarantine /Applications/BatteryArchive.app`
- 或先尝试打开一次，再到 **系统设置 → 隐私与安全性** 底部点击 **仍要打开**

</details>

<details>
<summary>权限与数据保留说明</summary>

- **默认零特权**：基础电量、充电协议/档位、整机功耗、温度、热压力、高耗电应用与健康档案均无需管理员权限，也不安装后台服务。
- 在支持的机型上，整机功耗优先读取 1 Hz 硬件传感器。窗口或浮窗可见时每 5 秒轮询一次，后台每 15 秒一次，电源状态变化会触发额外读取。历史按分钟汇总。
- **按需辅助服务**：仅在开启「合盖不休眠」或「高级采样」时按需授权安装共享后台服务，空闲后自动退出，可在 **设置 → 高级采样** 中随时移除。
- **数据保留**：健康档案与日汇总永久保留；使用明细保留 30 天；功耗快照保留 24 小时，全部仅存于本机。

</details>

---

## 源码构建

需要 Xcode（Swift 6.2+），无任何第三方依赖（Apple Silicon / Intel 均可）：

```bash
swift test                    # 运行单元测试
BA_RUN_BENCHMARKS=1 swift test -c release --filter ArchivePerformanceTests  # 临时目录内测试历史读写性能
bash scripts/build-app.sh     # 编译并签名 Release App
bash scripts/build-dmg.sh     # 打包公开 ad-hoc DMG
bash scripts/update.sh        # 编译验签并更新安装到 ~/Applications
```

---

## 开源协议

[MIT License](LICENSE)
