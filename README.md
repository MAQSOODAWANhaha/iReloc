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
- **MFi-v3 凭据** 以加密形式内嵌于 IPA。客户端仍能使用这些凭据，含凭据的安装包请仅限授权人员访问。
- **AI 驱动的 UI 与交互体验全方位优化**：通过 AI 对所有页面的 UI 与交互体验进行了全面修改，界面更清晰、交互更友好。
- **定位与后台运行** 改进了目标切换、断线重连和后台权限检查。定位实测与协议日志可分别查看位置变化和通信状态。
- **全语种文案优化**：将界面提示与状态文案改写为更直观易懂的用户指引，并在画中画悬浮窗中增加系统设置路径提示。
- **全球多源搜索与地图分享链接解析**：新增「全球 / 附近」双作用域与四路并发搜索（Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OpenStreetMap `Nominatim`），支持中英混合地址与裸街道地址规范化（如 `85 Westcombe Ave`、`307 Towne Avenue South`）及去门牌街道兜底；支持直接粘贴 Google Maps / `maps.app.goo.gl`、Apple Maps、OpenStreetMap、高德、百度或 `geo:` 分享链接自动解析落点。
- **手动检查更新** 仅在「设置」中主动检查 GitHub Releases，启动时不会检查或强制更新。
- **分层重构与自动化测试** 涵盖重组 `iReloc` 分层目录，拆分高频 SwiftUI 状态（`AppChromeState`、`ProtocolLogStore`）与后台 GPX/备份解析（含 XXE 防护），新增 `iRelocTests` 单元测试套件。GitHub Actions 可在没有 Apple 签名证书的情况下验证构建并生成未签名 IPA。
- **2026-12-18 · v1.0.1**　固定定位用五个主状态说明最近的系统实测结果，把连接、等待第二点等进度单独展示。为区分回调静默和实际偏离，新增[状态流程图与日志示例](docs/location-status.md)。

---

## 简介

**iReloc** 是运行在 iPhone 与 iPad 上的定位模拟应用。它通过 `CoreAccessories` 在本机创建虚拟外设连接与 iAP2 端点，在链路同步和 MFi-v3 鉴权后发送 NMEA-0183（`$GPGGA` / `$GPRMC`）报文，并通过 `CoreLocation` 观察系统返回给本应用的位置。

本机通道支持蜂窝网络，无需实体外设、电脑、配对文件、VPN、代理或 Wi-Fi。定位是否持续更新取决于实际回调。

**网络与隐私**

地图、搜索、地址和海拔查询可能联网。启动时会尝试反查目标地址。系统解析失败后，备用服务 Nominatim 或 BigDataCloud 可能收到目标坐标。

<p align="center">
  <img src="docs/home.jpg" alt="iReloc 应用首页截图" width="300" />
</p>

---

## 核心功能

