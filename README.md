# StaffMatch Horizon — 次世代人材派遣マルチテナント SaaS フレームワーク

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)
[![Azure HorizonDB](https://img.shields.io/badge/Database-Azure%20HorizonDB%20(PG17%2B)-0078D4)](./docs/architecture/01-horizondb-and-scalability.html)
[![Formal Verification](https://img.shields.io/badge/Lean%204-Verified%20(0%20sorry)-10B981)](./formal/StaffMatchingSpec.lean)
[![Backend](https://img.shields.io/badge/Rust-Axum%20%7C%20Rayon%20%7C%20Wasm-DEA584)](./Cargo.toml)
[![Analytics](https://img.shields.io/badge/Microsoft%20Fabric-Fabric%20IQ%20%26%20Copilot-742774)](./docs/architecture/03-fabric-iq-and-bi.html)

**StaffMatch Horizon (`staff-matching-framework`)** は、人材派遣・紹介予定派遣業務システムをマルチテナント SaaS として Azure 上に構築・運用するための次世代リファレンスフレームワークです。  
先行実装（[`rioriost/staff-matching`](https://github.com/rioriost/staff-matching)）の知見と [`rioriost/edi-sample`](https://github.com/rioriost/edi-sample) における **Lean 4 定理証明支援系を用いた品質保証** を融合し、GA となった **Azure HorizonDB** を単なるデータストアではなく**アーキテクチャの核（Architectural Core）**として再設計・実装しています。

![StaffMatch Horizon — Azure Container Apps デプロイ後のオペレーター画面](./images/UI.webp)
*▲ 本フレームワークを Azure 上へデプロイし、Azure Container Apps のエンドポイント URL をブラウザで開くと表示されるメイン画面（左カラム：求人案件検索・一覧、中央カラム：5軸レーダー比較＆マッチング候補人材一覧、右カラム：ドアツードア通勤経路マップ・派遣先評価履歴・推薦/スカウト操作）*

---

## 1. フレームワークの概要とロールモデル

本フレームワークは、以下の 3 階層ロールとテナント内の厳格な職務分掌（Separation of Duties）を前提に設計されています。

| ロール階層 | 対象アクター | 本フレームワークにおける役割 |
| :--- | :--- | :--- |
| **① SaaS 事業者**<br>*(Control Plane)* | プラットフォーム運営企業・SRE | 本フレームワークを Azure 上へデプロイ・運用し、契約した人材派遣企業（テナント）の追加・削除（`Shared RLS` / `Deployment Stamps`）、共通マスタ配信、死活・セキュリティ監視を行う。テナントの個人情報（PII）復号鍵にはアクセス不可。 |
| **② 人材派遣企業**<br>*(Tenant Plane)* | 契約テナント企業<br>（管理者・コンプライアンス担当等） | SaaS 事業者と契約し、自社の求人案件・登録スタッフ・派遣契約・債権債務を管理する。テナント内ロール制御（RBAC）と暗号鍵（CMK）により個人情報を保護し、Wasm プラグイン等で自社独自の評価ルールを拡張可能。 |
| **③ オペレーター**<br>*(Workload Plane)* | 人材派遣企業のマッチング担当者 | 求人案件を検索・選択し、システムが提案する候補人材の多軸評価・通勤経路・職歴を確認して「推薦（採用）/ 条件調整 / 見送り」を判断する。各オペレーターの評価理由はそのオペレーター固有の重みベクトルへ即時フィードバック学習される。 |

---

## 2. 設計上の 8 大特徴

1. **Azure HorizonDB をアーキテクチャの核（Architectural Core）に据えた統合データ基盤**
   - `Microsoft.HorizonDb/clusters`（PostgreSQL 17 互換・最大 128 TB オートスケールストレージ・3 AZ 分散・サブミリ秒 Read Replica）を採用。
   - **5 つの論理スキーマ分離**（`saas_control`, `tenant_core`, `tenant_pii_vault`, `ai_staging`, `contract_finance`）により、トランザクション真実源と AI 推論・PII ボールトを単一エンジン内でガバナンス統制。
   - **`pg_diskann`**（スキル意味ベクトル検索）、**Apache AGE**（スキルの包含・代替知識グラフ）、**PostGIS**（公共交通機関 / 自動車のドアツードア通勤経路・時間計算）、**`pg_durable`**（紹介・スカウトの状態機械）、**`azure_ai`**（インデータベース Embedding / 推論）を統合し、外部キャッシュやベクタ DB の乱立によるデータドリフトを排除。
2. **Lean 4 定理証明支援系（`sorry = 0`）と 5 層品質保証ピラミッド**
   - テナント間非干渉（Non-Interference）、ロール別 PII 射影、労働基準法（第 32 条・第 36 条）・労働者派遣法（第 4 条禁止業務・第 35 条の 3 日雇派遣原則禁止・第 40 条の 2 抵触日・第 40 条の 9 離職後 1 年以内制限）、3 者間契約マージン整合性（`請求単価 ≥ 支払単価`）、学習重み境界（`500bp..=3000bp`）を **Lean 4（`formal/`）で形式証明**。
   - `lake exe oracle-gen` から生成したテストベクタを Rust 実装および SQL と突合する **Differential Testing** により、証明モデルと実行コードの乖離を防止。
3. **選択可能なテナント分離（Shared RLS / Deployment Stamps）と PII 大量窃取防止**
   - テナント契約ティアに応じ、共有クラスタ上の **`FORCE ROW LEVEL SECURITY`（Shared RLS）** と、HorizonDB・Azure Storage・Key Vault CMK を物理分離する **`Deployment Stamps`** をテナント単位で選択可能。
   - デモの連絡先開示では RBAC に加え、上限が適用される開示を **テナント・オペレーターごとに直近15分で20件** に制限します。**SHA-256 ハッシュチェーン**はテナントごとに独立し、監査一覧は呼び出し元のデモテナントの記録だけを返して検証します。開示枠と監査記録はデモプロセス内のみで保持し、外部への監査証跡の固定は行いません。本番 API は連絡先を開示しません。
   - デモは入力された自由記述の開示理由を保存せず、Microsoft Sentinel へ通知しません。管理画面の開示拒否件数は起動後のローカル監査記録の累計で、Sentinel の件数は未計測（`null`）です。
4. **オペレーター暗黙知のオンライン学習（Contextual Multiplicative Weights）**
   - オペレーターが候補提案に対して行う評価（推薦・条件調整・見送り）および理由軸（スキル・賃金・通勤・定着実績・シフト）を、オペレーター個人の重みベクトル $w_u \in [500\text{bp}, 3000\text{bp}]^5$（$\sum w_u = 10000\text{bp}$）へ即時反映し、次回のマッチング順位をパーソナライズ。
5. **Rust + 連結成分分解 × 最小費用流（MCMF）ソルバ**
   - 候補グラフ上で充足数を最大化し、同じ充足数では適合度の総和を最大化します。スタッフ容量は 1 です。デモの大規模入力では候補を絞り、`optimality_scope: retained_candidates_only` として全候補に対する最適性と区別します。本番 API は候補を黙って切り捨てず、計算上限を超える要求は `422` で拒否します。
6. **Microsoft Fabric / Fabric IQ 連携の設計と分析デモ**
   - OneLake Mirroring、DirectLake セマンティックモデル、Copilot の定着率分析の定義例を同梱しています。デモ API は固定の架空シナリオを返し、自由記述の分析や Fabric へのクエリは行いません。
   - オペレーター業務支援の `/api/v1/copilot/assist` も、選択した `mode` に対応する固定例を返すデモ専用 API です。ポータルは自由入力を送信せず、LLM 呼び出し・PII スクラブ・法令適合性の判定は行いません。
7. **Headless API 分離・マルチデバイス UI（デモモード ON/OFF 切替）・Wasm プラグイン拡張**
   - OpenAPI 3.1 準拠の Headless BFF（`/api/v1/*`）により、Web ポータルだけでなくタブレット・スマートフォン・テナント専用ネイティブアプリへの差し替えが容易。
   - Web UI 最上部に **「デモモード ON / OFF」トグル** を備え、アーキテクチャ解説付きのデモ表示（ON）と、実務オペレーターが必要とする情報だけに絞ったクリーンな業務画面（OFF）をワンクリックで切り替え可能。求人一覧・候補人材一覧ともに **10 / 20 / 50 件ページング** に対応。
   - デモでは、インポートを許可しない限定的な **WebAssembly（Wasm）インタープリター**で組み込みのスコア補正を実行し、燃料・メモリ宣言・補正幅に上限を適用します。
8. **日本の人材派遣業務に必要な初期マスタ・3 者間契約・債権債務モデルの標準同梱**
   - 都道府県・市区町村・主要駅（PostGIS 座標付）、職種分類（ISCO-08 / 厚生労働省編職業分類）、労基法・派遣法パラメータ、3 者間契約（労働者派遣基本契約・派遣法第 26 条個別契約 16 項目・第 34 条就業条件明示書）、タイムシート連動の売掛金（AR）/ 買掛金（AP）台帳スキーマと初期シードを標準同梱。

---

## 3. ドキュメント目次（Table of Contents）

本リポジトリには、背景調査・アーキテクチャ設計書（HTML 7 巻 + SVG 図版 9 枚）・マルチエージェント実装計画＆品質ゲート定義書（HTML 6 巻 + SVG 図版 5 枚）・契約定義・形式仕様が同梱されています。

### 3.1 背景・基礎技術ドキュメント (`docs/`)
- [`docs/2026_latest_db_capabilities.md`](./docs/2026_latest_db_capabilities.md) — Azure HorizonDB GA 機能とデータベースをアーキテクチャの核（Architectural Core）に据える設計原則（Eliminate / Consolidate / Retain / Govern）
- [`docs/人材派遣向け_全体最適マッチング基盤_実装案.md`](./docs/人材派遣向け_全体最適マッチング基盤_実装案.md) — 人材派遣向け全体最適マッチング基盤の数理モデル・アルゴリズム基礎案

### 3.2 アーキテクチャ設計書ポータル (`docs/architecture/`)
ブラウザで [`docs/architecture/index.html`](./docs/architecture/index.html) を開くことで、全 7 巻・図版 9 枚をインタラクティブに閲覧できます。

| 分冊 | ドキュメントリンク | 主な内容 | 関連図版 (SVG) |
| :--- | :--- | :--- | :--- |
| **統括編** | [`docs/architecture/index.html`](./docs/architecture/index.html) | ロール定義、要件 1〜10 の全体マッピング、システム全体俯瞰 | [`01-system-landscape.svg`](./docs/architecture/diagrams/01-system-landscape.svg) |
| **Vol. 01** | [`01-horizondb-and-scalability.html`](./docs/architecture/01-horizondb-and-scalability.html) | Azure HorizonDB 核設計、5 スキーマ構成、AI 公開ゲート、Rust 連結成分分解 × 並列 MCMF ソルバ | [`02-horizondb-core.svg`](./docs/architecture/diagrams/02-horizondb-core.svg) |
| **Vol. 02** | [`02-tenancy-security-and-lean4.html`](./docs/architecture/02-tenancy-security-and-lean4.html) | Lean 4 形式検証、Shared RLS vs Deployment Stamps 分離、テナント内 RBAC、Token Bucket PII 大量窃取防止 | [`03-tenancy-and-pii-security.svg`](./docs/architecture/diagrams/03-tenancy-and-pii-security.svg)<br>[`04-lean4-formal-verification.svg`](./docs/architecture/diagrams/04-lean4-formal-verification.svg) |
| **Vol. 03** | [`03-fabric-iq-and-bi.html`](./docs/architecture/03-fabric-iq-and-bi.html) | Microsoft Fabric OneLake Mirroring、DirectLake k-匿名性、Fabric IQ オントロジー、M365 Copilot 定着率差・原因分析 | [`05-fabric-iq-copilot.svg`](./docs/architecture/diagrams/05-fabric-iq-copilot.svg) |
| **Vol. 04** | [`04-operator-learning-and-ai-assist.html`](./docs/architecture/04-operator-learning-and-ai-assist.html) | オペレーター評価フィードバック学習数理モデル（Bounded MWU）、Fail-Open 型 AI アシスタント機能 | [`06-operator-feedback-loop.svg`](./docs/architecture/diagrams/06-operator-feedback-loop.svg) |
| **Vol. 05** | [`05-ui-ux-and-extensibility.html`](./docs/architecture/05-ui-ux-and-extensibility.html) | Headless API 契約、PC / タブレット / スマホ UI 設計、WASI 0.2 Wasm プラグイン拡張モデル | [`07-plugin-and-headless-ui.svg`](./docs/architecture/diagrams/07-plugin-and-headless-ui.svg) |
| **Vol. 06** | [`06-data-models-and-master-data.html`](./docs/architecture/06-data-models-and-master-data.html) | 業界共通初期データ（地理・駅・職種・労働法規・3 者間契約・債権債務）、4-Way PITR、Bicep / Deployment Stacks 運用 | [`08-data-model-erd.svg`](./docs/architecture/diagrams/08-data-model-erd.svg)<br>[`09-azd-bicep-and-saas-ops.svg`](./docs/architecture/diagrams/09-azd-bicep-and-saas-ops.svg) |

### 3.3 マルチエージェント実装プラン & 品質ゲート定義書 (`docs/implementation-plan/`)
ブラウザで [`docs/implementation-plan/index.html`](./docs/implementation-plan/index.html) を開くことで、全 6 巻・図版 5 枚を閲覧できます。

| 分冊 | ドキュメントリンク | 主な内容 | 関連図版 (SVG) |
| :--- | :--- | :--- | :--- |
| **統括編** | [`docs/implementation-plan/index.html`](./docs/implementation-plan/index.html) | 実装前レビュー結果、エージェント編成、Phase 0〜6 と Gate G0〜G6 の全体像 | [`01-multi-agent-topology.svg`](./docs/implementation-plan/diagrams/01-multi-agent-topology.svg) |
| **Plan Vol. 01** | [`01-architecture-review-and-delta.html`](./docs/implementation-plan/01-architecture-review-and-delta.html) | 実装前アーキテクチャレビューの 3 大ギャップ分析とモノレポディレクトリ構造 | — |
| **Plan Vol. 02** | [`02-multi-agent-orchestration.html`](./docs/implementation-plan/02-multi-agent-orchestration.html) | 9 専門エージェント（A0〜A8）の責務境界と Contract-First インターフェースロック | [`01-multi-agent-topology.svg`](./docs/implementation-plan/diagrams/01-multi-agent-topology.svg) |
| **Plan Vol. 03** | [`03-phases-and-quality-gates.html`](./docs/implementation-plan/03-phases-and-quality-gates.html) | Phase 0〜6 の実装工程と、自動検証スクリプト（`verify-gate.sh`）による Gate G0〜G6 判定基準 | [`02-phase-roadmap-and-gates.svg`](./docs/implementation-plan/diagrams/02-phase-roadmap-and-gates.svg) |
| **Plan Vol. 04** | [`04-lean4-and-coverage-testing.html`](./docs/implementation-plan/04-lean4-and-coverage-testing.html) | Lean 4 オラクル生成と Rust / SQL の Differential Testing、RLS 100% 検証戦略 | [`03-verification-and-coverage-pyramid.svg`](./docs/implementation-plan/diagrams/03-verification-and-coverage-pyramid.svg) |
| **Plan Vol. 05** | [`05-azd-bicep-and-saas-operations.html`](./docs/implementation-plan/05-azd-bicep-and-saas-operations.html) | `azure.yaml` + Bicep + Deployment Stacks によるテナント管理と Azure Monitor / Sentinel KQL 監視 | [`04-azd-bicep-deployment-stacks.svg`](./docs/implementation-plan/diagrams/04-azd-bicep-deployment-stacks.svg)<br>[`05-saas-provider-ops-and-monitoring.svg`](./docs/implementation-plan/diagrams/05-saas-provider-ops-and-monitoring.svg) |

### 3.4 形式仕様・契約・IaC・コードベース索引
- **品質改善・LLM 開発ピットフォール対策プラン**: [`docs/staff-matching-framework-quality-plan.html`](./docs/staff-matching-framework-quality-plan.html) / [`.github/workflows/quality.yml`](./.github/workflows/quality.yml)
- **Lean 4 形式仕様 (`formal/`)**: [`StaffMatchingSpec/TenancyAndPii.lean`](./formal/StaffMatchingSpec/TenancyAndPii.lean) / [`StaffMatchingSpec/LaborLawAndMatching.lean`](./formal/StaffMatchingSpec/LaborLawAndMatching.lean) / [`OracleGen.lean`](./formal/OracleGen.lean) / [`AxiomCheck.lean`](./formal/AxiomCheck.lean)
- **API・Wasm・不変条件契約 (`contracts/`)**: [`openapi.yaml`](./contracts/openapi.yaml) / [`plugin-abi.wit`](./contracts/plugin-abi.wit) / [`invariants.json`](./contracts/invariants.json) / [`lean-oracle-vectors.json`](./contracts/lean-oracle-vectors.json)
- **HorizonDB マイグレーション・初期データ・実証テスト (`db/`)**: [`db/migrations/`](./db/migrations/) / [`db/seeds/`](./db/seeds/) (`001`〜`006`, デモ・試験用) / [`db/tests/rls_coverage_test.sql`](./db/tests/rls_coverage_test.sql) / [`db/tests/pool_and_pii_behavior_test.sql`](./db/tests/pool_and_pii_behavior_test.sql)
- **Azure Bicep IaC (`infra/`)**: [`infra/main.bicep`](./infra/main.bicep) / [`infra/modules/horizondb.bicep`](./infra/modules/horizondb.bicep) / [`infra/stacks/tenant-shared-rls.bicep`](./infra/stacks/tenant-shared-rls.bicep) / [`infra/stacks/tenant-stamp.bicep`](./infra/stacks/tenant-stamp.bicep)
- **Microsoft Fabric セマンティックモデル (`fabric/`)**: [`fabric/semantic-model/model.bim`](./fabric/semantic-model/model.bim) / [`fabric/verify-fabric-governance.mjs`](./fabric/verify-fabric-governance.mjs)

---

## 4. SaaS 事業者が利用を始める手順（Getting Started Guide）

本フレームワークを用いて、SaaS 事業者が自社の Azure サブスクリプション上にプラットフォームを構築し、テナント（人材派遣企業）へサービス提供を開始するまでの手順を説明します。

### 4.1 前提条件（Prerequisites）

導入作業を行うマシンに以下のツールをインストールしてください。

| ツール | 推奨バージョン | 用途 |
| :--- | :--- | :--- |
| **Azure CLI (`az`)** | `2.67.0+` + `horizondb` 拡張 | Azure リソース操作および Azure HorizonDB クラスタ管理 (`az extension add --name horizondb`) |
| **Azure Developer CLI (`azd`)** | `1.11.0+` | `azure.yaml` と Bicep によるプラットフォーム一括プロビジョニング・デプロイ |
| **Rust Toolchain (`cargo`)** | `1.95+` (Edition 2021) | ワークスペース全体（BFF・並列 MCMF ソルバ・Wasm ホスト）のビルドとテスト |
| **Lean 4 (`elan` / `lake`)** | `v4.15.0` | 形式仕様の定理証明検証および Differential Testing オラクル生成 |
| **Node.js** | `v20+` | Web UI コントラクト検証および Fabric ガバナンス検証スクリプト実行 |
| **Docker** *(または ACR Build)* | `24.0+` | コンテナイメージのビルド（ローカル Docker 不要の `az acr build` も利用可能） |
| **PostgreSQL Client (`psql`)** | `16+` / `17+` | Azure HorizonDB へのマイグレーション・初期マスタ投入（任意・アプリ起動時自動適用にも対応） |

> **必要な Azure 権限**: デプロイ先サブスクリプションに対する `Owner`（または `Contributor` + `User Access Administrator`）権限が必要です。

---

### Step 1: リポジトリのクローンとローカル品質ゲート（G0〜G5）の検証

まずリポジトリを取得し、Lean 4 定理証明・Rust ワークスペース・SQL スキーマ・UI コントラクト・Fabric 定義のローカルチェックを実行します。

```bash
git clone https://github.com/rioriost/staff-matching-framework.git
cd staff-matching-framework

# Gate G0: 契約ファイルの存在、Lean 4 の証明・公理・オラクル・実装対応表の検証
./scripts/gates/verify-gate.sh G0

# DB マイグレーション・RLS・学習/Wasm・並列 MCMF・UI・Fabric のローカルチェック
./scripts/gates/verify-gate.sh G1
./scripts/gates/verify-gate.sh G2
./scripts/gates/verify-gate.sh G3
./scripts/gates/verify-gate.sh G4
./scripts/gates/verify-gate.sh G5-local
```

**リリース必須チェック** `Release gate: Lean proof and implementation coverage` は、PR・`main`・`v*` タグで同じリビジョンの証明監査と実装テストを要求します。このチェックと `G6` は、対象項目すべてに証明と実装照合がそろわない限り不合格です。[Lean 対象台帳](./contracts/lean-coverage-scope.json) は、仕様と実装から特定した論理ポリシーを未モデル化のものも含めて数えます。`node scripts/gates/verify-lean-coverage.mjs scope` で対応率と未対応項目を確認できます。利用可能な外部サービスの状態、実環境の性能・障害復旧、Rust/SQL の行数はこの率に含めません。

`Release gate: BFF container package` は同じリビジョンの `Dockerfile` を使って配布イメージを作り、外部ネットワークから隔離して起動します。Rust とベースイメージのダイジェストを固定し、ビルドには `Cargo.lock` を必須にします。非 root 実行、デフォルトの本番モード、認証なし・DB 未接続の拒否を配布イメージで確認するチェックです。本番の DB 接続や G6 の運用証跡とは別です。

PR のマージで Lean の結果を強制するには、GitHub の `main` を対象とする有効なリポジトリルールセットに `Release gate: Lean proof and implementation coverage` を登録し、ソースを GitHub Actions に限定して、ブランチを最新に保つ厳格モードを有効にします。バイパスは設定しません。最終 `G6` はこの設定を必須とします。先に確認する場合は、認証済みの `gh` で次を実行します。

```bash
./scripts/gates/verify-gate.sh G0-hosted-lean rioriost/staff-matching-framework "$(git rev-parse HEAD)"
```

この読み取り専用チェックは GitHub.com が対象です。適用中のルールと、同じ `main` の SHA に対する `quality.yml` の最新 push 実行で Lean の2ステップが実際に成功し、対応するチェックの発行元が GitHub Actions であることを確認します。実行結果を確認した後、同じルールセットの適用、バイパス設定、`main` の SHA を再確認します。GitHub がバイパス設定を返すにはルールセットへの書き込み権限が必要ですが、このコマンドは GET だけを実行します。組織ルールや従来のブランチ保護だけでは合格しません。これは G6 の代わりではなく、設定変更やタグ・公開の制限も行いません。

管理者が初めて設定する場合は、`node scripts/gates/prepare-hosted-lean-ruleset.mjs OWNER/REPO` で確認用 JSON を生成できます。対象リポジトリの既定ブランチと GitHub Actions の統合 ID を読み取り、`main` だけに適用する厳格・バイパスなしのルールセットを出力します。生成は設定を変更しません。必須ジョブが `main` の push 実行で成功し、既存ルールや同名チェックと競合しないことを確認してから、管理者が承認済みの設定を適用します。適用後は `G0-hosted-lean` で実際の強制状態を確認します。

[不変条件レジストリ](./contracts/invariants.json) の各バインディングには、対象を命題に含む定理と必須実装テストが必要です。Lean モデル内の定義の対応率も別に計測し、未読込の仕様モジュール、未登録の定義・定理、未許可の公理、オラクル差分、Rust テスト未実行、pgTAP の失敗・スキップを拒否します。新しいポリシーは証明を追加する前でも対象台帳に登録します。

割当ソルバは、2 人 × 2 案件の 2,304 グラフで、Lean の全探索による最大割当件数・最大効用と照合します。一般入力では、元の辺・容量に対するフローとカット・ポテンシャルを検査し、最適性を証明する証明書が受理された割当だけを返します。Lean が証明するのは受理した結果の最適性であり、証明書生成の成功や実行時間ではありません。SQL の AI 公開判定は、実際の承認関数と公開ビューを使って、現行リビジョン・JSON/埋め込みの一致・隔離状態・承認の種類・差別表現フラグ・信頼度境界の 512 ケースを照合します。並行更新は別の実 DB テストが検証します。

本番 BFF では、テナント状態・共有配置・所属ロール・支店範囲を変えた 91 ケースを、隔離 PostgreSQL への TLS 接続で求人・スタッフの取得と割当 API に照合します。署名付きトークンは実際の Rust 検証器で 2,240 ケースを照合し、有効期限の同秒境界と拒否理由の優先順位も検証します。

Stamp 切替では、隔離 PostgreSQL の 2 DB で Lean の 8 状態と各状態の配置・世代・Stamp ID を照合します。切替後は、移行元と移行先に対する実際の本番 BFF の TLS リクエスト 13 件で、旧世代・異なる Stamp・専用 DB への他テナント要求を拒否し、移行先の有効な世代と移行元に残る別テナントだけを受け付けることを照合します。

デモの PII 開示は、本番用の開示条件とは別に、クラス A/B/C、ロール、JIT、残枠の 960 ケースを Rust の判定と状態付き開示サービスの両方に照合します。

候補の適格性は、デモの Rust 関数 2,304 ケースと、隔離 PostgreSQL の本番用候補抽出 136 ケースを別々に照合します。AI 公開は求人・スタッフの 72 遷移を実 DB で再生し、ソースまたは埋め込みの編集後に再承認が必要なことを確認します。PII 開示では隔離 DB の関数で 72 ケースを照合し、案件・候補者・支店・目的、および同意または JIT 許可が開示結果と監査に結び付くことを検証します。この関数を本番ロールに公開する変更はありません。

フィードバックは、1,728 件のメモをマスク規則と照合し、6,102 件の操作から解決される意図を実際の学習処理で比較します。Wasm ホストは、入出力・リソース・期限などの受理条件とエラーの優先順位を 130 ケースで照合します。Wasmtime 自体の隔離や実行時間上限の証明ではありません。

ガバナンスタグは、3 つの Bicep ルートから生成した ARM テンプレートと Rust のタグ生成を Lean で照合します。共有 Blob コンテナーではリソースタグではなくメタデータを検証します。Azure への接続やデプロイは不要です。

分析モデルのソース検証では、`model.bim` の DAX 定義とテナント・支店のフィルターを解析し、同じテナント・支店への絞り込み、実人数が5人未満の集計と支店平均との差分の抑制を Lean のオラクルと照合します。Fabric 上の DAX 実行、デプロイ済みアクセス権限、Copilot 応答は別途検証が必要です。

デモの監査チェーンは、テナントごとの連番・先行ハッシュ・整合性を実際の Rust 台帳の追記 6 件と検証 64 件で照合します。隔離 PostgreSQL でも、実際の開示関数で同じ 6 件の連番・先行行 ID・先行ハッシュを照合し、別セッションで追記順序とロールバックを検証します。Lean は、保持された連番付き行がテナント内の欠番のない先行区間を持ち、その先頭が当該テナントのアーカイブハッシュに結び付くことを証明します。移行 027/029 は旧監査行の項目を変更せず、時系列を仮定せずにハッシュ化します。すでに 027 を適用した台帳にも 029 を適用できます。実行時の開示権限は変更しません。暗号プリミティブ、外部への証跡固定、長期保持はこの証明の対象外です。

採点は、デモの Rust と本番用 PostgreSQL で異なる特徴量・合成式をそれぞれ照合します。移行 026 は負の移動時間・乗換回数・徒歩時間を拒否し、通勤時間の合算を上限確認の前に桁あふれさせません。既存行が新しい制約を満たさない場合、元データを修正してから移行を再実行します。

ローカルでは、使い捨ての PostgreSQL 17 サーバーを用意し、メインのテスト DB に全移行・シードと pgTAP を適用します。`TEST_DATABASE_URL` に PostgreSQL URI（データベースはパスで指定）を設定し、[CI と同じ TLS 用接続先](.github/workflows/quality.yml) と `HORIZONDB_CA_CERT`、Azure CLI と Bicep CLI（CI は 0.49.2）を用意して `./scripts/gates/verify-gate.sh G0-proof-coverage` を実行します。`STAFFMATCH_TEST_STAMP_RUNTIME_URL` は同サーバーの制限付き `staffmatch_runtime` ロールの TLS URI です。監査・Stamp 切替テストは同サーバーに別の使い捨て DB とロールを作成します。論理移送の照合は別々の隔離クラスタを起動するため、ローカルでは PostgreSQL 17 の `initdb`、`pg_ctl`、`psql` を `PATH` に追加します。`G6` は同じ候補でこのチェックを実行し、実環境の署名済み証跡もそろわなければ合格しません。

Publication Gate の状態モデルは、Java と [Apalache 0.63.0](https://github.com/apalache-mc/apalache/releases/tag/v0.63.0) を用意して `./scripts/gates/verify-gate.sh G0-2` で検証します。`apalache-mc` が `PATH` にない場合は `APALACHE_MC` で指定できます。単一成果物・最大3リビジョン・12遷移までの検証で、判定を通過していない成果物の公開、旧リビジョンの誤公開、遷移不能な状態がないことを確認します。`pg_durable` の実行、障害復旧や並行処理を検証するものではありません。

`uv` がある環境で `./scripts/gates/verify-gate.sh G0-3` を実行すると、Lean がビルド後5秒以内に重複しない境界ケース1万件を生成し、[JSON Schema](./contracts/lean-oracle-boundary-vectors.schema.json) に適合することを確認します。出力は既存の差分検証用データとは別で、Rust や SQL との一致をこのゲートだけで検証するものではありません。

OpenAPI の構造は `npm exec --yes --ignore-scripts --package=@redocly/cli@2.91.0 -- redocly lint --extends minimal contracts/openapi.yaml` で検証できます。デモ・計画段階の API などに警告が残っており、GraphQL・WIT・SQL を含む G0-4 全体の合格ではありません。

G1 の SQL 検証は使い捨ての PostgreSQL で実行します。RLS テストでは、許可されたテナントやロールが対象のテスト行を参照・操作できることを確認してから、別テナントや許可されていないロールでの拒否を検証します。これは PostgreSQL 上の実証テストであり、実環境の HorizonDB や正式な pgTAP カバレッジの証跡とは別です。

ローカルで単体起動して Web コンソール（`http://localhost:8080`）を確認する場合は以下を実行します。

```bash
STAFFMATCH_EXECUTION_MODE=demo cargo run -p staff-matching-api-bff
```

---

### Step 2: Azure サブスクリプションへのサインインと `azd` 環境の初期化

SaaS 事業者の Azure アカウントにサインインし、デプロイ環境（例: `prod-jp` または `dev-jp`）を初期化します。

```bash
# Azure CLI と Azure Developer CLI にログイン
az login
azd auth login

# HorizonDB CLI 拡張のインストール確認
az extension add --name horizondb --upgrade

# 新規 azd 環境の作成（ローカルの .azure/ 配下に保存され、Git 管理対象外となります）
azd env new staffmatch-prod

# リージョンとサブスクリプションの設定（HorizonDB 対応リージョンを指定）
azd env set AZURE_LOCATION japaneast
azd env set AZURE_SUBSCRIPTION_ID <YOUR_SUBSCRIPTION_ID>
```

> **シークレット管理に関する注意**:  
> `.azure/` ディレクトリおよび `.env` ファイルは `.gitignore` により Git 管理から除外されています。HorizonDB の管理者パスワードを明示指定する場合は、リポジトリ内のファイルにハードコードせず、環境変数または Azure Key Vault 経由で注入してください。

---

### Step 3: プラットフォーム基盤の Azure プロビジョニングとデプロイ

`azd up`（または段階的に `azd provision` → コンテナビルド → `azd deploy`）を実行すると、`infra/main.bicep` に定義された以下のマルチテナント SaaS 基盤が `rg-staffmatch-<環境名>` リソースグループに構築されます。

- **Azure HorizonDB Cluster & Pool** (`Microsoft.HorizonDb/clusters@2026-10-01-preview` + `defaultpool` + PostgreSQL 17 パラメータグループ)
- **Azure Key Vault** (RBAC 有効化・テナント別 CMK/DEK 管理・ソフトデリート & パージ保護)
- **Azure Storage Account** (TLS 1.2 強制・パブリックアクセス無効・テナント別コンテナ分離)
- **Azure Container Registry (ACR)** & **Azure Container Apps (`ca-api-bff-*`)** (User-Assigned Managed Identity による Key Vault / ACR アクセス)
- **Log Analytics Workspace / Application Insights / Azure Monitor Workbook** (SaaS 運用・PII 監査・KQL アラート基盤)

```bash
# 1. インフラストラクチャのプロビジョニング
azd provision

# 2. ACR リモートビルドを用いたコンテナイメージのビルドと Container Apps の更新
ACR_NAME=$(azd env get-value AZURE_CONTAINER_REGISTRY_NAME)
RG_NAME=$(azd env get-value AZURE_RESOURCE_GROUP)
APP_NAME=$(azd env get-value SERVICE_API_BFF_NAME)

az acr build --registry "$ACR_NAME" --image staff-matching-api-bff:latest .
az containerapp update \
  --name "$APP_NAME" \
  --resource-group "$RG_NAME" \
  --image "${ACR_NAME}.azurecr.io/staff-matching-api-bff:latest"

# 3. デプロイされた Container Apps の URL を確認
azd env get-value SERVICE_API_BFF_URI
```

以下は明示的に `STAFFMATCH_EXECUTION_MODE=demo` を指定した環境の画面です。画面のトグルは表示切替であり、サーバーの実行モードや認可を切り替えません。本番モードはデモ UI を配信しません。

デモ管理画面の HorizonDB トポロジーは設定値・構成例であり、ステージング、ワークフロー、契約・台帳の表示もサンプルです。任意の PostgreSQL 接続確認が成功しても、Azure リソースの実在や各機能の稼働を確認したことにはなりません。デモの接続先は `HORIZONDB_URL` で指定できます。パスワード指定で接続する場合は `HORIZONDB_PASSWORD` に加えて `HORIZONDB_ENDPOINT` が必要です。

デモ UI では、所見の保存中は同じ候補カードの評価ボタンを無効にします。保存中に加えた編集や、保存の成功を確認できなかった入力は下書きに残ります。保存後に再採点の表示だけが失敗した場合は、保存失敗とは区別して表示します。
同じ求人・候補を同じオペレーターが再評価した場合、デモの候補一覧と提案には最後に保存した評価による補正を反映し、過去の評価は新しい順で履歴に残します。再採点は、個人別重みと履歴を同じ時点の状態から取得します。この評価補正は全体割当 MCMF には適用しません。

![Azure Container Apps を開いた際の画面 (images/UI.webp)](./images/UI.webp)

---

### Step 4: 本番実行モードと DB のセットアップ

既定は `production` です。専用の 32 バイト以上の `BFF_AUTH_SECRET` と、非管理者・`NOBYPASSRLS` の実行用ロールで `sslmode=require` を使う `HORIZONDB_URL` をシークレット経由で注入します。TLS はサーバー証明書とホスト名を検証します。マイグレーションは起動時に行わず、別の管理者資格情報で実行します。本番にはデモシードを投入しないでください。

HTTP の `PORT` は未指定の場合のみ `8080` です。不正な値やバインドの失敗は起動エラーになり、待ち受け開始はバインド成功後に記録します。

```bash
export PGHOST="<your-horizondb-cluster>.japaneast.horizondb.postgres.database.azure.com"
export PGUSER="hdbadmin"
export PGDATABASE="postgres"
export PGSSLMODE="verify-full"

# 1. DDL マイグレーション (001〜019)
for f in db/migrations/*.sql; do
  psql -v ON_ERROR_STOP=1 -f "$f"
done

# 2. DBA が別途作成した実行用ロールに、割当・参照で使う読み取り／関数実行権限を付与
psql -v ON_ERROR_STOP=1 -v runtime_role=staffmatch_runtime -f db/grants/production_runtime.sql
```

`--migrate-only` を使う場合は管理者専用の `HORIZONDB_MIGRATION_URL` を指定します。必要なマスタ・所属支店・求人データは承認済みのデータソースから登録してください。求人の派遣可否、就業場所、休息時間、勤務地の最低賃金が確認できなければ割当に含めません。

本番 BFF の接続ロールは、テナントの状態・配置・所属を参照するだけにします。`saas_control.tenants`、`tenant_placements`、`tenant_user_roles` の所有ロール所属や、テーブルまたは列への書き込み権限がある場合、準備確認と DB を使う API は接続を拒否します。配置の変更は管理用の別資格情報で行います。

本番 API は `/api/v1/health`、`/api/v1/readyz`、支店で絞った求人・スタッフ参照、求人別候補検索と `/api/v1/matching/global-mcmf` を提供します。BFF は起動時に運用者が指定した TLS 接続先だけを使い、署名付きトークンから接続先を選びません。DB は、有効なテナント・所属ロールに加えて、署名済みの `stamp_id`（共有では `shared`、専用では移行先の正規 UUID）と配置世代を照合し、参照トランザクション終了までロックを保持します。専用 DB は有効化済みの対象テナントだけを受け付けます。従来の v1 トークンは世代 1 に固定され、配置変更後は再発行が必要です。テナント管理・PII 開示・所見の投稿と学習・デモ UI は本番では公開しません。

本番の `GET /api/v1/jobs/{job_id}/candidates` は担当支店の募集中求人を対象に、割当と同じ SQL の適格性判定とスコアを使います。Operator と BranchManager に限り、適格者の総数とマスク済み候補をスコア降順・同点ならスタッフ ID 昇順で返します。`limit` は既定 500、1～1,000 件に制限し、適格者が 25,000 人を超える場合は採点せず `422 CANDIDATE_SEARCH_LIMIT_EXCEEDED` を返します。禁止条件に該当する募集中求人は空の候補を返します。この API は不適格理由の列挙、推薦、個人別学習、ピン指定を提供しません。

移行 039 は、稼働可能なスタッフをテナントと支店で絞る部分索引を追加します。適格性判定・RLS・レスポンスは変わりません。索引の作成中はスタッフテーブルへの書き込みが待機するため、既存環境ではメンテナンス時間に適用してください。

移行 040 は、複数求人を照合する際、適格者が必ず持つ資格のうち支店内で保有者が最も少ないものを使って候補ペアを絞ります。その後に全資格と既存の法令・適格性条件を確認するため、候補集合・件数上限・採点結果は変わりません。

`036` は候補ペアの採点根拠を保存する内部関数 `matching_core.capture_candidate_score_snapshot` を追加します。信頼された書き込み主体が `REPEATABLE READ` で `app.current_tenant_id` をセットし、テナント、再試行用 UUID、求人、スタッフ、担当者、現在の配置世代、Stamp ID を指定します。現在の所属・適格性を確認したうえで、ソースのリビジョン、`dispatch-rrf-graph-v1` の観測値・スコアを保存します。同じ担当者・ペアの再試行は既存行を保持し、キーの別用途への再利用は拒否します。同時挿入で `40001` が返った場合はトランザクション全体を最初から再試行します。旧提案をこの時点のスコアで後付けせず、配置・推薦・PII 開示も作成しません。アプリの実行ロールにスナップショット作成権限は付与しません。

`037` の本番 `POST /api/v1/matching/evaluation-snapshots/{snapshot_id}/verdict` は、内部作成済みのスナップショットに対して `verdict` と `reason_code` を1件記録します。現在も担当支店である署名付き本人だけが提出でき、同じ内容の再送は同じ受領記録を返します。内容が異なる再送は `409`、存在しないか範囲外のスナップショットは `404` です。利用にはデータベース管理者による [`production_evaluations.sql`](db/grants/production_evaluations.sql) の明示的な実行が必要です。通常の本番付与では無効で、テーブル直接操作も許可しません。自由記述、自動再採点、重み学習は未提供です。

採点スナップショットと判定はテナント単位の Stamp コピー対象です。移行元・移行先の両方に `037` まで適用し、手動転送では採点スナップショットを判定より先に読み込みます。アプリからの更新・削除は不可で、運用によるデータ削除は別の権限で行います。求人・スタッフの更新によって保存済み根拠は書き換わりません。

デモの PII 開示ではテナント ID の完全一致が必要です。Deployment Stamp のスタッフは、スタッフに設定された Stamp ID が呼び出し元の Stamp ID と一致する場合に限り開示判定を続けます。Stamp ID が欠けている場合は既定値で補いません。

デモポータルでは、テナント・オペレーター・ロールを切り替えると、候補者詳細やスタッフ一覧、個別の PII 開示結果をすぐに消去します。切替前に開始した応答が届いても、その内容を新しい画面へ表示しません。これは画面表示の保護であり、サーバー側の認可や、すでに送信した開示要求の取り消しに代わるものではありません。

デモの `/api/v1/operators` は選択中のテナントのオペレーターだけを返します。`tenant_id=all` でも全テナントの一覧は返しません。候補評価・提案・割当では同じテナントのオペレーターに限って個別の重みを使い、未登録の場合は標準の重みを使います。この範囲設定はデモ用であり、本番の認可とは別です。

デモポータルの「マッチング再計算」は、選択求人の候補 API から有効な結果を取得した場合にだけ完了と表示します。取得エラーと対象求人なしは区別します。表示する時間はデモ BFF の1回分の処理時間で、値がない場合は未計測と表示します。ソルバー単体の p95 や本番 SLO の証跡ではありません。

候補者のエビデンスメモは、追記 API の `201` 応答で未確認の記録として保存されたことを確認してから一覧に反映します。記録者は呼び出し元のデモオペレーター、作成日時はサーバー時刻です。申告出典や事実は検証せず、指定されていない観察日は補いません。保存が拒否された場合や結果を確認できない場合は入力を残します。再送する前に候補者の記録を確認してください。

デモの紹介手続は「候補選定 → 同意依頼の記録 → 本人同意の記録」の順に進みます。就業決定には同意の記録が必要で、事前面談は同意を記録した紹介予定派遣のみです。就業決定・辞退後は状態を変更できません。これはデモ内の状態管理であり、本人への通知、同意の取得・検証、就業条件明示書の発行は行いません。

候補選定の新規登録と手続を進める操作には、マッチングと同じ派遣適格性の条件を適用します。就業決定時は求人の最低賃金に対して合意時給も確認します。条件を満たさなくなった紹介でも、終了前なら辞退を記録できます。同じ案件と候補者を再登録しても、既存の記録やコメントは変更しません。

`/api/v1/readyz` は、接続と RLS に加え、参照・割当が依存するテーブル・ビュー・関数への実行用ロールの権限を確認します。本番では、必要な条件を満たさない場合や接続から権限確認までのプローブが5秒以内に完了しない場合に `503` を返します。

本番 BFF は、実行用 DB ロールに求人・スタッフの元データまたは AI ステージング表の所有・書き込み権限（列単位を含む）、もしくは非公開の `matching_core.approve_ai_staging` の実行権限がある場合、readiness と DB を使う参照・割当を拒否します。付与済みの権限を変更する機能ではありません。

本番の求人・スタッフ参照と割当では、接続からDB処理の完了までの期限を10秒とします。超過時は接続を閉じて `503 DATABASE_UNAVAILABLE` を返します。この期限にはDB処理後の割当ソルバーの実行時間は含みません。

本番 BFF はインスタンスごとに、DBから候補を読み込んで割当を計算する処理を同時に1件だけ受け付けます。全体割当と差分割当は同じ枠を使い、空きがなければ待ち行列に入れず `503 ALLOCATION_BUSY` と `Retry-After: 1` を返します。求人・スタッフ参照にはこの制限を適用しません。

本番の割当では、所属支店全体で未充足の求人（`open`）が1,000件、または適格な求人・スタッフの組が25,000件を超えると、候補を切り捨てず `422 ALLOCATION_GRAPH_LIMIT_EXCEEDED` を返します。移行 `038` は同じDBスナップショット内で適格な組を最大25,001件まで一度だけ列挙し、上限以内ならその組をすべて採点します。資格の適合点は採点時に読み込んだ資格から計算し、組ごとの再取得は行いません。超過時は採点しません。BFF を更新する前に移行を適用し、`production_runtime.sql` を実行ロールに再適用してください。通常 CI は、この境界と大幅超過時の拒否を TLS PostgreSQL と実行用の制限ロールで検証します。

`009` は AI ステージングの公開ビューを更新します。承認済みデータの信頼度は `0.85`〜`1.0` の範囲に限り、求人の差別表現フラグは JSON の真偽値 `false` の場合のみ許可します。`014` は、承認済みでも形式や数値が不正な埋め込みを検出し、埋め込みなしの場合と同じ中立値で採点を続けます。比較できるのは同じ長さの一次元配列（最大4,096次元）で、各要素が `[-1, 1]` の有限値、かつ計算可能な非ゼロのノルムを持つものに限ります。適格性判定は変更しません。

`015` は入力の検証とノルムの計算を候補ペアごとではなく、求人・スタッフの有効な埋め込みごとに1度行います。コサイン類似度、順位付けの方式、適格性判定とタイムアウトは変更しません。最新の BFF の readiness は、新しいノルム計算関数の実行権限も確認します。

`010` では、求人が派遣可と登録されていても、職業マスタで派遣禁止に分類されていれば割当候補に含めません。既存環境では BFF の起動前に未適用のマイグレーションを順に適用し、`db/grants/production_runtime.sql` を再実行してください。`028` は共有 DB 内の世代フェンス、`030` は一方向の論理切替、`031` は専用 Stamp の照合、`032` は新規切替計画のデータ照合を追加します。専用 BFF の接続先と DB の専用テナントは運用者が構成します。

切替では、移行元を閉じて永続化済みの受領証を取得した後、信頼された検証者が移行元の `saas_control.stamp_copy_manifest(transfer_id)` を取得します。移行先は `verify_stamp_target` と初回の `activate_stamp_target` の両方でこれを再計算し、異なれば閉鎖を続けます。対象は `public`、`saas_control`、`matching_core`、`contract_finance`、`pii_vault` の `tenant_id` を持つテーブルです。単一テナントの行を照合し、DB 固有の配置・管理台帳と監査シリアライザーのローカルトランザクション ID は除きます。照合には同じ PostgreSQL メジャー版・スキーマと、RLS で行が欠落しない検証権限が必要です。切替中の DDL と直接書き込みは止め、検証・有効化は `READ COMMITTED` で行います。`032` 適用前の既存計画は旧来の外部照合を維持します。

**PostgreSQL 17 の論理レプリケーション（隔離環境で検証）:** `033` は、新規計画に対して対象テナントだけを配信する publication を作成します。手順と前提は[品質ゲートの Stamp 移送手順](./docs/implementation-plan/03-phases-and-quality-gates.html#stamp-copy)を参照してください。移行元と移行先の両方が閉じる区間は残ります。本番の HorizonDB、DB 外の Blob・鍵・キュー、物理分離、レプリカ昇格・PITR は別に検証が必要です。

**PITR 後の契約照合:** 復元済み DB の署名済み契約文書を、同じテナント・復元作業・配置世代にひも付く Blob と OneLake のインベントリと照合し、不整合を隔離します。取得済みの完全なスナップショットから照合用 JSON を作るには、[オフライン収集器とマニフェスト形式](./docs/architecture/06-data-models-and-master-data.html#pitr-and-operations)を参照してください。実環境での取得・復元演習や RPO/RTO の測定は別に必要です。

`011` では、契約日数と開始日・終了日を両端込みで数えた日数の双方が31日以上でない限り、職業マスタの例外指定か、スタッフの例外要件を確認した記録が必要です。日付が逆転しているなど無効な契約期間は例外があっても除外します。既存のスタッフ例外フラグだけでは許可しません。承認済みの根拠を確認して `day_dispatch_exception_eligible` と `day_dispatch_exception_verified` を両方 `true` として登録します。DB はその根拠自体を検証しません。確認用カラムがない旧スキーマでは、本番 BFF の readiness・求人とスタッフの参照・割当は `503` を返します。

`013` は、割当の事前絞り込みだけでなく候補ペアを生成する SQL 関数でも、求人とスタッフの双方を指定支店に限定します。同一テナント内でも別支店の求人を組み合わせません。

---

### Step 5: 本番疎通確認とリリースゲート

`production-smoke` は、HTTPS 経由で本番 readiness と無認証の拒否を確認し、指定した試験テナント・求人の参照と、その求人への割当を照合します。試験用支店には割当可能な求人とスタッフの組を用意します。他テナントの応答や別求人への割当だけでは合格しません。各リクエストは接続に最大 5 秒、応答完了まで最大 30 秒で、リダイレクトには従いません。G6 の合格とは別です。負荷・無停止 Stamp 移行・PITR・実リソース・カバレッジの証跡がない限り、`G6` は未検証として失敗します。

```bash
export SERVICE_API_BFF_URI=$(azd env get-value SERVICE_API_BFF_URI)
# BFF_SMOKE_TENANT_ID と BFF_SMOKE_JOB_ID には承認済み試験データの小文字 UUID を設定
# BFF_SMOKE_TOKEN は署名済みの短命な試験用トークンをシークレット経由で設定
./scripts/gates/verify-gate.sh production-smoke
```

最終リリース判定は、候補コミットをクリーンに checkout した隔離環境で実行します。`STAFFMATCH_G6_TRUST_POLICY` には、リリース管理者が checkout の外に配置した信頼ポリシーを指定します。署名者の公開鍵・対象リポジトリ・環境・成果物の SHA-256 を、証跡の提出者ではなく管理側で固定します。`G6` は署名済み証跡とローカルの Lean 100% に加え、認証済み `gh` の読み取りで、信頼ポリシーのリポジトリの `main` に同じ SHA の Lean 必須チェックが適用され、成功していることを要求します。[証跡の形式と署名前の確認事項](./docs/implementation-plan/03-phases-and-quality-gates.html#g6-evidence)を参照してください。

署名前は `node scripts/gates/prepare-g6-evidence.mjs OBSERVATIONS_JSON SOURCES_DIR ARTIFACT_FILE` で、実測値と元ファイルから署名対象の JSON を生成します。`ARTIFACT_FILE` は配布する実ファイル、またはダイジェストで配布する OCI イメージの未加工マニフェストです。両コマンドは実バイト列の SHA-256 を信頼ポリシーと署名対象に照合します。準備時は同じ信頼ポリシーを指定し、標準出力を checkout 外の新しいファイルに保存します。これは署名、証跡の出所確認、Lean 検証、リリース判定の代わりではありません。

```bash
STAFFMATCH_G6_TRUST_POLICY=/managed/release/trust.json \
  ./scripts/gates/verify-gate.sh G6 report.json report.sig /managed/release/evidence /managed/release/candidate.tar
```

このコマンドは候補を判定するだけで、デプロイやタグ付けを行いません。オフライン調査には、同じ引数で `G6-evidence` を使用できます。署名・原本・成果物・ローカル Lean を検証しますが、成功してもリリース合格にはなりません。署名付き報告書はスキーマ 12 を使用します。HorizonDB は公開アクセス無効、対象クラスタに結び付いた承認済みの読み書き用 Private Endpoint、実行環境からのプライベート接続確認が必須です。署名したネットワーク設定は `horizondb.evidence` 内の ARM 応答と照合します。現行の公開アクセスを有効にするテンプレートのままでは本番判定を通りません。

負荷試験の標準 JMeter 計画は `node scripts/gates/build-g6-jmeter-plan.mjs azure OUTPUT_JMX` で生成します。500人の合成担当者を5台に分割し、評価は担当者ごとに1回、全体最適は担当者 `000` だけが30回実行します。同じ Azure 実行の全 CSV・ワーカーログを `prepare-load-source.mjs` でまとめます。G6 の署名対象には、負荷原本に加え、担当者 CSV と試験前後の PostgreSQL 観測原本の SHA-256 が必要です。G6 は30バッチが500人の共通稼働区間に収まり、500件の HTTP 受領票が新規書き込みと一致することを再検証します。設定と署名者の確認事項は[品質ゲートの負荷原本手順](./docs/implementation-plan/03-phases-and-quality-gates.html#g6-load-source)を参照してください。

全体最適の `staffmatch-batch` には [`assert-g6-batch.groovy`](scripts/gates/assert-g6-batch.groovy) を JMeter の JSR223 Assertion として適用します。HTTP 200 でも適格スタッフ数や全成分の処理が基準に達しなければ失敗です。G6 は検索500件以上と、標準計画のバッチ30件・新規評価500件すべての成功を要求します。失敗行もエラー率と該当サンプラーの時間集計に含めます。

1万件バッチの `batch_items` は、単一の全体最適要求で処理した異なる適格スタッフの人数です。複数の小さな要求の合算や、適格辺の数とは区別します。ローカルでは隔離 PostgreSQL 17 に `production_api_fixture.sql` と [`g6_batch_fixture.sql`](db/tests/g6_batch_fixture.sql) を順に読み込み、`ANALYZE` 後に `STAFFMATCH_TEST_DB_URL` と `HORIZONDB_CA_CERT` を設定して `cargo test --locked -p staff-matching-api-bff --lib tests::production_solves_the_whole_g6_batch_fixture_via_tls -- --ignored --exact --nocapture` を実行できます。500求人・10,000人・20,000辺の単一連結グラフを既知の最適解と照合します。ローカルの合成データによる正しさの確認であり、G6 の負荷証跡ではありません。

`horizondb.evidence` を作るには、保存済みの ARM 応答3件と運用記録を用意し、`node scripts/gates/prepare-horizondb-source.mjs OBSERVATIONS_JSON CLUSTER_JSON CONNECTION_JSON ENDPOINT_JSON OPERATIONS_TXT SOURCES_DIR` を実行します。応答と観測値が一致する場合だけ新規作成し、既存の証跡は上書きしません。Azure には接続せず、応答の出所や実環境の DNS・TLS は署名者が別途確認します。

候補の実行環境から接続結果を記録するには、`node scripts/gates/collect-horizondb-runtime.mjs FULL_SHA READ_WRITE_FQDN PRIVATE_ENDPOINT_IPV4` を実行します。読み書き用 FQDN と Private Endpoint の NIC に割り当てられた IPv4 を Azure の記録から取得してください。接続には `psql` と `PGUSER`、`PGDATABASE`、`PGSSLROOTCERT`（信頼する CA ファイル）、`PGPASSFILE`（権限 `0600` のパスワードファイル）が必要です。両ファイルは絶対パスで指定し、ポートが 5432 以外の場合は `PGPORT` も指定します。名前解決がその IPv4 のみを返し、同じ IPv4 への `verify-full` と `SELECT 1` が成功した場合だけ、認証情報を含まない JSON を標準出力に出します。出力は運用記録に添付できますが、ARM の出所確認や独立署名の代わりにはなりません。

Linux・macOS それぞれについて、同じ候補 SHA の `hook_timing` JSON と、未加工のファジングログ・終了コードを提出します。ファジングは100万回以上の完了記録が集計と一致し、終了コードが0で、終了時も含めて異常報告がないことが必要です。4条件の生サンプルから最大値と 5 ms 超過件数を再計算し、集計との不一致や1件でも超過があれば拒否します。証跡の出所、抑制なしでのサニタイザー実行、集計と原本の対応は署名者が確認します。通常の CI や合成テストを本番証跡の代わりにはできません。

性能回帰の参考値は `RAYON_NUM_THREADS=8 cargo run --locked --release -p staff-matching-api-bff --example allocation_benchmark -- 30` で採取できます。Nightly CI は分割済みソルバー、枝刈りなしの単一連結成分、候補を絞るデモ処理の全サンプルと p50/p95/p99 を JSON に保存します。単一連結成分では、合成済みの 25,000 辺をすべて使い、成分分解と厳密解を計測します。全割当と総スコアを既知の最適解と照合し、照合自体は計測時間に含めません。対象の 8 vCPU ワーカー上の計測や、DB を含む G6 の本番負荷試験とは別です。

G3-4 は、対象の単一 8 vCPU ワーカーで、審査対象コミットをクリーンに checkout してから採取します。`collect-g3-4.sh` は完全な SHA と checkout の一致を確認し、`verify-gate.sh G3-4` で全候補を使った最適解と、生サンプルから再計算した p95 が 1.8 秒**未満**であることを検証します。合格時だけ `target/g3-4/<SHA>.json` を新規作成し、既存の証跡は上書きしません。JSON だけで実行場所の真正性を検証するものではありません。

```bash
# RELEASE_SHA は審査対象コミットの完全な SHA
./scripts/gates/collect-g3-4.sh "${RELEASE_SHA:?Set RELEASE_SHA}"
```

Wasm ホストの実時間は、クリーンな checkout で下記のコマンドから採取できます。コンパイル後の採点・コンプライアンス判定と、両フックで無限ループが燃料枯渇により止まるまでを、4条件で各1万回測り、全サンプルを JSON に保存します。各呼び出しは新しい Store の作成から結果の返却までを含みます。5 ms を超えた計測サンプル、または時間予算で拒否した呼び出し（ウォームアップを含む）が1件でもあれば、JSON を残して非ゼロ終了します。機能テストは CI のスケジューリングに依存しないよう長めの期限を内部で指定し、期限切れの拒否は別のテストで確認します。5 ms の計測には製品と同じ公開 API を使います。この計測は合成コンポーネントに限り、ファジングやメモリリークの検査を代替しません。

```bash
BENCHMARK_COMMIT="$(git rev-parse HEAD)" BENCHMARK_RUSTC="$(rustc --version)" \
  cargo run --locked --release --quiet -p staff-matching-wasm-plugin-host \
  --example hook_timing -- 10000 > wasm-hook-timing.json
```

境界ファジングは通常の Rust ビルドと分離しています。Linux と macOS の各ネイティブワーカーで、同じ候補コミットのクリーンな checkout から以下を実行します。合成コンポーネントを使い、欠損ヘッダー・ダイジェスト不一致、入力の長さと数値を検証します。採点とコンプライアンスの無限ループでは、燃料枯渇または時間予算による中断だけを受け入れます。ファザーの完走だけでは、任意のプラグインで 5 ms を超過しないことは証明できません。

```bash
rustup toolchain install 1.100.1 nightly-2026-12-19 --profile minimal
cargo +nightly-2026-12-19 install cargo-fuzz --locked --version 0.13.2
bash scripts/gates/collect-wasm-boundary.sh "$(git rev-parse HEAD)"
```

収集先は `target/wasm-boundary-evidence/` 配下の実行ごとに異なるディレクトリです。`manifest.txt`、未加工の `fuzz.log` と G6 の `fuzz` 用 `fuzz.json`、ファザー終了後に採取した `hook-timing.json` を保存します。収集器は診断用の `CUSTOM_LIBFUZZER_PATH` と `CUSTOM_LIBFUZZER_STD_CXX` を使わず、ロック済みの同梱ドライバーと 2,048 MiB の RSS 上限を使用します。検証に失敗した実行も残し、終了コードを非ゼロにします。

GitHub Actions では `gh workflow run wasm-boundary-linux.yml --ref main -f platform=linux`、または `-f platform=macos` で同じ収集器を実行します。macOS のホステッドレーンは `macos-15`（Arm64）です。証跡は `wasm-boundary-<platform>-<commit SHA>` に保存します。合成コンポーネントに限った検証であり、単独で G6 の合格を示すものではありません。

macOS の終了時リークを先に確認するには、上記のローカルコマンドに `--diagnose-macos`、または GitHub Actions の `platform=macos` に `-f diagnostic_only=true` を追加します。同じネイティブバイナリと ASan/LSan 設定で 2,000 回だけ実行し、ログと終了コードを `wasm-boundary-diagnostic` に分けて保存します。タイミング測定と G6 用 JSON の生成は行いません。診断が成功しても、G6 には各 OS での 100 万回の実行とタイミング測定が必要です。

macOS では、OS のビルド番号、選択中の Xcode または Command Line Tools、SDK と Clang の情報を `macos-toolchain.log` に、実際にリンクされた SDK は `macos-fuzz-linkage.log` に保存します。ファジングが失敗した場合も両ログを残します。ツールチェーンまたはリンク情報を取得できない場合は、ファザーを実行する前に停止します。

UI カバレッジの参考値は Node.js 26 で `npm --prefix apps/web-portal run test:ui:coverage` を実行すると取得できます。既存の DOM コントラクトテストが実行する `dist/app.js` のみを集計します。G6-1 で求める Vitest の証跡とは別です。

Vitest で同じ UI 契約を検証するには、Node.js 22.12 以上の v22、または v24 以降で `npm --prefix apps/web-portal ci --ignore-scripts` を実行し、続けて `npm --prefix apps/web-portal run test:ui:coverage:vitest` を実行します。ポータルの行 85%・分岐 80% のどちらかに届かない場合は終了コードが非ゼロになり、通常の push・PR CI も失敗します。結果は `apps/web-portal/coverage/coverage-summary.json` に保存され、CI では `portal-coverage-<commit SHA>` アーティファクトから取得できます。この結果だけでは G6-1 の他レイヤーの基準を満たしたことにはなりません。

G4-2 は実ブラウザーで別途検証します。Playwright は Chromium (1440×900) と WebKit (1024×768、390×844) を使い、各テストに専用のループバック上のデモ BFF を起動します。実データや Azure リソースは使用しません。axe-core の WCAG 2.2 AA 重大違反がある場合は失敗し、スクリーンショットと検査結果を `portal-browser-<commit SHA>` に保存します。

```bash
npm --prefix apps/web-portal ci --ignore-scripts
npm --prefix apps/web-portal exec -- playwright install chromium webkit
# Linux でシステム依存がない場合は install に --with-deps を追加
bash scripts/gates/verify-gate.sh G4-2
```

Rust カバレッジを判定するには、`rustup toolchain install nightly-2026-12-19 --profile minimal --component llvm-tools-preview` で計測用ツールチェーンを用意し、`cargo-llvm-cov` 0.9.1 と `jq` が利用できる環境で `bash scripts/gates/rust-coverage.sh` を実行します。製品コードの行・分岐について、ワークスペース全体は 90%・85%、セキュリティは 95%・90%、割当ソルバは 92%・88%、API BFF は 88%・82% を判定します。独立した Wasm ホストは行 90% を判定します。基準未達でも `target/staffmatch-rust-coverage.json` に結果を残します。

TLS 統合テストも計測するには `db/tests/production_api_fixture.sql` で最新と 010 までの隔離 DB を用意し、[CI の接続先変数](.github/workflows/quality.yml) と `HORIZONDB_CA_CERT` を設定します。`node scripts/gates/verify-lean-coverage.mjs generate target/differential-oracles` でオラクルを生成します。`bash scripts/gates/verify-database-fixture.sh stamp-cutover target/differential-oracles/stamp-cutover.json --with-tls` で作成した移行元・移行先の制限付き接続先を `STAFFMATCH_TEST_STAMP_SOURCE_URL` と `STAFFMATCH_TEST_STAMP_TARGET_URL` に設定します。`STAFFMATCH_RUNTIME_MEMBERSHIP_ORACLE_PATH`、`STAFFMATCH_PRODUCTION_SEARCH_ORACLE_PATH`、`STAFFMATCH_STAMP_GENERATION_ORACLE_PATH`、`STAFFMATCH_STAMP_ROUTING_ORACLE_PATH`、`STAFFMATCH_AUDIT_CHAIN_ORACLE_PATH` に対応する JSON を指定し、`bash scripts/gates/rust-coverage.sh --with-tls` を実行します。共有 RLS の PII 照合は `STAFFMATCH_SHARED_PII_ORACLE_PATH` を設定した場合のみ含まれます。この計測に本番 DB は使用しません。

G2-3 のセキュリティクレートと G3-2 の割当ソルバの変異スコアは、`cargo-mutants` 27.1.0 と Node.js を用意して判定します。

```bash
bash scripts/gates/rust-mutations.sh security
bash scripts/gates/rust-mutations.sh solver
```

各実行の `outcomes.json` は `target/staffmatch-mutations/` 配下に保存します。クリーンな同一コミットで完走した場合は、その SHA を同じ実行ディレクトリの `commit` に記録します。ベースラインの成功、変異の重複がないこと、全件の結果と集計の一致を確認し、`caught / (caught + missed + timeout)` が丸めなしで 90% 以上なら合格です。ビルド不能 (`unviable`) は分母から除外し、タイムアウトは検出成功に数えません。G6 は両パッケージの同一候補の結果を必須にします。デモ Wasm インタープリターの結果は、本番用 Wasm ホストの証跡にはなりません。

通常 CI の隔離 PostgreSQL 17 では、`db/tests/pgtap/` がテナントデータ面の26テーブルの RLS と、PII 開示 RPC の認可・監査・件数上限を検証します。開示には、共有 RLS テナントの有効な支店所属と提案に加え、対象・用途を限定した同意（オペレーター）または承認 ID と本人が一致する JIT 承認（支店長・コンプライアンス担当）が必要です。件数上限は `READ COMMITTED` で同一テナント・担当者の開示を直列化して判定します。

`db/tests/pii_reveal_concurrency.sql` は残り1件に対する二つの開示要求を実際の別セッションで競合させます。後続の要求が先行トランザクションを待ち、先行がコミットすれば拒否され、ロールバックすれば成功することを、監査行の件数と合わせて確認します。`dblink` とコミット済みの合成データを使用するため、通常 CI と同様に使い捨ての PostgreSQL に限って実行します。

通常 CI は `lake exe oracle-gen --shared-pii` で生成する共有 RLS 専用の5,440件を、同じデータで Rust と隔離 PostgreSQL 17 の制限ロールに照合します。2テナントの両方向、5ロール、同意と JIT の有無、15分・24時間の履歴件数を組み合わせ、行の可視性、開示可否、開示後の15分残数、監査行を検証します。既存の単独オラクルと、共有用の開示関数が Stamp で監査行を作らず拒否する検証も維持します。

共有 RLS のローカル照合は G2-1 の件数を満たしますが、実環境の HorizonDB と専用 Stamp の SQL 照合は未検証です。本番開示も無効のままです。

ローカルで再現する場合は、マイグレーション・シード・pgTAP を適用した使い捨て PostgreSQL 17 を `PGHOST`、`PGUSER`、`PGDATABASE` などで指定して実行します。

```bash
mkdir -p target
(cd formal && lake exe oracle-gen --shared-pii) > target/shared-pii-oracle.json
STAFFMATCH_SHARED_PII_ORACLE_PATH="$PWD/target/shared-pii-oracle.json" \
  cargo test --locked -p staff-matching-security-guard --lib \
  tests::lean4_shared_pii_policy_and_quota_match -- --ignored --exact --nocapture
prove --exec 'psql -XqAt -v ON_ERROR_STOP=1 -v joint_pii_cases_file=target/shared-pii-oracle.json -f' \
  db/tests/pgtap/joint/pii_oracle.sql
```

派遣判定のオラクルでは、[厚生労働省の資料](https://jsite.mhlw.go.jp/miyagi-roudoukyoku/content/contents/002767681.pdf)に従い、抵触日を最初の派遣不可日として扱います。通常 CI は従来の121件に加え、同じ Lean 出力の有期2,592件と無期2,592件を Rust と隔離 PostgreSQL 17 の制限ロールで照合します。31日以上の期間、二種類の抵触日、最低賃金、休息時間を組み合わせ、不適格な組み合わせがスコア付き候補に入らないことを確認します。`016` では、管理者が原資料で検証した無期雇用の記録が支店・本人・派遣先・組織単位に一致し、現在と派遣期間全体をカバーする場合に限り、個人の抵触日の例外を適用します。旧フラグや契約種別だけでは認めず、事業所の抵触日は引き続き適用します。

短期派遣は、暦日・申告日数、逆順や無限日の不正な期間、設定済みの職種例外、本人の適格・確認フラグを組み合わせた448件を三者で照合します。SQL では例外が揃っていても、派遣禁止・事業所の抵触日・最低賃金・休息時間の制約を迂回できないことを確認します。実際の職種マスタや資格証跡の妥当性、実環境の HorizonDB、G3-1 全体はこの検証の範囲外です。

```bash
mkdir -p target
(cd formal && lake exe oracle-gen --dispatch) > target/dispatch-oracle.json
(cd formal && lake exe oracle-gen --short-dispatch) > target/short-dispatch-oracle.json
STAFFMATCH_DISPATCH_ORACLE_PATH="$PWD/target/dispatch-oracle.json" \
  cargo test --locked -p staff-matching-solver --lib \
  tests::lean4_oracle_labor_law_vectors_match_100_percent -- --exact --nocapture
prove --exec 'psql -XqAt -v ON_ERROR_STOP=1 -v joint_dispatch_cases_file=target/dispatch-oracle.json -f' \
  db/tests/pgtap/dispatch_oracle.sql
STAFFMATCH_SHORT_DISPATCH_ORACLE_PATH="$PWD/target/short-dispatch-oracle.json" \
  cargo test --locked -p staff-matching-solver --lib \
  tests::short_dispatch_requires_verified_exception -- --exact --nocapture
prove --exec 'psql -XqAt -v ON_ERROR_STOP=1 -v joint_short_dispatch_file=target/short-dispatch-oracle.json -f' \
  db/tests/pgtap/joint/short_dispatch_oracle.sql
```

学習更新は、単一軸の12件と G0-3 の7,979件に加え、肯定と懸念が混在する複数軸の6,480件を通常 CI で Lean・Rust・隔離 PostgreSQL 17 の制限ロールに照合します。重みの上下限、奇数ステップの切り捨て、副次軸の最低ステップ、同点・逆方向を含め、提案と適用後の重み・正規化スコアを区別して確認します。

デモでは、その候補と求人のスコアが承認で上がる、要調整・見送りで下がる場合だけ、全軸の変更案をまとめて適用します。逆方向や同点なら重みを据え置き、所見とペア別の補正は反映します。`018` の SQL 関数は主軸と抽出済みの評価信号を受け取る計算のみで、自由記述の解析・保存は行わず、本番ロールにも実行権限を付与しません。本番での学習更新、別の候補や求人の順位、全評価での厳密なスコア変化は検証範囲外です。G3-1 全体の合格ではありません。

移行 `019` は、保存済み提案の求人・スタッフが同じテナントに実在することを外部キーで保証します。既存の不整合は移行時にエラーになり、自動で修正・削除しません。参照中の求人・スタッフの個別削除は拒否され、テナント全体の削除は従来どおり提案にも連鎖します。支店の権限判定や本番での評価保存・重み更新は追加しません。

```bash
mkdir -p target
(cd formal && lake exe oracle-gen --count 10000) > target/lean-boundary-oracle.json
(cd formal && lake exe oracle-gen --feedback-batch) > target/feedback-batch-oracle.json
STAFFMATCH_FEEDBACK_ORACLE_PATH="$PWD/target/lean-boundary-oracle.json" \
  STAFFMATCH_FEEDBACK_BATCH_ORACLE_PATH="$PWD/target/feedback-batch-oracle.json" \
  cargo test --locked -p staff-matching-feedback-learning --lib -- --nocapture
prove --exec 'psql -XqAt -v ON_ERROR_STOP=1 -v joint_feedback_cases_file=target/lean-boundary-oracle.json -f' \
  db/tests/pgtap/feedback_oracle.sql
prove --exec 'psql -XqAt -v ON_ERROR_STOP=1 -v joint_feedback_batch_file=target/feedback-batch-oracle.json -f' \
  db/tests/pgtap/joint/feedback_batch_oracle.sql
```

開示 RPC は合成データの検証用です。本番の DB ロールに実行権限を付与せず、本番 API にも開示を公開しません。本番 API は、DB ロールが `pii_vault` スキーマの `USAGE` または `CREATE` を持つ場合、準備確認と DB を使うリクエストを拒否します。実データの同意・JIT 発行、認証付き復号、応答前の監査コミット、実環境の HorizonDB は未検証です。pgTAP の全項目合格は SQL の行カバレッジを意味しません。

---

### Step 6: SaaS 事業者によるテナント（人材派遣企業）の追加・削除と分離方式の選択

テナント分離方式に対応するテンプレートは次のとおりです。どちらも、テナントの DB 登録、所属ロールの付与、分離の検証までを完了するものではありません。

| 方式 | テンプレートのスコープ・必須パラメーター | テンプレートが定義するもの |
|---|---|---|
| `shared_rls` | [`tenant-shared-rls.bicep`](infra/stacks/tenant-shared-rls.bicep): リソースグループ。`tenantId`、`tenantName`、`sharedStorageAccountName` | 既存の共有 Storage にテナント用の非公開コンテナ |
| `deployment_stamp` | [`tenant-stamp.bicep`](infra/stacks/tenant-stamp.bicep): サブスクリプション。`tenantSlug`、`tenantName`、`location` | 専用リソースグループと Storage、および `deployDedicatedHorizonDb` に応じた HorizonDB |

デモポータルの **「4. SaaS 統制・Wasm拡張・初期データ」タブ** と `POST /api/v1/saas/tenants` は、インメモリのデモ台帳に登録し、対応する Bicep テンプレートの場所とスコープを返すだけです。タグは設定例であり、Azure リソースの作成・削除、タグの適用確認、CLI コマンドの生成は行いません。`DELETE /api/v1/saas/tenants/{tenant_id}` が削除するのはこの API から追加した台帳エントリーだけで、同梱のデモテナントは削除できません。登録・削除にはデモの `SecurityAdmin` ロールが必要です。これらの操作は本番 BFF にはありません。

---

### Step 7: Microsoft Fabric / Fabric IQ 連携の検証（未完了）

`G5-local` は [`fabric/`](./fabric/) のミラーリング定義、DAX の集計ガード、テナント・支店のフィルター、分析シナリオを静的に確認します。DAX の集計例は、指標ごとに観測値のある一意のスタッフを数え、5人未満なら `BLANK()` を返す定義です。平均・定着率の単位は配置のままで、集計例はコホートの人数を返しません。`Operator Retention Delta vs Branch Avg` の比較対象も許可された支店内に限ります。

`FactPlacements` と `DimOperator` の宣言上の投影には `branch_id` が必須です。`DimOperator` は `tenant_id`・`branch_id`・`operator_id` の組で1行とし、集計例もこの順でグループ化します。ミラーと分析モデルから担当者氏名 (`operator_name`) と自由記述の早期終了理由 (`early_termination_reason`) を除外します。Lean のオラクルと照合する静的チェックは、指定の禁止列が定義や分析例に戻ると失敗します。列名の検査だけでは、実データからの PII 除去や識別子の匿名化は証明できません。

同梱のミラー定義は設計例です。現在の PostgreSQL マイグレーションに、例で参照する `app_tenant` のソーステーブルや、配置単位の定着・通勤・残業実績を提供する本番経路はありません。G5 の検証前に、承認済みの実績データから必要な列だけを供給するミラー元を用意してください。通勤経路の推定値や契約上の予定を実測値として代用できません。

デプロイ時の設定設計では、現在有効な所属を検証したうえでサーバーが発行する承認済みの分析セッションだけが、正規形式の UUID を連結した `tenant_uuid|branch_uuid` を `CUSTOMDATA()` に渡します。空欄や旧形式のテナント UUID だけの値では行を公開しません。複数支店に所属していても1セッションは1支店に限定し、支店横断の合算閲覧は対象外です。プロンプトやクライアント入力は認可の根拠にしません。

セマンティックモデルの書き込み権限を持つユーザーや Workspace の Contributor 以上には、この RLS が適用されません。制限対象者には OneLake の生データへの直接アクセスや明細照会を可能にする Build 権限を付与せず、いずれもモデル側のアクセス制御の代わりにしません。Build 権限それ自体がモデルの RLS を無効にするわけではありません。

ここでのローカル確認と Lean の照合はソースの検査であり、トークンの発行や実ユーザーの ID、ネイティブ Copilot での `CUSTOMDATA()` の受け渡し、Direct Lake の動作、完全なモデルの作成・デプロイを確認したものではありません。DAX の実行結果、明細アクセス、実環境での支店分離、再識別防止は別途検証が必要です。

`G5` は実環境の証跡がないため非ゼロで終了します。少人数の抑制は、同じスタッフの複数配置、欠測値、観測値のあるスタッフが4人と5人の境界を含むデータで確認する必要があります。OneLake の全パーティションでの PII 検査、テナント・支店境界のテスト、既知の因果効果を持つデータでの分析評価も別途必要です。

**G5-1 の証跡取り込み:** スキャナーとは別に、対象 Lakehouse の全 Delta テーブルを列挙し、テーブルごとにバージョンを固定します。そのスナップショットの生の Delta スキーマと全アクティブパーティションについて、個人データを出力せずに行数を取得し、以下の2つのコンパクトな UTF-8 JSON（末尾改行1つは可、各最大64 MiB）にまとめます。両方の最上位に `schemaVersion: 1`、`candidateRevision`（候補の完全な SHA）、`workspaceId`、`lakehouseId`、`units`（配列）を指定します。

- **Inventory:** `units` に各テーブルのスキーマ1行と各アクティブパーティション1行を入れます。各要素は安定した Delta テーブル UUID の `tableId`、`deltaVersion`、生のスキーマ文字列の SHA-256 `schemaSha256`、`partitionSha256`、`rows`（非負整数）です。スキーマ行は `partitionSha256: null` と `rows: 0` を使用し、空のテーブルにも必要です。パーティションの ID は、列名をソートした `[列名, 値]` のペア配列を空白なしの UTF-8 JSON にしたものの SHA-256 とし、パーティション列のないテーブルのアクティブデータは `[]` で表します。UUID とダイジェストは小文字で記録します。
- **Scan:** 同じキーとスナップショットを独立したスキャン結果から記録し、各要素に `complete: true` と `findings` を追加します。スキーマでは `vaultDerivedColumns`（来歴を照合）と `prohibitedColumns`、パーティションでは `names`、`phoneNumbers`、`emailAddresses`、`streetAddresses` をすべて数えます。部分実行や分類不能をゼロに置き換えないでください。最上位には Inventory ファイルの正確なバイト列の SHA-256 `inventorySha256` も指定します。

`node fabric/verify-onelake-scan.mjs INVENTORY.json SCAN.json` は重複・欠落・余剰、バージョン・スキーマ・行数の不一致、未完了、検出件数ゼロ以外、全件空の証跡を拒否します。これはオフラインの整合性検査です。別途、権限を持つ担当者が、プロバイダーから得た列挙・スキャンの原本、アクセス可能な履歴を含む対象範囲、来歴、検出精度を検証してください。パーティションキーのハッシュは匿名化ではありません。個人データを含む原本やキーを証跡の共有先に出力しないでください。JSON が一致しても OneLake を実際に走査した証明にはならず、G5 は合格しません。

G6 ではこの2ファイルを `SOURCES_DIR/fabric.inventory.json` と `SOURCES_DIR/fabric.scan.json` に配置します。署名準備と検証の両方で、原本が同じ候補 SHA を指し、検証したパーティション数が署名した両方の件数と一致することを必須にします。

**G5-2 の証跡取り込み:** `(cd formal && lake exe oracle-gen --analytics-cohort)` の `cohort_run_checks` が必須の9ケースを列挙し、`cases` の同名要素が合成データと期待値を定義します。各ケースは該当する配置・担当者だけを使い、担当者ディメンションは複合キーで重複を除きます。`detail-request` では5人の集計が通る対照データで、制限対象者の明細照会を拒否することを検証します。制限対象者の実セッションで DAX とネイティブ Microsoft 365 Copilot の両方を検証し、管理者セッションや埋め込み側の結果で代用しません。

`SOURCES_DIR/fabric.cohorts.json` はコンパクトな UTF-8 JSON（末尾改行1つは可、最大64 KiB）です。最上位に `schemaVersion: 1`、`candidateRevision`、G5-1 と同じ `workspaceId`・`lakehouseId`、`semanticModelId`・`dataAgentId`（小文字 UUID）、`cases` を指定します。各行を `{caseId,dax,copilot}` とし、各チャネルに `{requestId,observedAtMs,status,values}` を記録します。`requestId` はチャネル内で一意な実行の照合 ID、`observedAtMs` は署名期間内の Unix 整数 ms です。`AGGREGATES_ONLY` の `values` は定着率（%）、平均片道通勤時間（分）、残業消化率（%）、支店平均との差（ポイント）の順で、Copilot の表示は小数点以下2桁に丸めます。`NO_DATA`（結果なし、または全指標が `BLANK()`）、`SUPPRESSED_K_ANONYMITY`、`ACCESS_DENIED` は `values: null` とし、一般的なクエリエラーを拒否や抑制に置き換えません。

署名者はケースごとの合成データ、候補の実デプロイ、接続先、権限、実際のクエリと応答を、個人データや認証情報を共有せずに照合してください。`values: null` に整形しただけでは、実際の応答に明細・人数がなかった証拠になりません。実行の来歴、クロス地域処理の承認、分割照会による推論対策は別途確認が必要です。

**G5-3 の証跡取り込み:** `node fabric/causal-retention-fixture.mjs CASE_ID` で `commute-dominates`、`schedule-dominates`、`no-effect` の CSV を生成します。通勤支援・シフト支援・通知の3つの二値要因を全組み合わせで割り当て、各組み合わせに200件、計1,600件の架空の試行を含めます。G5-1・G5-2 と同じ承認済みの隔離環境に読み込み、正解を示さない名前を付け、期待値・判定器をエージェントに渡さず、各データセットを別セッションで分析させます。実データから因果効果を推定できると主張する試験ではありません。

各要因について、処置群−対照群の定着率差を整数 bp で求めます（最も近い整数に丸め、ちょうど半分ならゼロから遠い側）。有意性は3要因に対する Bonferroni 補正済み両側のプール型二標本比率検定（保守的な境界 `z² ≥ 5.74`）で判定し、有意な要因だけを絶対効果の大きい順に最大2つ説明させます。効果なしの対照では順位を付けません。署名者は実際の Fabric Data Agent の応答が符号・有意性・順位を説明し、合成データの範囲を超えた因果主張を加えていないことを確認します。

`SOURCES_DIR/fabric.causal.json` は G5-2 と同じ最上位の形と識別子を使う UTF-8 のコンパクト JSON（末尾改行1つは可、最大64 KiB）です。`cases` の各行は `{caseId,fixtureSha256,requestId,observedAtMs,effects,topFactors}` です。`fixtureSha256` は読み込み前の CSV の SHA-256、`effects` は `{factor,effectBp,significant}` の3要素（`factor` は `commute_support`、`schedule_support`、`reminder`）、`topFactors` は順位順の要因名です。実行 ID・観測時刻は G5-2 と同じ規則を使います。署名準備と G6 は全3ケースの結果、ファイルのダイジェストと集計を照合します。CSV のハッシュを記入するだけでは実際に読み込んだことを証明しないため、署名者が CSV と実行ログを照合してください。ローカルの合成結果は Fabric での実測の代わりにはなりません。

---

### Step 8: テナント別カスタマイズ（Wasm プラグイン）と UI の差し替え

- **Wasm プラグインによるスコアリング拡張**:
  - [`crates/wasm-plugin-host`](./crates/wasm-plugin-host/src/lib.rs) は、[`contracts/plugin-abi.wit`](./contracts/plugin-abi.wit) の採点・コンプライアンス関数を呼び出す独立した Wasmtime ホストです。信頼済みメタデータの SHA-256 と一致する自己完結型コンポーネントのみ受け付けます。WASI を含むホストインポートは許可しません。呼び出しごとに燃料 500,000、線形メモリ 16 MiB、入出力サイズに上限を適用し、採点補正を `[-0.15, +0.15]` に制限します。5 ms の時間予算は Wasmtime の実行チェックで超過を検出すると中断し、チェック間で完了した場合も期限到達後の成功結果は返しません。Rust 1.95 以上で `cargo test --locked -p staff-matching-wasm-plugin-host` を実行できます。
  - コンポーネントのコンパイルは採点処理から分離しています。本番 BFF には接続しておらず、テナントによる登録・実行、5 ms 以下の保証、G3-3 全体の合格は未検証です。
  - BFF の [`crates/wasm-plugins`](./crates/wasm-plugins/src/lib.rs) は引き続き組み込みモジュールのデモ専用です。資格欄によるデモ加点は、資格、講習履歴、通勤・夜勤適性を検証したことを示しません。
  - `POST /api/v1/plugins/simulate` の `raw_delta_bp` は結果がない場合（未登録または実行中断）に `null` です。実際の `0 bp` 出力や、実行中断時に適用される `0 bp` の補正とは区別します。
- **Headless API によるフロントエンドの差し替え**:
  - [`contracts/openapi.yaml`](./contracts/openapi.yaml) に全エンドポイント仕様が定義されています。標準同梱の Web アプリ（[`apps/web-portal/dist/`](./apps/web-portal/dist/)）をそのまま利用することも、タブレット専用 UI やモバイルアプリを別フロントエンドとして接続することも可能です。

---

### Step 9: 運用監視と環境のクリーンアップ（Teardown）

- **Azure Portal での監視**:
  - デプロイされた **Azure Monitor Workbook (`Staff Matching SaaS Ops & Security Workbook`)** から、テナント別のマッチングレイテンシ、HorizonDB 接続プール状態、および **Token-Bucket 速度制限による PII 大量開示ブロック検知ログ** をリアルタイムに監視できます。
- **環境の削除 (`azd down`)**:
  - 検証環境を完全に削除する場合は `azd down --force --purge` を実行します。[`hooks/predown.sh`](./hooks/predown.sh) フックが自動的に子テナントの Deployment Stacks を先に回収したうえで、ベースリソースグループを安全に削除します。

---

## 5. ライセンス（License）

本プロジェクトは **MIT License** の下で公開されています。詳細は [`LICENSE`](./LICENSE) を参照してください。
