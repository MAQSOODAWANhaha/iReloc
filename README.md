<div align="center">
  <img src="docs/icon.png" alt="iReloc Icon" width="96" height="96" />
  <h1>iReloc</h1>
  <p><strong>面向 iPhone 与 iPad 的本机虚拟外设定位模拟工具</strong></p>
  <p>
    基于 Swift 与 Objective-C 构建 · 支持简体中文、繁體中文、英文、日文、韩文与阿拉伯文 · 通过本机虚拟外设实现外设级定位注入
  </p>
  <p>
    <strong>中文</strong> · <a href="./README_en.md">English</a> · <a href="./README_ja.md">日本語</a> · <a href="./README_ar.md">العربية</a> · <a href="https://ireloc.com">官方网站 iReloc.com ↗</a>
  </p>
  <p>
    <a href="https://ireloc.com"><img src="https://img.shields.io/badge/Website-iReloc.com-33B8FF?style=flat-square" height="20" /></a>
    <a href="#系统兼容性"><img src="https://img.shields.io/badge/Platform-iOS%20%7C%20iPadOS%2016.0%2B-0A84FF?style=flat-square" height="20" /></a>
    <a href="#从源码构建"><img src="https://img.shields.io/badge/Stack-Swift%20%7C%20ObjC-F05138?style=flat-square" height="20" /></a>
    <a href="#免责声明与许可证"><img src="https://img.shields.io/badge/License-AGPL--3.0-red?style=flat-square" height="20" /></a>
  </p>
</div>

---

## 更新说明