| 模块 | 能力说明 |
| :--- | :--- |
| **定位** | 地图点击选点、**全球 / 附近**四源并发搜索（Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim`，支持中英混合与裸街道地址规范化）、粘贴 Google Maps / `maps.app.goo.gl` / Apple Maps / OSM / 高德 / 百度 / `geo:` 分享链接直解坐标、手动输入 WGS-84 / GCJ-02 坐标与海拔、自动查询真实地形海拔、多级反地理编码兜底、显示选点与上次已知本机位置的距离，超过 15 km 时提示、运行中浏览并热更新目标位置 |
| **轨迹模拟** | 支持 **贴路规划**（多途经点沿路规划、长按拖动途经点微调）、**手绘轨迹**（单指描画操场跑道/公园环线，靠近起点自动平滑闭合）与 **GPX 导入/导出**（GPX 1.0/1.1），支持 **中段起跑**（拖动起跑进度条从路线任意位置出发）；内置步行/跑步/骑行/驾车 4 档预设、实时调速与 **配速（min/km）显示**、拟真配速波动与转弯减速、可选 **模拟红绿灯/短暂停顿**；支持单次/折返/闭合循环及 **目标里程 / 目标圈数自动停止** |
| **虚拟摇杆** | 独立 **360° 悬浮虚拟摇杆** 自由漫游模式，支持实时推杆转向、4 档快捷速度与自由调速，支持 **锁定航向自动巡航** |
| **多源地图与纠偏** | 默认使用 **Apple 地图（MapKit 原生）** 并内置精确中国大陆多边形 GCJ-02 ↔ WGS-84 双向纠偏（港澳台与海外零偏移）；同时内置免 API Key 的 **全球街道图（Esri） / OpenStreetMap / 全球卫星图** 纯原生 WGS-84 瓦片地图；可选 ±0.6 m 自然微漂移与关闭灵动岛后台提示 |
| **本机直连与刷新** | 订阅中断时根据近期实测决定是否重连。可选画中画刷新引导，自动倒计时为 7 秒或 18 秒，也可选 7、15、30 秒。代理规则为可选配置 |
| **后台定位** | 使用原生后台定位、事件驱动和单调时钟，检测更新中断并尝试恢复。持续运行会消耗电量 |
| **快捷指令与自动化** | 提供原生 Apple 快捷指令：**开始虚拟定位**、**开始收藏路线**、**指定坐标定位**（支持 WGS-84/GCJ-02）与 **关闭虚拟定位**（均支持开关画中画浮窗）；同时支持 `ireloc://start`、`ireloc://route`、`ireloc://favorite`、`ireloc://stop` URL Scheme |
| **数据与实测** | 收藏夹支持 **分组标签、关键词搜索与完整编辑（坐标/海拔/备注）**；支持收藏与路线 **JSON 整库备份/迁移与去重合并导入**；内置简中、繁中、英、日、韩、阿 6 语切换（含阿拉伯语 RTL 适配）；设置页支持按需 **手动检查 GitHub Releases 更新**（无强制更新）；内置 `CoreLocation` 实测面板与协议日志 |

---

## 与其他定位方案的差异

以下按常见实现比较。第三方工具的实际依赖和系统兼容性请以各自版本的文档为准。

| 对比维度 | iReloc（本机虚拟外设） | 网络定位改写 | 开发者定位模拟 |
| :--- | :--- | :--- | :--- |
| 原理 | 通过本机外设通道发送模拟位置 | 在网络层处理定位数据 | 使用开发测试环境提供模拟位置 |
| 依赖 | 已签名应用和有效的 MFi-v3 凭据，本机通道无需 VPN | 取决于网络工具和系统配置 | 取决于开发工具与设备配置 |
| 排查重点 | 检查通信、订阅及最新定位回调 | 检查网络工具的状态 | 检查开发会话和设备连接 |

系统为每条定位样本分别报告 `isProducedByAccessory` 和 `isSimulatedBySoftware`。标志缺失时，来源未知。

---

## 系统兼容性

| 设备 / 系统 | 支持状态 | 说明 |
| :--- | :---: | :--- |
| **iPhone · iOS 16.0+** | 最低部署目标 | 实际行为需结合机型、系统版本和构建号验证 |
| **iPad · iPadOS 16.0+** | 最低部署目标 | Wi-Fi 与蜂窝版均需在目标设备上验证 |

> 本机虚拟外设通道仍需有效的 **MFi-v3** 凭据才能通过系统的外设鉴权。

---

## 使用方式

1. 打开 iReloc，在 **「定位」** 页通过地图选点、全球/附近地址搜索（支持中英混合与裸街道地址）、粘贴地图分享链接（如 Google Maps `maps.app.goo.gl` / Apple Maps / 高德 / 百度）或手动输入 WGS-84 坐标（自动匹配地形海拔，也支持手动修改），点击 **开始定位**。
2. 点击地图左上角的状态栏，打开 **「定位实测与日志」**，查看最近回调的时间、坐标、来源和精度。
3. 查看固定定位的主状态和下方说明。**定位已确认 ✓** 表示系统最近返回给 iReloc 的外设位置已满足目标要求。其他应用收到的位置需单独验证。
4. 结束时点击 **「停止并恢复」**，等待本机返回新的定位结果。

