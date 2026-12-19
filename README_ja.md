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
- **MFi-v3 認証情報**を暗号化して IPA に埋め込みます。アプリはその情報を利用できるため、認証情報入りの IPA の共有は許可された人に限ってください。
- **AI を活用した UI / UX の全面最適化**：AI を活用してすべての画面の UI と操作体験を全面的に見直し、より見やすく使いやすいインターフェースに仕上げました。
- **位置の確認とバックグラウンド動作**では、目標変更、再接続、権限の確認を改善しました。測位結果とアクセサリの通信状況を個別に確認できます。
- **全言語の文言改善**：6 言語すべての案内文言をより分かりやすく改善し、PiP ガイドに設定画面のパス案内を追加しました。
- **グローバル多ソース検索＆地図共有リンク解析**：「グローバル / 周辺」検索スコープを追加し、Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim` の 4 ソースを並列統合。日英/中英混在や番地付き単独通り名（`85 Westcombe Ave`、`307 Towne Avenue South` など）の正規化および通りレベルフォールバックに対応。Google Maps / `maps.app.goo.gl`、Apple マップ、OpenStreetMap、高徳地図、百度地図、`geo:` リンクの貼り付け解析もサポート。
- **更新確認**は手動です。設定から操作したときに GitHub Releases を確認します。起動時に更新の確認や強制は行いません。
- **構成とテストを改善**し、高頻度 SwiftUI 状態（`AppChromeState`、`ProtocolLogStore`）およびバックグラウンド GPX/バックアップ解析（XXE 対策済み）を分離。`iRelocTests` ユニットテスト群と Apple 署名証明書が不要な GitHub Actions CI / Release ワークフローを整備しました。
- **2026-12-18 · v1.0.1**　ピンモードでは、測位結果を 5 つの状態で示し、接続や確認の進み具合を別に表示します。[状態遷移図とログの例（中国語）](docs/location-status.md)では、更新の途絶と実際の逸脱の見分け方を説明しています。

---

## 概要

**iReloc** は iPhone と iPad で動作する位置情報シミュレーターです。`CoreAccessories` を使って端末内に仮想アクセサリ接続と iAP2 エンドポイントを作成します。リンク同期と MFi-v3 認証の後に NMEA-0183（`$GPGGA` / `$GPRMC`）を送信し、`CoreLocation` からアプリに届く測位結果を確認します。

端末内の通信には物理アクセサリ、PC、ペアリングファイル、VPN、プロキシ、Wi-Fi は不要です。モバイル通信の環境でも使えます。位置情報の更新状況は最新の測位結果で確認してください。

**通信とプライバシー**

地図、検索、住所や標高の取得時に通信することがあります。起動時にも目標地点の住所を検索します。システムによる検索が失敗した場合、代替サービスの Nominatim や BigDataCloud に目標座標が送られることがあります。

<p align="center">
  <img src="docs/home_en.jpg" alt="iReloc ホーム画面" width="300" />
</p>

---

## 主な機能

| モジュール | 機能詳細 |
| :--- | :--- |
| **固定位置シミュレーション** | 地図タップ選択、**グローバル / 周辺**の 4 ソース並列検索（Apple `MKLocalSearch` + `CLGeocoder` + Komoot `Photon` + OSM `Nominatim`、混在表記・単独通り名正規化対応）、Google Maps / `maps.app.goo.gl` / Apple マップ / OSM / 高徳 / 百度 / `geo:` 共有リンクからの座標直接抽出、WGS-84 / GCJ-02 座標・標高の手動入力、実際の地形標高の自動取得、多段逆ジオコーディング、端末の最後の既知位置からの距離計測および 15 km 超の遠距離警告、実行中のターゲット位置ホット更新 |
| **ルートシミュレーション** | **道路ルート作成**（複数経由地の道路スナップ、長押しドラッグで微調整）、**手描きルート**（1本指でトラック／公園周回を描画し始点付近で自動ループ閉合）、**GPX インポート／エクスポート**（GPX 1.0/1.1）に対応。**途中地点からの開始**（スライダーで任意位置から出発）、歩行／ランニング／自転車／車の4プリセット、リアルタイム速度調整と **ペース（min/km）表示**、自然なペース変動とカーブ減速、任意の **信号待ち／小休止シミュレーション**、単発／往復／ループおよび **目標距離・目標周回数での自動停止** を搭載 |
| **仮想ジョイスティック** | 独立した **360° フローティング仮想ジョイスティック** による自由移動モード。リアルタイムの方向操作、4段階クイック速度と自由変速、**方位ロック自動クルーズ**に対応 |
| **マルチマップ・座標補正** | デフォルトはネイティブ **Apple マップ（MapKit）** で、中国本土ポリゴンによる高精度 GCJ-02 ↔ WGS-84 双方向補正を内蔵（香港・マカオ・台湾および海外はオフセットゼロ）。さらに API キー不要の純粋 WGS-84 タイル地図（**Esri 世界地図 / OpenStreetMap / 衛星写真**）を内蔵。±0.6 m の自然な微小ゆらぎ、Dynamic Island／ステータスバー表示のオン／オフ切替に対応 |
| **端末内の接続と更新** | 購読が停止すると、直近の測位結果に応じて再接続を判断します。任意の PiP 更新ガイドは自動で 7 秒または 18 秒、手動で 7・15・30 秒を選択できます。プロキシルールは任意です。 |
| **バックグラウンド測位** | ネイティブのバックグラウンド測位、イベント駆動処理、単調時計を利用し、更新の中断時には復旧を試みます。継続使用には電力を消費します。 |
| **ショートカット・自動化** | 4つのネイティブ **Apple ショートカット（App Intents）**：**仮想位置情報を開始**、**保存済みルートを開始**、**座標を指定して位置を開始**（WGS-84 / GCJ-02 対応）、**仮想位置情報を停止**（いずれも PiP ガイド表示のオン／オフ対応）。`ireloc://start`、`ireloc://route`、`ireloc://favorite`、`ireloc://stop` URL スキームにも対応 |
| **データ管理・診断** | お気に入りの **グループタグ・キーワード検索・完全編集（座標／標高／メモ）**、お気に入り＋ルート一括の **JSON バックアップ／移行および重複排除マージインポート**、6言語切替（日・英・簡体中・繁体中・韓・アラビア語 RTL 完全対応）、設定画面の **手動 GitHub Releases 更新チェック**（強制更新なし）、リアルタイム `CoreLocation` 診断パネルとプロトコルログを内蔵 |