> [!IMPORTANT]
> **项目来源与致谢**：原项目 [Reukix/Reloc](https://github.com/Reukix/Reloc) 现已停止更新与维护，本项目是在原项目基础上进行的二次修改与优化，在此向原作者表示诚挚感谢。
>
> **防盗卖提醒与免责声明**：本项目始终免费开源，**仅限用于开发调试与技术研究**。请勿向任何个人或渠道付费购买，谨防倒卖；严禁将本项目用于任何灰黑产、违法违规或违反目标平台服务条款的用途，因违规使用产生的一切后果由使用者自行承担。

基于原项目的主要改进与优化：

- **防盗卖与合规声明**：新增防盗卖提醒与免责声明。
- **修复 IPA 包 MFi-v3 凭据明文泄露问题**：移除 `.ipa` 包内的明文 `MFi/` 密钥目录，改为加密内嵌保护凭据。
- **AI 驱动的 UI 与交互体验全方位优化**：通过 AI 对所有页面的 UI 与交互体验进行了全面修改，界面更清晰、交互更友好。
- **定位防回弹与后台保活优化**：消除位置热更新与软重连期间的空帧断流，强化远距离高置信度 NMEA 输出、平滑微漂移、`CLBackgroundActivitySession` 权限守卫及更完整的 `gs-loc` 防回弹规则。
- **全语种文案优化**：将界面提示与状态文案改写为更直观易懂的用户指引，并在画中画悬浮窗中增加系统设置路径提示。
- **全球多源搜索与地图分享链接解析**：新增「全球 / 附近」双作用域与四路并发搜索（Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OpenStreetMap `Nominatim`），支持中英混合地址与裸街道地址规范化（如 `85 Westcombe Ave`、`307 Towne Avenue South`）及去门牌街道兜底；支持直接粘贴 Google Maps / `maps.app.goo.gl`、Apple Maps、OpenStreetMap、高德、百度或 `geo:` 分享链接自动解析落点。
- **无强更极简更新策略**：彻底移除启动强制更新与完整性强绑定，仅在「设置」中提供按需手动检查 GitHub Releases 最新版本功能，启动零额外联网请求与弹窗阻塞。
- **分层重构、性能解耦与单元测试 / CI**：重组 `iReloc` 分层目录，拆分高频 SwiftUI 状态（`AppChromeState`、`ProtocolLogStore`）与后台 GPX/备份解析（含 XXE 防护），新增 `iRelocTests` 单元测试套件及无证书 GitHub Actions CI / Release 自动化流水线。

---

## 简介

**iReloc** 是一款运行在 iPhone 与 iPad 本机的外设级定位模拟应用。应用直接通过系统 `CoreAccessories` 在本机创建虚拟外设连接与 iAP2 端点，完成 iAP2 链路同步、MFi-v3 鉴权及 NMEA-0183（`$GPGGA` / `$GPRMC`）报文流式下发，使系统以标准外设 GPS 身份接收实时坐标。

**无需实体外设、无需电脑、无需设备配对文件、无需代理回环、VPN 或依赖 Wi-Fi**，蜂窝网络下同样可单机完成定位注入。

<p align="center">
  <img src="docs/home.jpg" alt="iReloc 应用首页截图" width="300" />
</p>

---

## 核心功能

| 模块 | 能力说明 |
| :--- | :--- |
| **定位** | 地图点击选点、**全球 / 附近**四源并发搜索（Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim`，支持中英混合与裸街道地址规范化）、粘贴 Google Maps / `maps.app.goo.gl` / Apple Maps / OSM / 高德 / 百度 / `geo:` 分享链接直解坐标、手动输入 WGS-84 / GCJ-02 坐标与海拔、自动查询真实地形海拔、多级反地理编码兜底、选点距真实位置测距与 >15 km 远距离预警、运行中浏览并热更新目标位置 |
| **轨迹模拟** | 支持 **贴路规划**（多途经点沿路规划、长按拖动途经点微调）、**手绘轨迹**（单指描画操场跑道/公园环线，靠近起点自动平滑闭合）与 **GPX 导入/导出**（GPX 1.0/1.1），支持 **中段起跑**（拖动起跑进度条从路线任意位置出发）；内置步行/跑步/骑行/驾车 4 档预设、实时调速与 **配速（min/km）显示**、拟真配速波动与转弯减速、可选 **模拟红绿灯/短暂停顿**；支持单次/折返/闭合循环及 **目标里程 / 目标圈数自动停止** |
| **虚拟摇杆** | 独立 **360° 悬浮虚拟摇杆** 自由漫游模式，支持实时推杆转向、4 档快捷速度与自由调速，支持 **锁定航向自动巡航**（后台持续按锁定方向匀速行进） |
| **多源地图与纠偏** | 默认使用 **Apple 地图（MapKit 原生）** 并内置精确中国大陆多边形 GCJ-02 ↔ WGS-84 双向纠偏（港澳台与海外零偏移）；同时内置免 API Key 的 **全球街道图（Esri） / OpenStreetMap / 全球卫星图** 纯原生 WGS-84 瓦片地图；可选 ±0.6 m 自然微漂移与关闭灵动岛后台提示 |
| **本机直连与防回弹** | 本机虚拟外设通道断线自动退避重连；提供 **一键刷新定位服务（画中画悬浮倒计时，支持自动 7s/18s 或自定义 7s/15s/30s）**；内置 Surge / Shadowrocket / Loon / Clash 安全防回弹代理规则（仅屏蔽 `gs-loc`，保留 Apple 地图与搜索） |
| **长时后台保活** | 纯原生定位后台运行（无静默音频冲突与额外功耗）、事件驱动低唤醒循环、单调时钟防校时卡死、瞬态断线与意外退订自动退避自愈 |
| **快捷指令与自动化** | 提供原生 Apple 快捷指令：**开始虚拟定位**、**开始收藏路线**、**指定坐标定位**（支持 WGS-84/GCJ-02）与 **关闭虚拟定位**（均支持开关画中画浮窗）；同时支持 `ireloc://start`、`ireloc://route`、`ireloc://favorite`、`ireloc://stop` URL Scheme |
| **数据与实测** | 收藏夹支持 **分组标签、关键词搜索与完整编辑（坐标/海拔/备注）**；支持收藏与路线 **JSON 整库备份/迁移与去重合并导入**；内置简中、繁中、英、日、韩、阿 6 语切换（含阿拉伯语 RTL 适配）；设置页支持按需 **手动检查 GitHub Releases 更新**（无强制更新）；内置 `CoreLocation` 实测面板与协议日志 |

---

## 与其他定位方案的差异

非越狱 iOS 生态中常见的单机定位工具主要分为三类技术路线：**本机虚拟外设（iReloc）**、**MitM 网络定位改写（MitM 版 Wloc）** 与 **开发者定位模拟（RoamControl 等）**。三者在注入层级、前置依赖、系统标识与策略兼容性上存在本质区别：

| 对比维度 | iReloc（本机虚拟外设） | MitM 类 Wloc（网络定位改写） | RoamControl（开发者定位模拟） |
| :--- | :--- | :--- | :--- |
| **底层原理** | 通过系统 `CoreAccessories` 创建本机虚拟外设与 iAP2 端点，完成 MFi-v3 鉴权后流式注入 NMEA-0183（`$GPGGA` / `$GPRMC`） | 通过代理模块或本地 Packet Tunnel 对 `gs-loc`（`/clls/wloc`）执行 HTTPS 解密（MitM），改写返回的 Wi-Fi / 基站定位坐标 | 通过 `LocalDevVPN` 本地回环与设备配对，调用系统开发者位置模拟服务（与 Xcode `Simulate Location` 同源） |
| **前置环境依赖** | 仅需签名安装 App；**无需电脑、配对文件、VPN/代理回环或 CA 证书**，蜂窝网络可单机运行 | 需第三方代理工具（Surge / Shadowrocket / Loon / QX 等）或内置 Packet Tunnel，且须**安装并完全信任自签 CA 根证书** | 需安装并连接 **`LocalDevVPN`**、完成设备配对（部分系统首次需借助电脑） |
| **VPN 槽位占用** | **不占用**（可选规则可复用现有代理） | **占用**（依赖代理软件或 Packet Tunnel 接管流量） | **占用**（需保持 `LocalDevVPN` 隧道连接，难以直接与其他代理并存） |
| **`CoreLocation` 来源标识** | `isProducedByAccessory = true`<br>`isSimulatedBySoftware = false`（标准外设 GPS 身份） | `isProducedByAccessory = false`<br>`isSimulatedBySoftware = false`（常规网络定位） | `isProducedByAccessory = false`<br>`isSimulatedBySoftware = true`（系统明确标记为软件模拟） |
| **受信任资产版本 `1014` 影响** | **不受影响**（不进行 HTTPS MitM 解密，可选防回弹规则仅 `REJECT` 拦截） | **受信任资产版本为 `1014` 时失效，此前版本有效** | **不受影响**（不依赖 `gs-loc` MitM 解密） |
| **主要局限** | 需自签或侧载安装。远距离定位可能失去锁定，后台运行受 Jetsam 管控 | **受信任资产版本 `1014` 下 MitM 失效**；高版本 iOS `locationd` 缓存顽固，常需飞行模式或重启清缓存 | 需维护设备配对状态与 `LocalDevVPN` 隧道；系统层面带有 `isSimulatedBySoftware = true` 软件模拟标记 |

---

## 系统兼容性

| 设备 / 系统 | 支持状态 | 说明 |
| :--- | :---: | :--- |
| **iPhone · iOS 16.0+** | 支持 | 已在 iOS 16.0 及以上未越狱真机实测通过 |
| **iPad · iPadOS 16.0+** | 支持 | 已在 iPadOS 16.0 及以上真机实测通过，支持 Wi-Fi 与蜂窝版 iPad |

> 本机虚拟外设通道仍需有效的 **MFi-v3** 凭据才能通过系统的外设鉴权。

---

## 使用方式

1. 打开 iReloc，在 **「定位」** 页通过地图选点、全球/附近地址搜索（支持中英混合与裸街道地址）、粘贴地图分享链接（如 Google Maps `maps.app.goo.gl` / Apple Maps / 高德 / 百度）或手动输入 WGS-84 坐标（自动匹配地形海拔，也支持手动修改），点击 **开始定位**。
2. 如首页提示需要刷新，点击 **「一键刷新定位服务」**，按画中画浮窗引导操作。
3. 首页显示 **「外设定位已生效」** 后，即可切换到其他 App 正常使用。
4. 结束时点击 **「停止并恢复」**，等待本机返回新的定位结果。

> 协议握手与数据 ACK 仅代表报文已送达外设通道，定位是否真正生效请以首页状态或 **「实测与日志」** 页的 `CoreLocation` 实测坐标及外设来源标志为准。
>
> **[远距离防回弹代理规则](#远距离防回弹代理规则)** 为可选配置，无法保证定位持续稳定。

---

## 远距离防回弹代理规则

可在 **「设置 → 防回弹代理规则」** 中复制或导出以下规则。仅凭定位回弹无法判断设备是否访问了某个网络服务。

**Surge（`.sgmodule`）/ Shadowrocket（`.module`）/ Loon（`.plugin`）**

```ini
#!name=iReloc Anti-Snapback
#!desc=Block Apple Wi-Fi/Cell location verification domains (gs-loc) to stabilize long-distance virtual GPS without breaking Apple Maps.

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

## 快捷指令

iReloc 提供 4 项 iOS 原生 **Apple 快捷指令（App Intents）**，均支持开关「显示画中画刷新浮窗」并支持 `ireloc://` URL Scheme：

| 动作名称 | 功能说明 |
| :--- | :--- |
| **开始虚拟定位** | 弹窗选择收藏地点（或固定某点）→ 启动虚拟外设定位 → 可选拉起刷新倒计时浮窗并跳转系统「定位服务」页清除缓存（同时输出 `prefs:root=Privacy&path=LOCATION`） |
| **开始收藏路线** | 直接加载并启动一条已收藏的轨迹路线，可选弹出刷新浮窗并跳转系统「定位服务」页 |
| **指定坐标定位** | 直接传入任意经纬度（支持 WGS-84 与 GCJ-02）与海拔启动虚拟外设定位，适合 NFC 与自动化联动 |
| **关闭虚拟定位** | 断开虚拟外设通道 → 可选拉起恢复倒计时浮窗并跳转系统「定位服务」页清除残留缓存，快速切回本机真实 GPS |

> 建议在系统设置中将 iReloc 的定位权限设为 **「始终」**，以保证切换至其他 App 或锁屏后的长时后台稳定性。

---

## 从源码构建

### 环境要求

- macOS 与 Xcode
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）

项目采用纯 Swift + Objective-C 实现，无需 Rust 或额外桥接库。

### 项目目录结构

```text
├── iReloc/
│   ├── App/            # 应用入口与 Apple Shortcuts (App Intents)
│   ├── LowLevelObjC/   # CoreAccessories 虚拟外设、iAP2 线协议、MFi-v3 与 Mach-O 完整性校验
│   ├── Core/           # Geo、Localization、Location、Protocol、Services、Simulation、State、Storage
│   ├── Features/       # Diagnostics、Map、Places、RefreshGuide、Search、Settings
│   ├── DesignSystem/   # 主题样式与通用 UI 组件
│   └── Resources/      # 6 语本地化文案、图标资源与本地 MFi/（已 gitignore）
├── iRelocTests/        # XCTest 单元测试套件（坐标纠偏、全球搜索/分享链接、GPX/备份、轨迹/NMEA、版本检查）
├── scripts/            # MFi 凭据与品牌混淆嵌入、Mach-O __TEXT 封签、本地 IPA 打包脚本
└── .github/workflows/  # ci.yml（无证书验证与单测）与 release.yml（IPA 打包发版）
```

### 1. 准备 MFi-v3 凭据

- **Debug 和模拟器单测** 可以在两份凭据均缺失时编译。Release 默认会中止。仅为测试无凭据构建，可给 `xcodebuild` 传入 `IRELOC_ALLOW_MISSING_MFI=YES`，或运行 `IRELOC_ALLOW_MISSING_MFI=YES ./scripts/build_release.sh`。此选项不会排除已有的凭据。仅提供其中一份文件时构建始终失败。
- **真机定位** 需要有效的 MFi-v3 凭据。请把以下两份文件放在本地，勿提交到仓库。
  - `iReloc/Resources/MFi/certificate.p7b`
  - `iReloc/Resources/MFi/identity.pk8`

### 2. 生成工程、运行单元测试与构建

```bash
xcodegen generate

# 在 iPhone 模拟器运行 iRelocTests 单元测试（无需签名）
xcodebuild test \
  -project iReloc.xcodeproj \
  -scheme iReloc \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination "platform=iOS Simulator,name=iPhone 16" \
  CODE_SIGNING_ALLOWED=NO

# 构建 arm64 Release 版本并执行 Mach-O __TEXT,__text 封签
xcodebuild build \
  -project iReloc.xcodeproj \
  -scheme iReloc \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO
```

### 3. 打包未签名 IPA（可选）

默认需要完整的 MFi 凭据。运行仓库内置脚本可生成 `build/iReloc-v<VERSION>.ipa` 和 SHA-256 校验文件。

```bash
./scripts/build_release.sh
```

在 Xcode 中配置自己的签名直接安装，或对打包后的 `build/iReloc-v<VERSION>.ipa` 使用 AltStore / SideStore / Sideloadly / 巨魔等工具自行重签安装。应用 Bundle ID 为 `com.ireloc.ios`（测试 Target 为 `com.ireloc.ios.tests`），显示名称为 `iReloc`。

### 4. GitHub Actions 自动化构建与发版

- **日常 CI 验证（[`.github/workflows/ci.yml`](./.github/workflows/ci.yml)）** 无需 Apple 签名证书或 GitHub Secrets。推送到主分支或提交拉取请求时，在 `macos-15-intel` 上校验脚本和多语言文件、生成工程、运行 `iRelocTests`，并验证 arm64 Release 编译与封签。仅变更 `README*.md`、`docs/**` 或 `LICENSE` 时跳过。
- **正式打包与发版（[`.github/workflows/release.yml`](./.github/workflows/release.yml)）**：同样使用 `CODE_SIGNING_ALLOWED=NO` 输出未签名 IPA，**无需 Apple `.p12` 签名证书**；仅需在 GitHub 仓库 **Settings → Secrets and variables → Actions** 中配置以下两项 MFi-v3 凭据 Secret（支持单行 Base64）：
  - `MFI_CERTIFICATE_P7B_B64`：`certificate.p7b` 的 Base64 内容
  - `MFI_IDENTITY_PK8_B64`：`identity.pk8` 的 Base64 内容
  - **含 MFi 的私有交付** 请在手动运行时填写 `draft_tag`（如 `v1.0.0`）。IPA 和 SHA-256 文件仅附在 Release 草稿中，供有写入权限的用户下载。已有标签保留原提交。
  - **无凭据测试** 仅限手动选择分支、留空 `draft_tag` 并勾选 `allow_without_mfi`。即使已配置完整的 Secrets，也会跳过解码。只配置其中一项会导致构建失败。此测试包无法启动 MFi 定位。
  - **公开仓库请注意** 分支上留空 `draft_tag` 会上传仓库读者可下载的 Actions 产物。推送 `v*` 标签会公开发布 Release。含 MFi 的 IPA 可被提取出私钥，切勿公开分享。

---

## 常见问题

<details>
<summary><strong>1. 开始定位或停止定位后，系统位置没有立刻切换 / 恢复？</strong></summary>

首页状态取决于最新的 `CoreLocation` 实测结果。启动后，iReloc 需要确认外设来源和目标位置。停止后，iReloc 会释放虚拟外设，等待本机返回新的定位结果。在此之前，地图可能仍显示上一次的位置。
</details>

<details>
<summary><strong>2. 为什么协议日志显示握手 / ACK 成功，但地图位置没有变化？</strong></summary>

iAP2 握手与 NMEA ACK 仅表示数据已成功发送至本机虚拟外设通道，不代表 `locationd` 已采纳该坐标作为当前定位源。请结合首页状态和 **「实测与日志」** 页的 `CoreLocation` 实测数据与 `isProducedByAccessory` 标志判断，必要时执行一次定位服务刷新。
</details>

<details>
<summary><strong>3. 为什么默认 Apple 地图在中国大陆会显示「高德地图」？</strong></summary>

受中国大陆测绘合规要求影响，iOS 原生 `MapKit` 在中国大陆环境下会自动使用高德地图底图与角标。如需无高德字样的纯国际 WGS-84 地图，可在地图右侧图层按钮或 **「设置」** 页切换为 **全球街道图 / OpenStreetMap / 全球卫星图**（全部免 API Key）。
</details>

<details>
<summary><strong>4. 为什么轨迹定位不生效、出发后不动或中途回弹？</strong></summary>

1. **等待起点锁定**。iReloc 会等待当前订阅和目标对应的 ACK。新的外设定位结果还需满足质量要求，且与起点相距不足 25 米。
2. **途中失去锁定**。实测位置持续偏离目标、定位质量下降或更新中断，都可能导致 iReloc 暂停轨迹，等待重新确认。单次波动不一定会暂停轨迹。
</details>

<details>
<summary><strong>5. 为什么远距离（跨城 / 跨国）定位刷新后仍然不生效？</strong></summary>

画中画倒计时只用于引导刷新。倒计时结束时，iReloc 可能仍在等待新的定位样本。目标距离较远或未知时，iReloc 需要连续两个符合要求的样本才能确认。日志中的 `awaiting_stability` 表示仍在等待稳定的定位结果。
</details>

<details>
<summary><strong>6. 为什么不能无限期长时间在后台运行（挂机一段时间后可能中断）？</strong></summary>

iReloc 的本机虚拟外设通道直接运行在 App 进程内，受非越狱 iOS 系统后台管控机制制约，无法像越狱系统守护进程（daemon）一样永久常驻：

1. **系统内存回收（Jetsam）**：在后台挂机期间，若前台使用相机、大型游戏、视频剪辑等高内存占用应用，iOS 会优先清理后台应用进程；一旦 iReloc 被系统终止，虚拟外设通道即刻断开，系统会逐步切回真实 GPS。
2. **后台定位权限与休眠策略**：若未将定位权限设为 **「始终」**，或设备开启了 **低电量模式**、长时间锁屏进入深度休眠，系统（RunningBoard / CoreLocation）会主动挂起或回收后台定位资格。

**延长稳定运行时间的建议**：

- 在系统设置中将 iReloc 的定位权限设为 **「始终」** 并保持 **「精确位置」** 开启；
- 关闭 **低电量模式**，挂机期间尽量减少切换高内存消耗应用；
- 在设置页开启 **「自然微漂移」**，并可将 NMEA 发送间隔适当调大至 **2.0–3.0 秒** 以降低后台 CPU 唤醒频率与功耗；
- 若会话意外被系统回收，重新打开 iReloc 首页后可直接点击 **「恢复」** 一键续接上次定位。
</details>

<details>
<summary><strong>7. 定位回弹时，日志中的 <code>quality_degraded</code> 和 <code>is_frozen</code> 表示什么？</strong></summary>

当外设上报的位置几乎不动、垂直误差估计值连续增大时，iReloc 可能将样本标记为 `is_frozen=true`，并记录原因 `quality_degraded`。旧版日志在 `accessory_lock_lost` 事件中用 `dead_reckoning_screening_block` 描述这一现象。

- `is_accessory` 和 `is_simulated` 是系统报告的来源标志。缺失时相应来源信息未知。
- `accuracy_m` 和 `vert_acc_m` 是水平和垂直误差估计值。`fix_age_s` 是从样本时间戳到应用处理该样本时经过的秒数。`distance_m` 是实测位置与当前目标的距离。
- `target_range` 按目标与本机上次已知位置之间的距离分档。超过 **15 km** 时记为 `far`。这是 iReloc 的确认策略，不能据此推断 iOS 的筛查阈值。
- `authorization_changed` 记录应用定位权限的变化。`location_batch_device_observed` 表示同批较早的样本里有新鲜的本机定位，末条未能体现。单凭这条摘要无法确认系统已切换来源。

`network` 只描述应用可用的网络路径。这些记录无法证实设备访问过特定网络服务，也无法确定是哪种 iOS 内部机制造成了回弹。
</details>

<details>
<summary><strong>8. 自签安装或导入 IPA 时报错损坏 / Bundle ID 不匹配（如 <code>does not match "iReloc.i"</code>）怎么办？</strong></summary>

在 iOS 上直接通过 **Safari** 下载 GitHub Release 中的 `.ipa` 文件时，部分系统版本存在概率性的下载截断/损坏问题，导致导入 AltStore、SideStore、LiveContainer 或其他自签工具时提示安装包损坏或 Bundle ID 不匹配。

- **解决方法**：避免使用 iOS Safari 直接下载 IPA，改用 **Chrome、电脑端浏览器或第三方下载工具** 重新下载，确认文件完整后再导入签名工具安装。
</details>

<details>
<summary><strong>9. 为什么「一键刷新」跳转到了设置首页而不是「定位服务」？可以全自动开关定位吗？</strong></summary>

- **无法自动开关定位服务**：iOS 沙盒严格禁止未越狱第三方 App 修改系统的「定位服务」总开关，因此每次切换远距离坐标或清除顽固缓存时仍需手动开关一次。
- **无法直接从 App 跳进子菜单**：iOS 18 及更新系统限制第三方 App 直接打开 `App-Prefs:` / `prefs:` 深度链接，因此 App 内按钮只能跳转到系统设置。
- **一步直达方案**：使用 iReloc 内置的 **Apple 快捷指令**（或在 **「设置 → 快捷指令」** 一键复制 `prefs:root=Privacy&path=LOCATION`），在系统「快捷指令」App 中配合「打开 URL」动作即可一步直达「隐私与安全性 → 定位服务」。
</details>

<details>
<summary><strong>10. 找不到 MFi-v3 凭据怎么办？新版为什么没有「设备连接 / 配对」页了？蜂窝网络能用吗？</strong></summary>

- **普通用户无需自行准备凭据**：GitHub Releases 中已提供可直接签名安装的预编译未签名 IPA；仅从源码自行编译时才需开发者自行向 Apple 申请并放入本地 `certificate.p7b` / `identity.pk8`。
- **新版已彻底去除配对与回环**：自 v1.0.3 起 iReloc 改用本机虚拟外设方案，底部 Tab 固定为「定位 / 设置 / 实测与日志」，**不再需要配对文件（`.plist` / `.rppairing`）、电脑、LocalDevVPN 或任何代理回环**。
- **支持蜂窝网络**：单机在 4G/5G 蜂窝数据下即可直接运行，无需连接 Wi-Fi。
</details>

<details>
<summary><strong>11. 如何隐藏顶部的蓝色定位状态栏 / 灵动岛胶囊？为什么系统设置里没有「后台 App 刷新」开关？</strong></summary>

- **隐藏灵动岛 / 蓝条**：先到系统 **「设置 → 隐私与安全性 → 定位服务 → iReloc」** 将权限设为 **「始终」**，再回到 iReloc 的 **「设置」** 页关闭 **「灵动岛 / 后台定位指示器」** 即可（若仅授予「使用 App 期间」，系统会强制显示蓝条无法隐藏）。
- **没有「后台 App 刷新」开关属于正常**：iReloc 依靠系统原生 **后台定位模式（`UIBackgroundModes: location`）** 维持后台运行，不依赖「后台 App 刷新」，只要保持定位权限为 **「始终」** 即可。
</details>

<details>
<summary><strong>12. 在 LiveContainer 等环境中，或通过「分享到 iReloc」导入 GPX / JSON 备份没反应怎么办？</strong></summary>

- 最新版已全面改用原生 UIKit `UIDocumentPickerViewController`（复制模式）并关闭原地文件访问权限，同时注册了 `.gpx` / `.xml` / `.json` 文档类型，支持按扩展名与文件内容自动识别；无论是应用内选择文件，还是从微信、文件、隔空投送直接分享到 iReloc，均会在沙盒内自动拷贝导入并切回地图页展示。
- 若之前在旧版或 LiveContainer 中遇到文件置灰、点击无反应或分享无响应，请升级至最新版 IPA；导入新 GPX 路线前请先停止正在运行的轨迹会话。
</details>

<details>
<summary><strong>13. 是否支持 iOS 15 或越狱 / 巨魔设备？</strong></summary>

iReloc 最低支持 **iOS / iPadOS 16.0+**，不兼容 iOS 15（缺少所需系统 API 与 SwiftUI / AppIntents 能力）。iOS 15 越狱或巨魔用户可直接使用对应系统的底层定位工具。
</details>

<details>
<summary><strong>14. 为什么在部分特定 App 中无法使用，或提交的 Issue 被直接关闭？</strong></summary>

iReloc 仅面向外设定位通信协议研究、应用开发调试与常规测试场景，**不对任何涉及打卡、规避风控/规则校验或其他违反相关规定与目标平台条款的使用场景提供适配与支持，相关咨询或 Issue 反馈将一律不予处理并直接关闭**。遇到常规使用问题请优先查阅本文档及上述常见问题自行排查。
</details>

---

## 免责声明与许可证

> **免责声明**：本项目仅用于外设定位通信协议研究、应用开发调试与自动化测试。使用者须严格遵守所在地区法律法规及目标服务的使用条款，因滥用本软件产生的一切后果由使用者自行承担。

本项目依据 **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)** 开源发布，完整条款请参阅 [LICENSE](./LICENSE)。任何基于本项目的修改版本在分发或通过网络提供交互服务时，均须在相同 AGPL-3.0 协议下公开完整对应源代码。