> 地图标记表示当前目标或模拟进度。握手和 ACK 反映通信情况。没有新的定位回调时，当前位置暂时未知。
>
> **[远距离防回弹代理规则](#远距离防回弹代理规则)** 为可选配置，无法保证定位持续稳定。

### 固定定位状态怎么读

先看**系统实测距目标多远、多久前更新**。已确认后，超过等待更新的时限仍没有新读数，应用会显示「等待系统更新」，继续发送并保留监听。只有连续的新读数明确显示位置已离开目标范围，才会显示「已偏离目标」。

| 主状态 | 看到后怎么做 |
| --- | --- |
| 等待确认 | 连接、等待订阅或显示「等待第二次定位 · 1/2」时，先等下一步。 |
| 定位已确认 ✓ | 水平位置已达标。仅有垂直精度告警时无需刷新。 |
| 等待系统更新 | 查看上次实测时间、距离和通信状态。单纯静默时继续等待。需要手动刷新时可使用更多操作。 |
| 定位待复核 | 查看来源、实测距离和误差。单个远点、来源变化或精度不足时，等待后续证据。 |
| 已偏离目标 | 核对连续偏离的读数。只有新的本机读数还持续接近启动前的有效参考点，才会提示疑似回弹。 |
| 定位服务异常 | 检查定位权限和「精确位置」。权限正常时再检查订阅状态。 |

点击「更新到此位置」后，新目标从头计数。关闭再开启「精确位置」也需要重新确认。点击「停止并恢复」后，应用会先结束会话，再单独验证本机位置。

[查看状态流程图、单点与双点规则、订阅恢复及日志示例](docs/location-status.md)

---

## 远距离防回弹代理规则

设置中可查看和导出可选规则。网络路径变化不能证明规则命中，规则也可能影响其他服务。请勿仅凭刷新提示判断网络请求是否被拦截。

**Surge（`.sgmodule`）/ Shadowrocket（`.module`）/ Loon（`.plugin`）**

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

## 快捷指令

iReloc 提供 4 项 iOS 原生 **Apple 快捷指令（App Intents）**，均支持开关「显示画中画刷新浮窗」并支持 `ireloc://` URL Scheme：

| 动作名称 | 功能说明 |
| :--- | :--- |
| **开始虚拟定位** | 选择收藏地点或预设地点后启动定位，可选显示刷新引导或尝试打开系统设置 |
| **开始收藏路线** | 加载并启动已收藏的路线，可选显示刷新引导或尝试打开系统设置 |
| **指定坐标定位** | 直接传入任意经纬度（支持 WGS-84 与 GCJ-02）与海拔启动虚拟外设定位，适合 NFC 与自动化联动 |
| **关闭虚拟定位** | 断开本机虚拟外设，等待新的本机定位。可选显示恢复引导或尝试打开系统设置 |

> 按需授予定位权限。切换应用或锁屏后，请通过新的回调核对后台更新是否持续。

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
│   ├── Core/           # Confirmation、Diagnostics、Localization、Location、Protocol、Services、Session、Simulation、State、Storage
│   ├── Features/       # Diagnostics、Map、Places、RefreshGuide、Search、Settings
│   ├── DesignSystem/   # 主题样式与通用 UI 组件
│   └── Resources/      # 6 语本地化文案、图标资源与本地 MFi/（已 gitignore）
├── Packages/GeoKit/    # 坐标、坐标系转换与路线几何（本地 Swift Package）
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

- **日常 CI 验证（[`.github/workflows/ci.yml`](./.github/workflows/ci.yml)）** 无需 Apple 签名证书或 GitHub Secrets。推送到 `main` 或 `master` 分支或提交拉取请求时，默认在 `macos-15-intel` 上校验脚本和多语言文件、生成工程、运行 `iRelocTests`，并验证 arm64 Release 编译与封签。仅变更 `README*.md`、`docs/**` 或 `LICENSE` 时跳过。
- **正式打包与发版（[`.github/workflows/release.yml`](./.github/workflows/release.yml)）**：同样使用 `CODE_SIGNING_ALLOWED=NO` 输出未签名 IPA，**无需 Apple `.p12` 签名证书**；仅需在 GitHub 仓库 **Settings → Secrets and variables → Actions** 中配置以下两项 MFi-v3 凭据 Secret（支持单行 Base64）：
  - `MFI_CERTIFICATE_P7B_B64`：`certificate.p7b` 的 Base64 内容
  - `MFI_IDENTITY_PK8_B64`：`identity.pk8` 的 Base64 内容
  - **含 MFi 的私有交付** 请在手动运行时填写 `draft_tag`（如 `v1.0.1`）。IPA 和 SHA-256 文件仅附在 Release 草稿中，供有写入权限的用户下载。已有标签保留原提交。若同名草稿或 Release 已存在，工作流会中止。
  - **无凭据测试** 仅限手动选择分支、留空 `draft_tag` 并勾选 `allow_without_mfi`。即使已配置完整的 Secrets，也会跳过解码。只配置其中一项会导致构建失败。此测试包无法启动 MFi 定位。
  - **公开仓库** 推送 `v*` 标签会跳过 IPA 打包。请在测试通过的提交上单独发布版本说明和源码。手动构建时，留空 `draft_tag` 需勾选 `allow_without_mfi`，生成的 Actions 制品对仓库读者可见。含 MFi 的 IPA 只供授权人员使用，发布草稿前请先移除 IPA 和校验文件。

---

## 常见问题

<details>
<summary><strong>1. 开始定位或停止定位后，系统位置没有立刻切换 / 恢复？</strong></summary>

启动后，系统可能仍返回本机位置。停止时，`session_stop_requested` 记录停止请求，`session_ended` 记录会话结束。`real_location_recovery_started` 表示开始验证本机位置，`real_location_restored` 表示已收到合格的本机新读数。若看到 `real_location_recovery_ended`，请查看 `recovery_result`。单独的 `location_stopped` 只表示订阅停止。
</details>

<details>
<summary><strong>2. 为什么协议日志显示握手 / ACK 成功，但地图位置没有变化？</strong></summary>

握手和 ACK 反映通信进度。固定定位还需要系统回传合格位置。打开「定位实测与日志」，核对来源、时间、水平精度和距目标距离。若回调在排队期间收到了新的 ACK，`ack_count` 保留接收回调时的计数，`ack_count_at_processing` 记录处理时的计数。`has_ack` 表示处理时当前订阅是否已收到足够的有效 ACK。
</details>

<details>
<summary><strong>3. 为什么默认 Apple 地图在中国大陆会显示「高德地图」？</strong></summary>

中国大陆的 Apple 地图可能显示高德底图与署名。可以通过地图右侧的图层按钮或「设置」切换到全球街道图、OpenStreetMap 或全球卫星图。出现显示偏差时先核对坐标系和纠偏设置。切换图层不能验证定位来源。
</details>

<details>
<summary><strong>4. 为什么轨迹定位不生效、出发后不动或中途回弹？</strong></summary>

1. **等待起点锁定**时，当前订阅和目标需要收到对应的 ACK。定位样本须来自外设、满足质量要求且距起点不足 25 米。远距或距离未知时需连续两个合格样本。
2. **途中暂停**时，先检查是否手动暂停。行进中的容差会随模式和速度变化。持续偏离、质量下降或更新中断都可能触发暂停，等待重新确认。
</details>

<details>
<summary><strong>5. 为什么远距离（跨城 / 跨国）定位刷新后仍然不生效？</strong></summary>

画中画倒计时只用于引导操作。自动模式一般为 7 秒，判定为远距时为 18 秒，也可选 7、15、30 秒。同一引导失败后直接再次操作，倒计时可能延至至少 25 秒。重新打开引导会重置重试次数。

倒计时结束后仍要等系统新读数。首次确认时，若目标距上次已知本机位置超过 15 km，或距离未知，需要两个合格点。如果同一目标已确认过，只是短暂没有更新或发生软重连，通常一个合格点就能恢复确认。严格复核需要两个新点，近距离也一样。

`awaiting_stability` 表示还在等第二点，`awaiting_dwell` 表示还在等稳定。即使两点相隔 15 秒，只要各自足够新，且第二点在配对期限内到达，仍可完成双点确认。看到 `1/2` 时先等下一次回传。
</details>

<details>
<summary><strong>6. 为什么不能无限期长时间在后台运行（挂机一段时间后可能中断）？</strong></summary>

虚拟外设通道运行在应用进程内。iOS 可能暂停或终止后台应用。仅凭定位回调中断不能断定应用被系统终止。

- 按同一会话核对 `app_background` 和 `app_foreground`。比较后台时长、发送、ACK 和定位回调的次数及最长间隔。记录低电量模式与锁屏情况，并检查定位权限及「精确位置」。
- NMEA 发送间隔和系统返回位置的间隔可能不同。轨迹与摇杆模式还会按运动状态调整发送节奏。自然微漂移会改变输出，省电效果需要实测。
- 重新打开应用后，如有「恢复」入口，可尝试续接上次会话，并重新核对实测结果。
</details>

<details>
<summary><strong>7. 为什么提示需要复核？如何判断位置是否偏离目标？</strong></summary>

先按 `session_id` 和 `target_revision` 找到同一目标，再看 `window_revision` 是否改变。默认的「业务事件」保留确认变化、首次持续偏离、疑似回弹等关键记录。「诊断」可查样本和前后台变化。查找 `FFFA` 或 `acknowledged` 时请切到「全部」。搜索限当前分类，复制全部日志仍会导出所有保留的脱敏记录。

- **还原当时的状态。** `display_state` 说明界面显示的具体原因。`state=degraded` 时可能看到 `confirmed=false` 和 `has_lock=true`，应用暂时保留内部锁，等待新位置。
- **没有新读数。** `callback_timeout` 表示未及时收到回调。`fix_timeout` 表示有回调但缺少可用新点。结合 `ignored_*`、`last_callback_s`、`last_accepted_s` 和 `last_match_s` 核对。
- **精度变化。** `low_accuracy` 指水平精度不足。固定定位下，`is_frozen=true` 或 `vertical_risk=true` 只提示垂直精度风险，水平匹配仍可确认。
- **判断偏离。** 对已经确认的目标，比较 `distance_m` 和 `accuracy_m`，再看 `is_accessory`、`is_simulated` 和连续读数。`accessory_lock_lost`、`recovery_timeout` 或 `refresh_required` 单独出现都不能证明回弹。
- **判断是否需要操作。** `location_observation_advisory` 建议继续观察。若收到 `refresh_required`，先查看随后是否已有新点达标。候选点到达时提示可暂缓，确认后旧提示会撤销。

`network` 和 `network_at_processing` 分别记录接收与处理定位时观察到的网络路径。仅凭切网时间或 `other` 无法确认代理规则命中，也无法判定蜂窝网络导致偏离。

[详细字段与示例](docs/location-status.md#怎样从日志还原一次变化)以当前源码为准。旧构建可能缺少部分字段，请结合 `session_started` 中的 `build` 判断。
</details>

<details>
<summary><strong>8. 自签安装或导入 IPA 时报错损坏 / Bundle ID 不匹配（如 <code>does not match "iReloc.i"</code>）怎么办？</strong></summary>

重签前，先比对原始 IPA 与同一构建的 SHA-256 校验文件，检查压缩包能否正常打开。校验失败时从可信来源重新下载。

若校验通过，请核对版本、构建号、目标 Bundle ID、签名配置和设备环境。重签后的文件哈希可能变化。
</details>

<details>
<summary><strong>9. 为什么「一键刷新」跳转到了设置首页而不是「定位服务」？可以全自动开关定位吗？</strong></summary>

应用和快捷指令只能尝试打开设置。`settings_url_opened` 说明系统接受了请求，具体打开的页面可能因系统版本而异。若停在设置首页，可手动进入 **「设置 → 隐私与安全性 → 定位服务」**。

iReloc 无法自动切换总开关。总开关会影响其他应用，建议先检查本应用权限和实测数据。
</details>

<details>
<summary><strong>10. 找不到 MFi-v3 凭据怎么办？新版为什么没有「设备连接 / 配对」页了？蜂窝网络能用吗？</strong></summary>

- 真机使用外设定位需要有效的 MFi-v3 凭据。日常 CI 不提供安装包。含凭据的 IPA 通过仅仓库写入者可见的草稿交付，无凭据测试包仅用于构建测试。
- 本机通道不需要配对文件、代理或 Wi-Fi，可使用蜂窝网络。底部可切换定位、轨迹和摇杆，地图右侧齿轮进入设置，左上角状态栏进入实测与日志。
- 同一版本可有多次构建。核对设置中版本后的构建号，以及 `session_started` 中的 `build`。
</details>

<details>
<summary><strong>11. 如何隐藏顶部的蓝色定位状态栏 / 灵动岛胶囊？为什么系统设置里没有「后台 App 刷新」开关？</strong></summary>

「设置」提供后台定位指示器偏好。授权为「始终」时，关闭指示器还会影响应用是否维持后台活动会话。系统决定最终显示效果。

本应用通过后台定位模式接收位置更新。「后台 App 刷新」开关和「始终」授权都不能单独保证持续更新。
</details>

<details>
<summary><strong>12. 在 LiveContainer 等环境中，或通过「分享到 iReloc」导入 GPX / JSON 备份没反应怎么办？</strong></summary>

- 外部分享时，请确认导入请求。如无响应，先将文件保存到「文件」，再从应用内选择副本。支持 GPX、GPX 格式的 XML 和 iReloc JSON 备份。
- 多点 GPX 需先停止正在运行的定位会话。导入单点前需停止轨迹或摇杆会话。JSON 合并可能更新已有的收藏和路线，导入前请先备份。
</details>

<details>
<summary><strong>13. 是否支持 iOS 15 或越狱 / 巨魔设备？</strong></summary>

最低部署目标为 **iOS / iPadOS 16.0**，不支持 iOS 15。其他安装环境需单独验证。
</details>

<details>
<summary><strong>14. 为什么在部分特定 App 中无法使用，或提交的 Issue 被直接关闭？</strong></summary>

iReloc 仅面向外设定位通信协议研究、应用开发调试与常规测试场景，**不对任何涉及打卡、规避风控/规则校验或其他违反相关规定与目标平台条款的使用场景提供适配与支持，相关咨询或 Issue 反馈将一律不予处理并直接关闭**。遇到常规使用问题请优先查阅本文档及上述常见问题自行排查。

反馈问题时请提供系统版本、构建号、模式、时间段、操作步骤、预期结果和实际结果。只分享经过检查的脱敏日志，请勿附带 IPA、凭据、完整坐标或个人路线。
</details>

---

## 免责声明与许可证

> **免责声明**：本项目仅用于外设定位通信协议研究、应用开发调试与自动化测试。使用者须严格遵守所在地区法律法规及目标服务的使用条款，因滥用本软件产生的一切后果由使用者自行承担。

本项目依据 **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)** 开源发布，完整条款请参阅 [LICENSE](./LICENSE)。任何基于本项目的修改版本在分发或通过网络提供交互服务时，均须在相同 AGPL-3.0 协议下公开完整对应源代码。
