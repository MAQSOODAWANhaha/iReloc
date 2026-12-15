<div align="center">
  <img src="docs/icon.png" alt="iReloc Icon" width="96" height="96" />
  <h1>iReloc</h1>
  <p><strong>iPhone・iPad 向けオンデバイス仮想アクセサリ位置情報シミュレーター</strong></p>
  <p>
    Swift・Objective-C 製 · 6言語対応（日本語・英語・簡体字中国語・繁体字中国語・韓国語・アラビア語） · オンデバイス仮想アクセサリによるアクセサリ級 GPS 注入
  </p>
  <p>
    <a href="./README.md">中文</a> · <a href="./README_en.md">English</a> · <strong>日本語</strong> · <a href="./README_ar.md">العربية</a> · <a href="https://ireloc.com">公式サイト iReloc.com ↗</a>
  </p>
  <p>
    <a href="https://ireloc.com"><img src="https://img.shields.io/badge/Website-iReloc.com-33B8FF?style=flat-square" height="20" /></a>
    <a href="#対応環境"><img src="https://img.shields.io/badge/Platform-iOS%20%7C%20iPadOS%2016.0%2B-0A84FF?style=flat-square" height="20" /></a>
    <a href="#ソースからビルド"><img src="https://img.shields.io/badge/Stack-Swift%20%7C%20ObjC-F05138?style=flat-square" height="20" /></a>
    <a href="#免責事項とライセンス"><img src="https://img.shields.io/badge/License-AGPL--3.0-red?style=flat-square" height="20" /></a>
  </p>
</div>

---

## 更新情報

