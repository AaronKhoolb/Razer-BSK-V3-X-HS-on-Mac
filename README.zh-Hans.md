<h1 align="center">Razer BSK V3 X HS on Mac</h1>

<p align="center">
  在 Mac 上配置 Razer Basilisk V3 X HyperSpeed 的开源原生 App。<br/>
  DPI、轮询率、按键重映射、灯效、滚轮平滑、电量、按前台 App 自动切换配置文件，不需要 Synapse。
</p>

<p align="center">
  <a href="#安装">安装</a> ·
  <a href="#功能">功能</a> ·
  <a href="#接收器还是蓝牙">接收器还是蓝牙</a> ·
  <a href="#权限">权限</a> ·
  <a href="#从源码构建">从源码构建</a> ·
  <a href="README.md">English</a>
</p>

---

## 简介

Razer 官方 Synapse 没有 Basilisk V3 X HyperSpeed 的 macOS 版本，这个 App
就是来补这个空缺的。它和 Synapse 用同样的方式跟鼠标通信，HyperSpeed 接收器
和蓝牙都支持。

DPI、轮询率、灯效、休眠时间、低功耗模式和按键设置都保存在鼠标的**板载内存**
里，鼠标休眠、拔掉接收器、换到 Windows 电脑后都还在。滚轮平滑、按 App 切换
配置文件、自动关灯和低电量提醒由 App 负责。

<p align="center">
  <img src="screenshots/tray.png" width="360" alt="菜单栏窗口" />
</p>

---

## 截图

| 灵敏度 | 轮询率 |
|:---:|:---:|
| ![灵敏度](screenshots/sensitivity.png) | ![轮询率](screenshots/report-rate.png) |

| 滚轮 | 按键 |
|:---:|:---:|
| ![滚轮](screenshots/scroll.png) | ![按键](screenshots/buttons.png) |

| 灯效 | 电量 |
|:---:|:---:|
| ![灯效](screenshots/lighting.png) | ![电量](screenshots/power.png) |

| 配置文件 | 通用（整页） |
|:---:|:---:|
| ![配置文件](screenshots/profiles.png) | ![通用](screenshots/general.png) |

| 蓝牙连接时 |
|:---:|
| ![蓝牙连接时](screenshots/bluetooth.png) |

截图是英文界面；App 会跟随系统语言显示简体中文。

---

## 功能

- **灵敏度**：最多 5 个 DPI 档位（100–18000 dpi），每档可分开设 X/Y。按鼠标上的
  DPI 键，App 里会同步切换。
- **轮询率**：125 / 500 / 1000 Hz。
- **滚轮**：横向和纵向可分别反向，速度倍率 0.25–3×，最长约 400 ms 的惯性滑动。
  不影响触控板。
- **按键**：右键、滚轮键、侧键可以改成快捷键、鼠标点击、媒体键、切换 DPI 档、
  打开链接 / App / 终端命令、输入文字、按住修饰键、老板键、DPI 离合。按键设置像
  Synapse 一样写进鼠标，包括 Hypershift 层。连点（1–20 Hz）由鼠标固件执行。
- **灯效**：滚轮灯可选 关 / 纯色 / 呼吸 / 光谱 / 波浪 / 触发，支持任意颜色、波浪方向
  和触发速度。拖动时只写入 RAM，不消耗闪存寿命。可以在显示器关闭或闲置一段时间后
  自动关灯。
- **电量**：电量在 30 分钟窗口内平滑（避免 AA 电池电压回升造成的假读数）；休眠时间
  写入后会读回确认；支持 Synapse 的低功耗模式；低于设定电量时屏幕上会弹出提醒，并
  调暗灯光。
- **配置文件**：按前台 App 自动切换（从可搜索的列表里选 App），也可以关掉自动切换
  手动选。其他 App 一律用默认配置。可以导入 / 导出 `.bskprofile.json`；导入时，设为
  运行命令或打开文件的按键会被清除。