---

## 他の位置情報ツールとの違い

代表的な方式を比較します。他のツールの要件や互換性は、使用するバージョンのドキュメントをご確認ください。

| 比較項目 | iReloc（仮想アクセサリ） | ネットワーク位置情報の書き換え | 開発者向けシミュレーション |
| :--- | :--- | :--- | :--- |
| 仕組み | 端末内のアクセサリ経由で位置情報を送信 | ネットワーク層で位置情報を処理 | 開発環境から位置情報を供給 |
| 必要なもの | 署名済みアプリと有効な MFi-v3 認証情報。VPN は不要 | ネットワークツールとシステム設定に依存 | 開発ツールと端末設定に依存 |
| 確認箇所 | 通信、位置情報の購読、最新の測位結果 | ネットワークツールの状態 | 開発セッションと端末の接続 |

システムは測位結果ごとに `isProducedByAccessory` と `isSimulatedBySoftware` を報告します。値がない場合は不明として扱います。

---

## 対応環境

| デバイス / OS | 対応状況 | 備考 |
| :--- | :---: | :--- |
| **iPhone · iOS 16.0+** | 最低動作要件 | ご利用の機種、OS、ビルドで動作をご確認ください。 |
| **iPad · iPadOS 16.0+** | 最低動作要件 | Wi-Fi モデルとセルラーモデルはそれぞれ確認が必要です。 |