> [!IMPORTANT]
> **ベースプロジェクトと謝辞**：オリジナルプロジェクト [Reukix/Reloc](https://github.com/Reukix/Reloc) は更新を終了しており、本プロジェクトはその基盤をもとに改良・最適化を行ったフォーク版です。原作者に心より感謝いたします。
>
> **無断転売への注意喚起・免責事項**：本プロジェクトは無料のオープンソースであり、**開発・デバッグおよび技術研究用途に限定**されています。有料転売品の購入は避けてください。違法・不正・グレーマーケット用途での使用を固く禁じ、悪用によって生じた一切の責任は利用者が負うものとします。

オリジナル版からの主な改善点：

- **転売防止・免責事項の追加**：無断転売への注意喚起および免責事項を明記しました。
- **IPA 内 MFi-v3 認証情報の平文露出を修正**：`.ipa` 内の平文 `MFi/` ディレクトリを削除し、認証情報の暗号化埋め込み保護に変更しました。
- **AI を活用した UI / UX の全面最適化**：AI を活用してすべての画面の UI と操作体験を全面的に見直し、より見やすく使いやすいインターフェースに仕上げました。
- **位置戻し防止とバックグラウンド維持の強化**：座標更新や再接続時の空フレーム断絶を解消し、遠距離高信頼 NMEA 出力・滑らかな微小ドリフト・`CLBackgroundActivitySession` 権限ガード・拡張 `gs-loc` ルールを導入しました。
- **全言語の文言改善**：6 言語すべての案内文言をより分かりやすく改善し、PiP ガイドに設定画面のパス案内を追加しました。
- **グローバル多ソース検索＆地図共有リンク解析**：「グローバル / 周辺」検索スコープを追加し、Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim` の 4 ソースを並列統合。日英/中英混在や番地付き単独通り名（`85 Westcombe Ave`、`307 Towne Avenue South` など）の正規化および通りレベルフォールバックに対応。Google Maps / `maps.app.goo.gl`、Apple マップ、OpenStreetMap、高徳地図、百度地図、`geo:` リンクの貼り付け解析もサポート。
- **強制アップデート廃止（手動確認のみ）**：起動時の自動通信や強制ロックを撤廃し、設定画面から手動で GitHub Releases の最新リリースを確認できる機能のみを残しました。
- **レイヤー構成・最適化・ユニットテスト / CI**：ソースコードを階層ディレクトリへ再編し、高頻度 SwiftUI 状態（`AppChromeState`、`ProtocolLogStore`）およびバックグラウンド GPX/バックアップ解析（XXE 対策済み）を分離。`iRelocTests` ユニットテスト群と証明書不要の GitHub Actions CI / Release ワークフローを整備しました。

---

## 概要

**iReloc** は、iPhone および iPad 本体のみで動作するアクセサリ級の位置情報シミュレーションアプリです。システムの `CoreAccessories` を通じてデバイス内に仮想アクセサリ接続と iAP2 エンドポイントを直接構築し、iAP2 リンク同期・MFi-v3 認証・NMEA-0183（`$GPGGA` / `$GPRMC`）ストリーム送信を行うことで、iOS に標準外部 GPS アクセサリとしてリアルタイム座標を認識させます。

**物理アクセサリ不要・PC不要・ペアリングファイル不要・ループバックプロキシ／VPN 不要・Wi-Fi 不要**で、モバイルデータ通信（4G/5G）環境下でも単体で位置注入が完結します。

<p align="center">
  <img src="docs/home_en.jpg" alt="iReloc ホーム画面" width="300" />
</p>

---

## 主な機能

| モジュール | 機能詳細 |
| :--- | :--- |
| **固定位置シミュレーション** | 地図タップ選択、**グローバル / 周辺**の 4 ソース並列検索（Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim`、混在表記・単独通り名正規化対応）、Google Maps / `maps.app.goo.gl` / Apple マップ / OSM / 高徳 / 百度 / `geo:` 共有リンクからの座標直接抽出、WGS-84 / GCJ-02 座標・標高の手動入力、実際の地形標高の自動取得、多段逆ジオコーディング、実位置との距離計測および 15 km 超の遠距離警告、実行中のターゲット位置ホット更新 |
| **ルートシミュレーション** | **道路ルート作成**（複数経由地の道路スナップ、長押しドラッグで微調整）、**手描きルート**（1本指でトラック／公園周回を描画し始点付近で自動ループ閉合）、**GPX インポート／エクスポート**（GPX 1.0/1.1）に対応。**途中地点からの開始**（スライダーで任意位置から出発）、歩行／ランニング／自転車／車の4プリセット、リアルタイム速度調整と **ペース（min/km）表示**、自然なペース変動とカーブ減速、任意の **信号待ち／小休止シミュレーション**、単発／往復／ループおよび **目標距離・目標周回数での自動停止** を搭載 |
| **仮想ジョイスティック** | 独立した **360° フローティング仮想ジョイスティック** による自由移動モード。リアルタイムの方向操作、4段階クイック速度と自由変速、**方位ロック自動クルーズ**（バックグラウンドでも固定方位へ定速移動）に対応 |
| **マルチマップ・座標補正** | デフォルトはネイティブ **Apple マップ（MapKit）** で、中国本土ポリゴンによる高精度 GCJ-02 ↔ WGS-84 双方向補正を内蔵（香港・マカオ・台湾および海外はオフセットゼロ）。さらに API キー不要の純粋 WGS-84 タイル地図（**Esri 世界地図 / OpenStreetMap / 衛星写真**）を内蔵。±0.6 m の自然な微小ゆらぎ、Dynamic Island／ステータスバー表示のオン／オフ切替に対応 |
| **ローカル直結・戻し防止** | ローカル仮想アクセサリ切断時の自動指数バックオフ再接続、**位置情報サービスをワンタップ更新（PiP カウントダウン：自動 7秒/18秒 または 7/15/30秒）**、Surge / Shadowrocket / Loon / Clash / Quantumult X 向けの安全な戻し防止プロキシルール（`gs-loc` のみ遮断し Apple マップと検索を維持）を内蔵 |
| **長時間バックグラウンド維持** | 純粋なネイティブ位置情報バックグラウンドモード（無音音声再生の競合・余分な電力消費なし）、イベント駆動の低ウェイクアップループ、単調クロックによる時刻補正耐性、一時切断や意図しない購読解除からの自動復旧 |
| **ショートカット・自動化** | 4つのネイティブ **Apple ショートカット（App Intents）**：**仮想位置情報を開始**、**保存済みルートを開始**、**座標を指定して位置を開始**（WGS-84 / GCJ-02 対応）、**仮想位置情報を停止**（いずれも PiP ガイド表示のオン／オフ対応）。`ireloc://start`、`ireloc://route`、`ireloc://favorite`、`ireloc://stop` URL スキームにも対応 |
| **データ管理・診断** | お気に入りの **グループタグ・キーワード検索・完全編集（座標／標高／メモ）**、お気に入り＋ルート一括の **JSON バックアップ／移行および重複排除マージインポート**、6言語切替（日・英・簡体中・繁体中・韓・アラビア語 RTL 完全対応）、設定画面の **手動 GitHub Releases 更新チェック**（強制更新なし）、リアルタイム `CoreLocation` 診断パネルとプロトコルログを内蔵 |

---

## 他の位置情報ツールとの違い

非脱獄 iOS 環境における主な単体位置情報ツールは、**オンデバイス仮想アクセサリ（iReloc）**、**MitM ネットワーク位置書き換え（MitM 版 Wloc）**、**開発者向け位置シミュレーション（RoamControl 等）** の 3 方式に大別されます。注入レイヤー・前提要件・システム識別フラグ・ポリシー互換性に本質的な違いがあります。

| 比較項目 | iReloc（オンデバイス仮想アクセサリ） | MitM 版 Wloc（ネットワーク位置書き換え） | RoamControl（開発者向け位置シミュレーション） |
| :--- | :--- | :--- | :--- |
| **基本原理** | システムの `CoreAccessories` でローカル仮想アクセサリと iAP2 エンドポイントを作成し、MFi-v3 認証後に NMEA-0183（`$GPGGA` / `$GPRMC`）をストリーム注入 | プロキシモジュールまたはローカル Packet Tunnel で `gs-loc`（`/clls/wloc`）を HTTPS 復号（MitM）し、返却される Wi-Fi／基地局座標を書き換え | `LocalDevVPN` ローカルループバックとデバイスペアリングを介して、iOS の開発者向け位置シミュレーションサービス（Xcode `Simulate Location` と同系統）を呼び出し |
| **前提環境** | 署名済みアプリのインストールのみ。**PC・ペアリングファイル・VPN／プロキシループバック・CA 証明書は不要**、モバイル通信単体で動作 | Surge / Shadowrocket / Loon / QX 等のプロキシアプリまたは内蔵 Packet Tunnel が必要。加えて**自己署名ルート CA 証明書のインストールと完全な信頼**が必須 | **`LocalDevVPN`** の導入・常時接続およびデバイスペアリングが必要（一部 OS では初回ペアリングに PC が必要） |
| **VPN スロット占有** | **占有しない**（任意のルールは既存プロキシで利用可能） | **占有する**（プロキシアプリまたは Packet Tunnel による通信処理に依存） | **占有する**（`LocalDevVPN` トンネルの維持が必要で、他のプロキシアプリとの併用が困難） |
| **`CoreLocation` ソース識別** | `isProducedByAccessory = true`<br>`isSimulatedBySoftware = false`（標準外部 GPS アクセサリ扱い） | `isProducedByAccessory = false`<br>`isSimulatedBySoftware = false`（通常のネットワーク測位扱い） | `isProducedByAccessory = false`<br>`isSimulatedBySoftware = true`（システムがソフトウェア模擬と明示） |
| **トラストアセットバージョン `1014` の影響** | **影響なし**（HTTPS MitM 復号を行わず、任意の戻し防止ルールも `REJECT` 遮断のみ） | **トラストアセットバージョン `1014` では動作不可、それ以前のバージョンで有効** | **影響なし**（`gs-loc` の MitM 復号に依存しない） |
| **主な制約** | サイドロード／署名が必要。遠距離では位置の確認が途切れる場合があり、バックグラウンド動作は Jetsam の制御対象 | **トラストアセットバージョン `1014` で MitM が無効化**。近年の iOS では `locationd` キャッシュが強く、機内モードや再起動によるクリアが必要になりやすい | ペアリング状態と `LocalDevVPN` トンネルの維持が必要。システムレベルで `isSimulatedBySoftware = true` フラグが付与される |

---

## 対応環境

| デバイス / OS | 対応状況 | 備考 |
| :--- | :---: | :--- |
| **iPhone · iOS 16.0+** | 対応 | iOS 16.0 以降の非脱獄実機にて動作確認済み |
| **iPad · iPadOS 16.0+** | 対応 | iPadOS 16.0 以降の Wi-Fi / Cellular モデル実機にて動作確認済み |

> オンデバイス仮想アクセサリ通信路のシステム認証を通過するには、有効な **MFi-v3** 認証情報が必要です。

---

## 使い方

1. iReloc を開き、**「位置情報」** タブで地図タップ・グローバル／周辺検索（混在住所や通り名のみにも対応）・地図共有リンク（`maps.app.goo.gl` / Apple マップ / 高徳 / 百度など）の貼り付け・WGS-84 座標の手動入力（地形標高は自動取得・手動変更可）で地点を選び、**「位置情報を開始」** をタップします。
2. ホームに更新を促す案内が出たら、**「位置情報サービスをワンタップ更新（PiPガイド）」** をタップし、画面の案内に従ってください。
3. ホーム画面に **「アクセサリGPSが有効です」** と表示されたら、そのまま他のアプリへ切り替えて使用できます。
4. 終了時は **「停止して復元」** をタップし、端末から新しい測位結果が届くのを待ちます。

> プロトコルログのハンドシェイクや ACK は仮想アクセサリ通信路への送信完了のみを示します。実際にシステム側へ反映されたかは、ホーム状態または **「診断」** タブの `CoreLocation` 実測座標と `isProducedByAccessory` フラグで確認してください。
>
> **[遠距離戻し防止プロキシルール](#遠距離戻し防止プロキシルール)** は任意の設定です。位置の安定を保証するものではありません。

---

## 遠距離戻し防止プロキシルール

以下のルールは **「設定 → 遠距離戻し防止プロキシルール」** からコピーまたは書き出しできます。位置の引き戻しだけでは、端末が特定のネットワークサービスに接続したかどうかは分かりません。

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

## ショートカット

iReloc は 4 つのネイティブ **Apple ショートカット（App Intents）** を提供し、すべて「PiP 更新ガイドの表示」切替と `ireloc://` URL スキームに対応しています：

| アクション名 | 機能説明 |
| :--- | :--- |
| **仮想位置情報を開始** | お気に入り地点を選択（または固定指定）→ 仮想アクセサリ GPS を開始 → 任意で PiP 更新タイマーを起動し「位置情報サービス」画面へ遷移してキャッシュを消去（`prefs:root=Privacy&path=LOCATION` も出力） |
| **保存済みルートを開始** | 保存済みのルートを直接読み込んで移動シミュレーションを開始（PiP ガイドと設定遷移は任意） |
| **座標を指定して位置を開始** | 任意の緯度・経度（WGS-84 / GCJ-02 対応）と標高を直接渡して仮想 GPS を開始。NFC タグやオートメーション連携に最適 |
| **仮想位置情報を停止** | 仮想アクセサリ通信路を切断 → 任意で復元用 PiP カウントダウンを起動し「位置情報サービス」画面へ遷移して残留キャッシュを消去、実 GPS へ迅速に復帰 |

> 他アプリへの切替や画面ロック後も長時間安定して動作させるため、iOS 設定で iReloc の位置情報権限を **「常に」** にしておくことを推奨します。

---

## ソースからビルド

### 必要環境

- macOS および Xcode
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）

純粋な Swift + Objective-C で構成されており、Rust や追加のブリッジライブラリは不要です。

### ディレクトリ構成

```text
├── iReloc/
│   ├── App/            # アプリエントリーポイント & Apple ショートカット (App Intents)
│   ├── LowLevelObjC/   # CoreAccessories 仮想アクセサリ、iAP2 プロトコル、MFi-v3 & Mach-O 検証
│   ├── Core/           # Geo、Localization、Location、Protocol、Services、Simulation、State、Storage
│   ├── Features/       # Diagnostics、Map、Places、RefreshGuide、Search、Settings
│   ├── DesignSystem/   # テーマおよび共通 UI コンポーネント
│   └── Resources/      # 6 言語ローカライズ、アセット、ローカル MFi/ 認証ファイル（gitignore 済み）
├── iRelocTests/        # XCTest ユニットテスト（座標変換、検索／リンク解析、GPX／バックアップ、軌跡／NMEA、更新確認）
├── scripts/            # MFi／ブランド難読化埋め込み、Mach-O __TEXT シール、ローカル IPA パッケージスクリプト
└── .github/workflows/  # ci.yml（署名不要のビルド＆テスト）と release.yml（IPA 生成・リリース公開）
```

### 1. MFi-v3 認証情報の準備（任意）

- **ローカルビルドおよびシミュレータテストのみの場合は不要**です（未配置時は `RL_MFI_VAULT_PRESENT 0` としてビルドが通ります）。
- **実機での仮想アクセサリ動作および Release IPA ビルド時**は、有効な MFi-v3 認証情報を用意し以下のローカルパスへ配置します（`.gitignore` 指定済み、リポジトリへコミットしないでください）：
  - `iReloc/Resources/MFi/certificate.p7b`
  - `iReloc/Resources/MFi/identity.pk8`

### 2. プロジェクト生成・テスト実行・ビルド

```bash
xcodegen generate

# iPhone シミュレータで iRelocTests を実行（署名不要）
xcodebuild test \
  -project iReloc.xcodeproj \
  -scheme iReloc \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination "platform=iOS Simulator,name=iPhone 16" \
  CODE_SIGNING_ALLOWED=NO

# arm64 Release ビルドおよび __TEXT,__text シールを実行
xcodebuild build \
  -project iReloc.xcodeproj \
  -scheme iReloc \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO
```

### 3. 未署名 IPA のパッケージ化（任意）

同梱スクリプトを実行すると `build/iReloc-v<VERSION>.ipa` が生成され SHA-256 が出力されます：

```bash
./scripts/build_release.sh
```

Xcode でご自身の署名を設定して直接インストールするか、生成された `build/iReloc-v<VERSION>.ipa` を AltStore / SideStore / Sideloadly / TrollStore 等で署名してインストールしてください。Bundle ID は `com.ireloc.ios`（テストターゲットは `com.ireloc.ios.tests`）、表示名は `iReloc` です。

### 4. GitHub Actions 自動ビルド＆リリース

- **CI 検証（[`.github/workflows/ci.yml`](./.github/workflows/ci.yml)）**：**Apple 署名証明書や GitHub Secrets 一切不要**で `macos-15-intel` 上にて毎回スクリプト検証、多言語ファイル検証、プロジェクト生成、`iRelocTests` 実行、および arm64 Release ビルド＆シール検証を行います。
- **リリースビルド（[`.github/workflows/release.yml`](./.github/workflows/release.yml)）**：同じく `CODE_SIGNING_ALLOWED=NO` で未署名 IPA を生成するため **Apple `.p12` 証明書は不要**です。リポジトリの **Settings → Secrets and variables → Actions** に次の 2 つの MFi-v3 Secrets のみ登録してください：
  - `MFI_CERTIFICATE_P7B_B64`：`certificate.p7b` の Base64 文字列
  - `MFI_IDENTITY_PK8_B64`：`identity.pk8` の Base64 文字列
  手動実行時に`draft_tag`（例：`v1.0.0`）を指定すると、書き込み権限を持つ人だけが取得できるリリースの下書きに IPA と SHA-256 ファイルを添付します。ブランチ上で空欄にすると、閲覧権限を持つ人が取得できる Actions 成果物になります。テスト用の `allow_without_mfi` は認証情報がない場合に使用できます。`v*` タグをプッシュするとリリースが公開されます。

---

## よくある質問（FAQ）

<details>
<summary><strong>1. 開始または停止しても、システムの位置情報がすぐに切り替わらない／元に戻らない？</strong></summary>

ホームの状態表示は `CoreLocation` の最新の測位結果に基づきます。開始後はアクセサリ由来の測位結果が目標位置に合っているかを確認します。停止後は仮想アクセサリを解放し、端末から新しい測位結果が届くのを待ちます。それまでは地図に以前の位置が表示されることがあります。
</details>

<details>
<summary><strong>2. プロトコルログでハンドシェイク／ACK 成功と出ているのに、地図の位置が変わらない？</strong></summary>

iAP2 ハンドシェイクと NMEA ACK はデータがローカル仮想アクセサリへ送信されたことのみを示し、`locationd` がその座標を採用した保証ではありません。ホーム状態および **「診断」** タブの `CoreLocation` 実測値と `isProducedByAccessory` フラグを確認し、必要に応じて位置情報サービスの更新を行ってください。
</details>

<details>
<summary><strong>3. デフォルトの Apple マップで中国本土が「高徳地図（Amap）」表示になるのはなぜ？</strong></summary>

中国本土の測絵規制により、iOS ネイティブの `MapKit` は中国本土環境で自動的に Amap ベースマップを使用します。Amap 表記のない国際 WGS-84 地図を使いたい場合は、地図右側のレイヤーボタンまたは **「設定」** から **世界地図（Esri）/ OpenStreetMap / 衛星写真** に切り替えてください（すべて API キー不要）。
</details>

<details>
<summary><strong>4. ルートシミュレーションが動き出さない、途中で止まる、または元の位置に戻される？</strong></summary>

1. **始点のロック待ち**。現在のサブスクリプションと目標に対応する ACK に加え、始点から 25 m 未満で品質条件を満たす、アクセサリ由来の新しい測位結果が必要です。
2. **移動中のロック喪失**。目標からのずれが続いたり、測位品質が低下したり、更新が途切れたりすると、iReloc は位置を再確認できるまで移動を一時停止することがあります。一度の変動で必ず停止するわけではありません。
</details>

<details>
<summary><strong>5. 遠距離（都市間・海外）の位置が、更新しても反映されない？</strong></summary>

PiP のカウントダウンは更新手順の目安です。終了後も、新しい測位結果を待っている場合があります。目標が遠距離の場合や距離が不明の場合、iReloc は条件を満たす測位結果を連続して 2 回受け取ってから位置を確定します。ログの `awaiting_stability` は、測位結果の安定を待っている状態を示します。
</details>

<details>
<summary><strong>6. バックグラウンドで無期限に動き続けられない（しばらくすると切れる）のはなぜ？</strong></summary>

iReloc の仮想アクセサリ通信路はアプリプロセス内で動作するため、非脱獄 iOS のバックグラウンド制御を受け、脱獄デーモンのように永久常駐はできません：

1. **メモリ回収（Jetsam）**：カメラ、大型ゲーム、動画編集など高メモリ消費アプリを前面で使うと、iOS がバックグラウンドの iReloc を終了させることがあり、その時点で仮想アクセサリが切断され実 GPS へ戻ります。
2. **位置情報権限とスリープ制御**：権限が **「常に」** でない場合や、**低電力モード**・長時間の画面ロックによるディープスリープ時は、RunningBoard / CoreLocation がバックグラウンド実行を停止することがあります。

**安定稼働を延ばすコツ**：

- iOS 設定で iReloc の位置情報権限を **「常に」**、**「正確な位置情報」** をオンにする；
- **低電力モード**をオフにし、メモリ消費の大きいアプリへの切替を控える；
- 設定で **「微小ゆらぎ（±0.6m GPSドリフト）」** をオンにし、NMEA 送信間隔を **2.0〜3.0 秒** 程度に広げて CPU ウェイクアップと消費電力を抑える；
- もしシステムに終了されてしまった場合は、iReloc を再度開いてホームの **「再開」** をタップすれば直前の位置をワンタップで復帰できます。
</details>

<details>
<summary><strong>7. 位置が引き戻されたとき、ログの <code>quality_degraded</code> と <code>is_frozen</code> は何を示しますか？</strong></summary>

アクセサリ由来の位置がほとんど動かず、垂直方向の推定誤差が連続して増えると、iReloc は `is_frozen=true` と判定し、理由として `quality_degraded` を記録することがあります。旧版では、`accessory_lock_lost` イベントにこの現象を `dead_reckoning_screening_block` と記録していました。

- `is_accessory` と `is_simulated` はシステムが報告する測位元のフラグです。値がない場合、その情報は不明です。
- `accuracy_m` と `vert_acc_m` は水平方向と垂直方向の推定誤差です。`fix_age_s` は測位時刻からの経過秒数、`distance_m` は測位位置と現在の目標との距離です。
- `target_range` は最後に確認できた端末の位置と目標との距離区分です。iReloc は位置の確認時に **15 km** を超える距離を `far` として扱います。この区分から iOS 内部の判定基準は分かりません。
- `authorization_changed` はアプリの位置情報の権限変更を記録します。`location_batch_device_observed` は、まとめて届いた測位結果の途中に新しい端末由来の位置があり、最後の結果からは分からなかったことを示します。この記録だけでは測位元の切り替わりは確認できません。

`network` が示すのはアプリが利用できる通信経路です。これらの記録から、特定のネットワークサービスへの接続の有無や、引き戻しの原因となった iOS 内部の仕組みは特定できません。
</details>

<details>
<summary><strong>8. IPA の署名・インポート時に破損や Bundle ID 不一致（<code>does not match "iReloc.i"</code> など）のエラーが出る？</strong></summary>

一部の iOS バージョンでは、**iOS 版 Safari** から GitHub Releases の `.ipa` を直接ダウンロードすると確率的にファイルが破損・途中切れすることがあり、AltStore / SideStore / LiveContainer 等の署名ツールでエラーになります。

- **対処法**：iOS Safari での直接ダウンロードを避け、**Chrome・PC ブラウザ・専用ダウンローダー** などで再取得し、ファイルサイズが正常であることを確認してから署名・インストールしてください。
</details>

<details>
<summary><strong>9. 「ワンタップ更新」が「位置情報サービス」ではなく設定トップ画面に飛ぶのはなぜ？自動オン／オフはできない？</strong></summary>

- **自動オン／オフ不可**：非脱獄 iOS のサンドボックス仕様上、サードパーティアプリからシステムの「位置情報サービス」スイッチを自動操作することは禁止されています。
- **サブ画面への直接遷移制限**：iOS 18 以降ではアプリから `App-Prefs:` / `prefs:` による設定サブメニューへの直接ジャンプが制限されており、設定アプリ本体しか開けません。
- **ワンステップ遷移の方法**：iReloc 内蔵の **Apple ショートカット**（または「設定 → ショートカット」から `prefs:root=Privacy&path=LOCATION` をコピー）を使い、ショートカットアプリの「URL を開く」アクションと組み合わせることで「プライバシーとセキュリティ → 位置情報サービス」へ直接ジャンプできます。
</details>

<details>
<summary><strong>10. MFi-v3 認証情報はどこで入手できますか？最新版にペアリング画面がないのはなぜ？モバイルデータでも使えますか？</strong></summary>

- **一般ユーザーは準備不要**：GitHub Releases に署名してすぐ使えるコンパイル済み未署名 IPA を公開しています。MFi-v3 認証情報（`certificate.p7b` / `identity.pk8`）が別途必要なのはソースから自前ビルドする場合のみです（開発者は Apple へ申請可能）。
- **v1.0.3 以降ペアリング・VPN 不要**：オンデバイス仮想アクセサリ方式へ刷新されたため、下部タブは「位置情報 / 設定 / 診断」の3つのみとなり、**ペアリングファイル（`.plist` / `.rppairing`）・PC・LocalDevVPN・ループバック設定は一切不要**です。
- **4G/5G 単体対応**：Wi-Fi なしのモバイルデータ通信環境でもそのまま動作します。
</details>

<details>
<summary><strong>11. 画面上部の青い位置情報バー／Dynamic Island 表示を消す方法は？設定に「Appのバックグラウンド更新」がないのはなぜ？</strong></summary>

- **Dynamic Island／青バーの非表示**：先に iOS の **「設定 → プライバシーとセキュリティ → 位置情報サービス → iReloc」** で権限を **「常に」** に変更してから、iReloc 内の **「設定 → Dynamic Island 位置表示」** をオフにしてください（「このAppの使用中」のままだと iOS の仕様で青バーを消せません）。
- **「Appのバックグラウンド更新」がないのは正常**：iReloc はネイティブの **バックグラウンド位置情報モード（`UIBackgroundModes: location`）** で動作するため Background App Refresh を使用しません。位置情報権限を **「常に」** にするだけで十分です。
</details>

<details>
<summary><strong>12. LiveContainer 環境や「iReloc に共有」から GPX / JSON バックアップをインポートしても反応がない？</strong></summary>

- 最新版では SwiftUI `.fileImporter` をネイティブ UIKit `UIDocumentPickerViewController`（コピーモード）へ全面置換し、`LSSupportsOpeningDocumentsInPlace = false` にして `.gpx` / `.xml` / `.json` を登録、さらに拡張子とファイル先頭内容による自動判別に対応しました。アプリ内選択でも、「ファイル」・WeChat・AirDrop からの共有でも自動的にサンドボックスへコピーしてインポートし、GPX はそのまま地図タブへ切り替わります。
- 旧バージョンや LiveContainer でファイルがグレーアウトしたり無反応だった場合は最新版 IPA へ更新してください。また、新しい GPX ルートを読み込む前に実行中のルートセッションを停止してください。
</details>

<details>
<summary><strong>13. iOS 15 や脱獄／TrollStore 端末には対応していますか？</strong></summary>

iReloc の最低要件は **iOS / iPadOS 16.0+** です。必要なシステム API や SwiftUI / AppIntents 機能が存在しないため iOS 15 には対応していません（iOS 15 脱獄・TrollStore 環境では専用のシステムレベル位置偽装ツールをご利用ください）。
</details>

<details>
<summary><strong>14. 一部の特定アプリで使えない場合や、起票した Issue が未対応のままクローズされるのはなぜ？</strong></summary>

iReloc は外部アクセサリ位置情報プロトコル研究・開発デバッグ・通常のテスト用途専用です。**打刻用途や不正検知／規約チェックの回避、その他関連規定や対象サービスの利用規約に反する用途への個別対応・サポートは一切行っておらず、関連する質問や Issue は未対応のままクローズします。** 通常のご利用に関する不明点は、まず本 README および上記のよくある質問をご確認ください。
</details>

---

## 免責事項とライセンス

> **免責事項**：本プロジェクトは、外部アクセサリ位置情報通信プロトコルの研究、アプリ開発のデバッグおよび自動テストのみを目的としています。利用者は居住地域の法令および対象サービスの利用規約を厳守するものとし、本ソフトウェアの不正利用によって生じた一切の結果について利用者が全責任を負います。

本プロジェクトは **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)** に基づき公開されています。全文は [LICENSE](./LICENSE) を参照してください。本プロジェクトの改変版を配布またはネットワークサービスとして提供する場合は、同一の AGPL-3.0 ライセンスの下で対応する完全なソースコードを公開する必要があります。
