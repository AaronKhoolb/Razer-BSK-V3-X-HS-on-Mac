<h1 align="center">Razer BSK V3 X HS on Mac</h1>

<p align="center">
  在 Mac 上配置 Razer Basilisk V3 X HyperSpeed 的开源原生 app。<br/>
  DPI、回报率、按键重映射、灯效、滚动增强、电量、按前台程序自动切换 profile —— 不需要 Synapse。
</p>

<p align="center">
  <a href="#安装">安装</a> ·
  <a href="#功能">功能</a> ·
  <a href="#权限">权限</a> ·
  <a href="#从源码构建">编译</a> ·
  <a href="README.md">English</a>
</p>

---

## 简介

Razer 官方 Synapse 至今没有 Basilisk V3 X HyperSpeed 的 macOS 版本，这
个 app 就是为了填这个坑。所有写入都是 **onboard memory**，配置在鼠标
断电、拔插 dongle、切到 Windows 之后都还在。

<p align="center">
  <img src="screenshots/tray.png" width="360" alt="菜单栏窗口" />
</p>

---

## 截图

| 灵敏度 | 回报率 |
|:---:|:---:|
| ![灵敏度](screenshots/sensitivity.png) | ![回报率](screenshots/report-rate.png) |

| 滚轮 | 按键 |
|:---:|:---:|
| ![滚轮](screenshots/scroll.png) | ![按键](screenshots/buttons.png) |

| 灯效 | 电量 |
|:---:|:---:|
| ![灯效](screenshots/lighting.png) | ![电量](screenshots/power.png) |

| Profile | 通用（整页） |
|:---:|:---:|
| ![Profile](screenshots/profiles.png) | ![通用](screenshots/general.png) |

---

## 功能

- **灵敏度** —— 最多 5 个 DPI 档位（100–18000 dpi），每档独立 X/Y，
  鼠标物理 DPI 键的切换同步反映到 UI。Bluetooth 下也能用。
- **回报率** —— 2.4 GHz dongle 下 125 / 500 / 1000 Hz（Bluetooth 下
  macOS 限制到 ~125 Hz）
- **滚轮** —— 每轴独立反向，速度倍率（0.25–3×），最长约 400 ms 的滑行。
  Bluetooth 下也能用。触控板完全不动。
- **按键** —— 右键 / 滚轮键 / 侧键可映射成键盘快捷键、鼠标点击、多媒体键、
  DPI 切换、启动 URL / app / 命令行、输入文字、按住 Modifier 组合、Boss
  key、DPI Clutch。按键设置像 Synapse 一样写进鼠标，包括 Hypershift 层。
  Turbo（连点）1–20 Hz 由鼠标固件执行。
- **灯效** —— 滚轮 LED 效果（Static / Breath / Spectrum / Wave / Reactive），
  全 RGB、Wave 方向、Reactive 速度。拖动时只写 RAM 不占 flash 寿命。
  显示器关闭或闲置一段时间后自动关灯。Bluetooth 下也能用，走的是
  Synapse 同一套 Razer GATT 服务。
- **电量** —— 30 分钟窗口平滑（避免 AA 电池电压回升假高读数）、Idle-sleep
  时长带写入校验、可配置低电量阈值 + 系统通知 + LED 自动降亮度、Synapse
  的低功耗模式。
- **Profile** —— 按前台程序自动切换（从可搜索的列表里选 app），也可以
  关掉自动切换、手动选。其他 app 一律用 default profile。可导入 / 导出
  `.bskprofile.json`。
- **通用** —— 菜单栏和 Dock 选项、开机启动、语言（跟随系统 / English /
  简体中文）、硬件信息（固件、序列号、VID/PID）、App 内更新、调试日志和
  settings.json。
- **菜单栏** —— 鼠标图标加电量百分比，鼠标休眠时变暗。左键点开小窗口：
  电量、profile 列表，以及可选的 DPI / 回报率快捷切换；右键是设置 / 关于 /
  退出（有新版本时多一项"安装更新"）。电量从 Razer vendor 协议、BLE GATT、
  Apple IOPowerSources 里取最新的一个。

---

## 安装

1. 到
   [Releases](https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac/releases)
   下载最新的 `Razer-BSK-V3-X-HS-<版本>.app.zip` 或 `.dmg`。
2. 解压 zip / 打开 dmg 拖到 `/Applications`。
3. 首次打开：右键 app → **打开**（绕过 Gatekeeper 的"未验证"警告），
   或者跑一次：
   ```
   xattr -dr com.apple.quarantine "/Applications/BSK V3 X HS.app"
   ```
4. 授权 *Input Monitoring* 和 *Accessibility*（下面详细讲）—— vendor
   命令和按键重映射才能到鼠标。

要求：macOS 14 (Sonoma) 或更新，Apple Silicon。

---

## 权限

- **Input Monitoring** —— 通过 dongle 发 HID feature report 用的
  （DPI、回报率、灯效、休眠、电量）。
- **Accessibility** —— 按键重映射和滚动平滑用的（都走 CGEventTap）。
- **蓝牙**（可选）—— 蓝牙下可以读电量、调 DPI 和灯效。回报率、休眠时间、
  低功耗模式和板载按键仍需 dongle（鼠标在蓝牙下不接受这些命令，Synapse
  蓝牙下也不提供）。
- **通知**（可选）—— 低电量提醒用的。

如果哪个面板缺权限，app 里会显示一张卡片 + "Grant" 按钮直接跳到对应
设置页。

从 0.5.1 开始，发布版都用同一张项目证书签名，更新后 macOS 会保留两项
权限。如果权限卡住了（系统设置里显示已打开，App 却说没有权限，通常发生在
从 0.5.0 或更早版本更新之后），点卡片上的授权按钮：它会清掉旧记录并重新
申请。

App 会检查 GitHub 上的新版本，并可以直接在 App 里安装（通用 → 更新，或者
菜单栏图标的右键菜单）。

---

## 从源码构建

```bash
git clone https://github.com/AaronKhoolb/Razer-BSK-V3-X-HS-on-Mac.git
cd Razer-BSK-V3-X-HS-on-Mac

# 一次性：生成一个本地自签的 code-signing cert，重复编译时 TCC 权限
# 不会失效。不需要 Apple Developer 账号。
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