> オンデバイス仮想アクセサリ通信路のシステム認証を通過するには、有効な **MFi-v3** 認証情報が必要です。

---

## 使い方

1. iReloc を開き、**「ピン」** モードで地図タップ・グローバル／周辺検索（混在住所や通り名のみにも対応）・地図共有リンク（`maps.app.goo.gl` / Apple マップ / 高徳 / 百度など）の貼り付け・WGS-84 座標の手動入力（地形標高は自動取得・手動変更可）で地点を選び、**「位置情報を開始」** をタップします。
2. 地図左上のステータスをタップし、**「テレメトリとログ」** で最新の測位時刻、座標、測位元、精度をご確認ください。
3. ピンモードの状態と、その下の説明をご確認ください。**「位置を確認済み ✓」** は、システムから iReloc に届いた直近のアクセサリ由来の位置が目標の条件を満たしたことを示します。他のアプリでの結果は個別に確認してください。
4. 終了時は **「停止して復元」** をタップし、端末から新しい測位結果が届くのを待ちます。

> 地図のマーカーは目標やシミュレーションの進行状況を示します。ハンドシェイクや ACK は通信の記録です。新しい測位結果がなければ現在位置は不明です。
>
> **[遠距離戻し防止プロキシルール](#遠距離戻し防止プロキシルール)** は任意の設定です。位置の安定を保証するものではありません。

### ピンモードの状態の見方

まず、**目標までの距離と最終更新からの経過時間**を確認します。確認後、待機時間を過ぎても新しい測位結果が届かない場合は再確認に移ります。目標から明らかに離れた新しい測位結果が続くと、逸脱が表示されます。

| 状態 | 対応 |
| --- | --- |
| 確認待ち | 接続中、購読待ち、または「次の測位を待機中 · 1/2」の間は、そのままお待ちください。 |
| 位置を確認済み ✓ | 水平位置は条件を満たしています。垂直精度の警告だけなら更新操作は不要です。 |
| 位置を再確認中 | 測位時刻、測位元、誤差を確認します。購読停止後も信頼できる一致が続く間は、測位の自動再起動や再接続を見合わせます。時間切れになったら表示に従って再試行や手動更新ができます。 |
| 目標から逸脱 | 連続した測位結果を確認します。セッション開始前の有効な端末位置にも近い場合に限り、元の位置に戻った可能性を示します。 |
| 位置情報サービス異常 | 位置情報の権限と「正確な位置情報」を確認し、次に購読状態を確認します。 |

「この位置に更新」をタップすると、新しい目標の測位回数を最初から数えます。「正確な位置情報」を再びオンにした場合も新しい測位結果が必要です。**「停止して復元」** でセッションを終了した後、端末本来の位置を別途確認します。

[状態遷移図、確認に必要な測位回数、復旧例（中国語）](docs/location-status.md)

---

## 遠距離戻し防止プロキシルール

任意のルールは設定から確認・書き出しできます。通信経路の変化だけではルールの適用を確認できません。他のサービスにも影響する可能性があります。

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

## ショートカット

iReloc は 4 つのネイティブ **Apple ショートカット（App Intents）** を提供し、すべて「PiP 更新ガイドの表示」切替と `ireloc://` URL スキームに対応しています：

| アクション名 | 機能説明 |
| :--- | :--- |
| **仮想位置情報を開始** | お気に入りや事前に指定した地点で開始します。任意で更新ガイドを表示し、設定を開くよう要求できます。 |
| **保存済みルートを開始** | 保存済みのルートを直接読み込んで移動シミュレーションを開始（PiP ガイドと設定遷移は任意） |
| **座標を指定して位置を開始** | 任意の緯度・経度（WGS-84 / GCJ-02 対応）と標高を直接渡して仮想 GPS を開始。NFC タグやオートメーション連携に最適 |
| **仮想位置情報を停止** | アクセサリを切断して端末からの新しい測位結果を待ちます。任意で復元ガイドを表示し、設定を開くよう要求できます。 |

> 必要に応じて位置情報の権限を許可してください。アプリの切り替えや画面ロック後も新しい測位結果が届くかご確認ください。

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
│   ├── Core/           # Confirmation、Diagnostics、Localization、Location、Protocol、Services、Session、Simulation、State、Storage
│   ├── Features/       # Diagnostics、Map、Places、RefreshGuide、Search、Settings
│   ├── DesignSystem/   # テーマおよび共通 UI コンポーネント
│   └── Resources/      # 6 言語ローカライズ、アセット、ローカル MFi/ 認証ファイル（gitignore 済み）
├── Packages/GeoKit/    # 座標、測地系変換、ルート計算（ローカル Swift Package）
├── iRelocTests/        # XCTest ユニットテスト（座標変換、検索／リンク解析、GPX／バックアップ、軌跡／NMEA、更新確認）
├── scripts/            # MFi／ブランド難読化埋め込み、Mach-O __TEXT シール、ローカル IPA パッケージスクリプト
└── .github/workflows/  # ci.yml（署名不要のビルド＆テスト）と release.yml（IPA 生成・リリース公開）
```

### 1. MFi-v3 認証情報の準備

- Debug ビルドとシミュレータのテストは両方のファイルがなくても実行できます。通常の Release ビルドには両方必要です。認証情報なしでテストする場合は `xcodebuild` に `IRELOC_ALLOW_MISSING_MFI=YES` を渡すか、`IRELOC_ALLOW_MISSING_MFI=YES ./scripts/build_release.sh` を実行します。既存の認証情報は除外されません。片方だけある場合はビルドに失敗します。
- 実機でのシミュレーションには有効な MFi-v3 認証情報が必要です。以下のファイルはローカルで管理し、コミットしないでください。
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

通常は両方の MFi ファイルが必要です。同梱スクリプトが `build/iReloc-v<VERSION>.ipa` と SHA-256 チェックサムファイルを生成します。

```bash
./scripts/build_release.sh
```

Xcode でご自身の署名を設定して直接インストールするか、生成された `build/iReloc-v<VERSION>.ipa` を AltStore / SideStore / Sideloadly / TrollStore 等で署名してインストールしてください。Bundle ID は `com.ireloc.ios`（テストターゲットは `com.ireloc.ios.tests`）、表示名は `iReloc` です。

### 4. GitHub Actions 自動ビルド＆リリース

- [CI 検証](./.github/workflows/ci.yml) は既定で `macos-15-intel` を使用し、スクリプトと翻訳の検証、プロジェクト生成、`iRelocTests`、arm64 Release ビルドと整合性の検証を行います。Apple 署名証明書やリポジトリのシークレットは不要です。main または master へのプッシュとプルリクエストで `README*.md`、`docs/**`、`LICENSE` のみを変更した場合は実行されません。
- **リリースビルド（[`.github/workflows/release.yml`](./.github/workflows/release.yml)）**：同じく `CODE_SIGNING_ALLOWED=NO` で未署名 IPA を生成するため **Apple `.p12` 証明書は不要**です。リポジトリの **Settings → Secrets and variables → Actions** に次の 2 つの MFi-v3 Secrets のみ登録してください：
  - `MFI_CERTIFICATE_P7B_B64`：`certificate.p7b` の Base64 文字列
  - `MFI_IDENTITY_PK8_B64`：`identity.pk8` の Base64 文字列
  - 非公開で配布する場合は手動実行時に `draft_tag`（例 `v1.0.1`）を指定します。IPA と SHA-256 ファイルは書き込み権限を持つ人だけが取得できるリリースの下書きに添付されます。既存タグの参照先は変わりません。同名の下書きやリリースがある場合は停止します。
  - 認証情報なしでテストするには、手動でブランチを選択し、`draft_tag` を空欄にして `allow_without_mfi` をオンにします。シークレットが両方登録済みでもデコードを省略します。片方だけ登録されている場合は失敗します。このテスト用 IPA では MFi による測位を開始できません。
  - **公開リポジトリ**では `v*` タグをプッシュしても IPA のビルドはスキップされます。テスト済みのコミットでリリースノートとソースコードを別途公開してください。`draft_tag` を空欄にする場合、`allow_without_mfi` が必須です。Actions の成果物は閲覧者がダウンロードできます。MFi 入りの IPA は許可された人だけに渡し、下書きの公開前に IPA とチェックサムを削除してください。

---

## よくある質問（FAQ）

<details>
<summary><strong>1. 開始または停止しても、システムの位置情報がすぐに切り替わらない／元に戻らない？</strong></summary>

開始直後は端末側の位置が届くことがあります。停止時は `session_stop_requested` が停止要求、`session_ended` がセッション終了を示します。`real_location_recovery_started` で端末位置の確認を開始し、条件を満たす新しい測位結果が届くと `real_location_restored` を記録します。`real_location_recovery_ended` がある場合は `recovery_result` を確認してください。`location_stopped` は購読の停止だけを示します。
</details>

<details>
<summary><strong>2. プロトコルログでハンドシェイク／ACK 成功と出ているのに、地図の位置が変わらない？</strong></summary>

ハンドシェイクと ACK は通信状況を示します。ピンモードでの確認には、条件を満たす測位結果も必要です。「テレメトリとログ」で測位元、時刻、水平精度、目標までの距離を確認します。処理待ちの間に ACK が増えると、受信時の `ack_count` に加えて処理時の `ack_count_at_processing` も記録されます。`has_ack` は処理時点の購読について判定します。
</details>

<details>
<summary><strong>3. デフォルトの Apple マップで中国本土が「高徳地図（Amap）」表示になるのはなぜ？</strong></summary>

中国本土では Apple マップに高徳地図の地図やクレジットが表示されることがあります。レイヤーボタンや設定で世界の道路地図、OpenStreetMap、衛星地図に切り替えられます。表示がずれているときは座標系と補正設定を確認してください。地図を切り替えても測位元は確認できません。
</details>

<details>
<summary><strong>4. ルートシミュレーションが動き出さない、途中で止まる、または元の位置に戻される？</strong></summary>

1. **始点での確認待ち**では、現在の購読と目標に対する ACK に加え、始点から 25 m 未満で品質条件を満たす新しい外部 GPS の測位結果が必要です。遠距離や距離不明の場合は連続 2 回の確認が必要です。
2. **途中で止まった場合**は、まず手動で一時停止していないか確認してください。許容距離はモードや速度によって変化します。目標からのずれ、精度低下、更新の中断により、位置の再確認まで動きが止まることがあります。
</details>

<details>
<summary><strong>5. 遠距離（都市間・海外）の位置が、更新しても反映されない？</strong></summary>

PiP のカウントダウンは操作の目安です。自動では通常 7 秒、遠距離では 18 秒です。7・15・30 秒からも選べます。同じガイドで失敗後に再試行すると 25 秒以上に延びる場合があります。ガイドを開き直すと再試行回数がリセットされます。

カウントダウン後も新しい測位結果を待ちます。端末の最後の既知位置から目標までの距離が 15 km を超える場合や距離が不明な場合、初回確認には条件を満たす結果が 2 回必要です。同じ目標を確認済みで短時間の中断や再接続のみなら、通常は 1 回で復帰します。厳密な再確認では近距離でも 2 回必要です。

`awaiting_stability` は 2 回目の測位待ち、`awaiting_dwell` は安定性の確認中です。測位間隔が 15 秒でも、各結果が新しく、2 回目が判定期限内に届けば確認できます。`1/2` と表示されたら次の測位をお待ちください。
</details>

<details>
<summary><strong>6. バックグラウンドで無期限に動き続けられない（しばらくすると切れる）のはなぜ？</strong></summary>

仮想アクセサリの通信路はアプリ内で動作します。iOS がバックグラウンドのアプリを中断、終了することがあります。更新の空白だけではアプリが終了したかどうかは判断できません。

- 同じセッションの `app_background` と `app_foreground` を比較し、バックグラウンドの滞在時間、送信、ACK、測位通知の回数と最大間隔を確認します。低電力モードや画面ロックの状態も記録し、位置情報の権限と「正確な位置情報」を確認してください。
- NMEA の送信間隔とシステムの測位間隔は異なることがあります。ルートやジョイスティックでは動きに応じて送信間隔が変わります。微小ゆらぎは出力に影響します。消費電力への効果は実測が必要です。
- アプリを開き直し「再開」が表示された場合は、再開後に新しい測位結果を確認してください。
</details>

<details>
<summary><strong>7. 再確認が必要と表示されました。目標から離れたかどうかはどう確認しますか？</strong></summary>

`session_id` と `target_revision` が同じ記録を選び、`window_revision` の変化を確認します。「主なイベント」には確認状態の変化、継続的な逸脱の始まり、元の位置に戻った疑いが表示されます。個々の測位やバックグラウンドへの移行は「診断」で確認できます。検索対象は選択中のカテゴリです。`FFFA` や `acknowledged` は「すべて」で検索してください。「すべてのログをコピー」では、座標などを伏せて保存中の全記録をコピーします。

- **状態の見方**　`display_state` には画面の見出しに対応する詳しい判定が入ります。`state=degraded` の間は、新しい測位を待ちながら内部ロックを一時的に保持するため、`confirmed=false` と `has_lock=true` が同時に記録されることがあります。
- **更新の途絶**　`callback_timeout` は更新の遅れ、`fix_timeout` は更新が届いても新しい有効な測位結果が得られない状態です。`ignored_*`、`last_callback_s`、`last_accepted_s`、`last_match_s` を比較します。
- **精度**　`low_accuracy` は水平精度の不足を示します。ピンモードでは `is_frozen=true` や `vertical_risk=true` は垂直精度の警告です。水平位置は引き続き確認できます。
- **逸脱**　確認済みの目標について、連続した測位結果の `distance_m`、`accuracy_m`、`is_accessory`、`is_simulated` を確認します。`accessory_lock_lost`、`recovery_timeout`、`refresh_required` のいずれも単独では元の位置に戻ったことを示しません。
- **次の操作**　`location_observation_advisory` が出たら経過を見ます。`refresh_required` の後に条件を満たす新しい測位結果が届いていないか確認してください。候補が届くと案内を保留し、確認が完了すると解除します。

`network` と `network_at_processing` は受信時と処理時の通信経路です。切り替え時刻や `other` だけでは、プロキシルールの適用やモバイル通信が逸脱の原因かどうかは判定できません。

[項目の説明と例（中国語）](docs/location-status.md#怎样从日志还原一次变化)は現在のソースコードに対応しています。古いビルドには一部の項目がないため、`session_started` の `build` を確認してください。
</details>

<details>
<summary><strong>8. IPA の署名・インポート時に破損や Bundle ID 不一致（<code>does not match "iReloc.i"</code> など）のエラーが出る？</strong></summary>

再署名の前に、元の IPA と同じビルドの SHA-256 チェックサムを照合し、アーカイブが開けることを確認してください。検証に失敗した場合は信頼できる配布元から再取得してください。

一致した場合はバージョン、ビルド番号、対象の Bundle ID、署名設定、端末環境を確認します。再署名するとファイルのハッシュが変わる場合があります。
</details>

<details>
<summary><strong>9. 「ワンタップ更新」が「位置情報サービス」ではなく設定トップ画面に飛ぶのはなぜ？自動オン／オフはできない？</strong></summary>

アプリやショートカットは設定を開くよう要求できます。`settings_url_opened` は要求が受理されたことを示し、実際の遷移先は環境によって異なります。設定のトップ画面が開いた場合は **「プライバシーとセキュリティ → 位置情報サービス」** に進んでください。

iReloc は位置情報サービスを自動で切り替えられません。システム全体の設定は他のアプリにも影響するため、先に iReloc の権限と測位結果をご確認ください。
</details>

<details>
<summary><strong>10. MFi-v3 認証情報はどこで入手できますか？最新版にペアリング画面がないのはなぜ？モバイルデータでも使えますか？</strong></summary>

- 実機の測位には有効な MFi-v3 認証情報が必要です。通常の CI ではインストール用 IPA は作成されません。認証情報入りの IPA は書き込み権限を持つ人だけが読める下書きで配布します。認証情報なしの IPA はビルドテスト用です。
- 端末内の通信路はモバイル通信でも使え、ペアリングファイル、プロキシ、Wi-Fi は不要です。画面下部でピン、ルート、ジョイスティックを切り替えます。右側の歯車から設定、左上のステータスからテレメトリとログを開きます。
- 同一バージョンに複数のビルドが存在する場合があります。設定のビルド番号と `session_started` の `build` を照合してください。
</details>

<details>
<summary><strong>11. 画面上部の青い位置情報バー／Dynamic Island 表示を消す方法は？設定に「Appのバックグラウンド更新」がないのはなぜ？</strong></summary>

設定でバックグラウンド測位のインジケータ表示を指定できます。「常に」許可した状態で非表示を選ぶと、バックグラウンドアクティビティの維持にも影響します。最終的な表示は iOS が決定します。

iReloc はバックグラウンド測位を利用します。「App のバックグラウンド更新」や「常に」の許可だけでは測位の継続は保証されません。
</details>

<details>
<summary><strong>12. LiveContainer 環境や「iReloc に共有」から GPX / JSON バックアップをインポートしても反応がない？</strong></summary>

- 他のアプリから共有した場合は読み込みの確認に応じてください。反応しないときは「ファイル」に保存し、アプリ内から選びます。GPX、GPX 形式の XML、iReloc の JSON バックアップに対応します。
- 複数点の GPX は実行中のセッションを停止してから読み込みます。単一点でもルートやジョイスティックのセッションは停止が必要です。JSON の統合では既存のお気に入りやルートが更新されることがあります。事前にバックアップを取ってください。
</details>

<details>
<summary><strong>13. iOS 15 や脱獄／TrollStore 端末には対応していますか？</strong></summary>

最低動作要件は **iOS / iPadOS 16.0** です。iOS 15 は対象外です。その他のインストール環境は個別の動作確認が必要です。
</details>

<details>
<summary><strong>14. 一部の特定アプリで使えない場合や、起票した Issue が未対応のままクローズされるのはなぜ？</strong></summary>

iReloc は外部アクセサリ位置情報プロトコル研究・開発デバッグ・通常のテスト用途専用です。**打刻用途や不正検知／規約チェックの回避、その他関連規定や対象サービスの利用規約に反する用途への個別対応・サポートは一切行っておらず、関連する質問や Issue は未対応のままクローズします。** 通常のご利用に関する不明点は、まず本 README および上記のよくある質問をご確認ください。

問題を報告する場合は OS、ビルド番号、モード、時間帯、手順、期待した結果と実際の結果を記載してください。ログは個人情報を取り除いてから共有し、IPA、認証情報、正確な座標、個人のルートは添付しないでください。
</details>

---

## 免責事項とライセンス

> **免責事項**：本プロジェクトは、外部アクセサリ位置情報通信プロトコルの研究、アプリ開発のデバッグおよび自動テストのみを目的としています。利用者は居住地域の法令および対象サービスの利用規約を厳守するものとし、本ソフトウェアの不正利用によって生じた一切の結果について利用者が全責任を負います。

本プロジェクトは **GNU Affero General Public License v3.0 (`AGPL-3.0-only`)** に基づき公開されています。全文は [LICENSE](./LICENSE) を参照してください。本プロジェクトの改変版を配布またはネットワークサービスとして提供する場合は、同一の AGPL-3.0 ライセンスの下で対応する完全なソースコードを公開する必要があります。