- **通用**：菜单栏和 Dock 选项、电池百分比、菜单栏快捷控制、登录时启动、语言（跟随
  系统 / English / 简体中文）、硬件信息（固件版本、序列号、VID/PID）、App 内更新、
  调试日志和 settings.json。
- **菜单栏**：鼠标图标加电量百分比，鼠标休眠时变暗。左键点开小窗口，显示电量和配置
  文件，还可以打开 DPI 和轮询率的快捷切换；右键菜单有设置 / 关于 / 退出（有新版本时
  还有安装更新）。

---

## 接收器还是蓝牙

| | HyperSpeed 接收器 | 蓝牙 |
|---|:---:|:---:|
| DPI 档位、当前档 | ✓ | ✓ |
| 灯效、自动关灯、低电量调暗 | ✓ | ✓ |
| 电量、序列号 | ✓ | ✓ |
| 滚轮、按键重映射、配置文件 | ✓ | ✓ |
| 轮询率（500 / 1000 Hz） | ✓ | —（约 125 Hz） |
| 休眠时间、低功耗模式 | ✓ | — |
| 板载按键（Hypershift、连点、DPI 键） | ✓ | 先保存，下次接入接收器时写入 |

蓝牙下 App 用的是 Synapse 同一套 Razer 服务。只能用接收器的设置，鼠标在蓝牙下
不接受，Synapse 在蓝牙下也不提供。蓝牙连接时侧边栏不显示"轮询率"页。

---

## 安装

1. 在 [Releases](https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac/releases)
   页面下载最新的 `Razer-BSK-V3-X-HS-<版本>.dmg` 或 `.app.zip`。
2. 打开 DMG（或解压），把 App 拖进 `/Applications`。
3. 第一次打开：App 用的是本项目自己的证书签名，不是 Apple 开发者证书，所以 macOS
   会拦一次。先打开一次，然后到"系统设置 → 隐私与安全性"点**仍要打开**。也可以
   运行一次：
   ```
   xattr -dr com.apple.quarantine "/Applications/BSK V3 X HS.app"
   ```
4. App 请求时授予**辅助功能**和**输入监控**权限（见下文）。

需要 macOS 14 (Sonoma) 或更新版本，Apple 芯片。

更新：App 会到 GitHub 检查新版本并直接安装（通用 → 更新，或菜单栏图标的右键菜单）。

---

## 权限

- **输入监控**：通过接收器和鼠标通信。
- **辅助功能**：按键重映射和滚轮平滑（都通过 CGEventTap）。授予后重新启动 App，
  输入监控也会一起生效。
- **蓝牙**：蓝牙下读取电量、设置 DPI 和灯效。
- **自动化**（用到时才会请求）：按键设为运行终端命令时，用来打开"终端"。

缺权限的页面会显示一张卡片，上面的**授予辅助功能权限**或**授予输入监控权限**按钮
会直接打开对应的系统设置页面。

从 0.5.1 起，每个版本都用同一张项目证书签名，所以更新后 macOS 会保留这些权限。
如果权限卡住了（系统设置里显示已开启，App 却说没有，通常是从 0.5.0 或更早版本
更新上来的），点卡片上的按钮即可：它会清掉旧记录并重新请求。

---

## 从源码构建

```bash
git clone https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac.git
cd Razer-BSK-V3-X-HS-on-Mac

# 一次性：生成一张本地自签的代码签名证书，重新编译后权限不会失效。
# 不需要 Apple 开发者账号。
bash setup-cert.sh

# 编译
bash build.sh

# 运行
open "build/BSK V3 X HS.app"
```

---

## 商标声明

**Razer™、Basilisk™、HyperSpeed™** 都是 Razer USA Ltd. 的商标。本项目
和 Razer 没有任何关联、赞助或授权。产品名只是为了指明这个 app 支持的
是哪一款设备。完整免责声明和第三方致谢见 [NOTICE.md](NOTICE.md)。

---

## 许可证

MIT —— 见 [LICENSE](LICENSE)。

---

## 贡献者

<a href="https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac&v=1" alt="Contributors" />
</a>
