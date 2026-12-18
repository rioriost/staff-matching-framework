use staff_matching_domain::{
    mandatory_azure_tags, DemoTenantStackStatus, EmploymentEvaluation, EmploymentRecord,
    IsolationMode, JobRequisition, OperatorWeights, StaffEvidenceRecord, StaffProfile,
    TenantSummary, UnmaskedClassAPii, UnmaskedClassBPii, WorksiteInfo,
};
use std::collections::BTreeMap;

pub const TENANT_1_ID: &str = "11111111-1111-1111-1111-111111111111";
pub const TENANT_2_ID: &str = "22222222-2222-2222-2222-222222222222";
pub const TENANT_3_ID: &str = "33333333-3333-3333-3333-333333333333";
pub const TENANT_4_ID: &str = "44444444-4444-4444-4444-444444444444";
pub const TENANT_5_ID: &str = "55555555-5555-5555-5555-555555555555";

pub const JOBS_PER_TENANT: usize = 1000;
pub const STAFF_PER_TENANT: usize = 500;

struct StationSeed {
    code: &'static str,
    name: &'static str,
    prefecture: &'static str,
    area_label: &'static str,
    address_prefix: &'static str,
    lat: f64,
    lon: f64,
}

const STATIONS: &[StationSeed] = &[
    StationSeed {
        code: "ST-TYO-001",
        name: "東京",
        prefecture: "東京都",
        area_label: "東京都千代田区・丸の内/大手町エリア",
        address_prefix: "東京都千代田区丸の内",
        lat: 35.681236,
        lon: 139.767125,
    },
    StationSeed {
        code: "ST-TYO-002",
        name: "新宿",
        prefecture: "東京都",
        area_label: "東京都新宿区・西新宿エリア",
        address_prefix: "東京都新宿区西新宿",
        lat: 35.689592,
        lon: 139.700413,
    },
    StationSeed {
        code: "ST-TYO-003",
        name: "渋谷",
        prefecture: "東京都",
        area_label: "東京都渋谷区・渋谷/恵比寿エリア",
        address_prefix: "東京都渋谷区渋谷",
        lat: 35.658034,
        lon: 139.701636,
    },
    StationSeed {
        code: "ST-TYO-004",
        name: "品川",
        prefecture: "東京都",
        area_label: "東京都港区・港南/品川インターシティエリア",
        address_prefix: "東京都港区港南",
        lat: 35.628471,
        lon: 139.738760,
    },
    StationSeed {
        code: "ST-TYO-005",
        name: "六本木",
        prefecture: "東京都",
        area_label: "東京都港区・六本木/虎ノ門エリア",
        address_prefix: "東京都港区六本木",
        lat: 35.662836,
        lon: 139.731443,
    },
    StationSeed {
        code: "ST-TYO-006",
        name: "池袋",
        prefecture: "東京都",
        area_label: "東京都豊島区・東池袋エリア",
        address_prefix: "東京都豊島区東池袋",
        lat: 35.729503,
        lon: 139.710900,
    },
    StationSeed {
        code: "ST-KAN-001",
        name: "横浜",
        prefecture: "神奈川県",
        area_label: "神奈川県横浜市西区・みなとみらいエリア",
        address_prefix: "神奈川県横浜市西区みなとみらい",
        lat: 35.465786,
        lon: 139.622313,
    },
    StationSeed {
        code: "ST-OSA-001",
        name: "梅田",
        prefecture: "大阪府",
        area_label: "大阪府大阪市北区・梅田/中之島エリア",
        address_prefix: "大阪府大阪市北区梅田",
        lat: 34.702485,
        lon: 135.495951,
    },
];

struct OccupationTemplate {
    isco_code: &'static str,
    isco_label_ja: &'static str,
    job_titles: &'static [&'static str],
    clients: &'static [(&'static str, &'static str, &'static str)],
    skills: &'static [&'static str],
    qualifications: &'static [&'static str],
    duties_template: &'static str,
    base_hourly_yen: u32,
    base_charge_yen: u32,
    embedding: [f64; 8],
}

/// Realistic Japanese job portal categories modeled after Rikunabi Dispatch / Persol Tempstaff / En Dispatch / Mynavi Staff
const OCCUPATION_TEMPLATES: &[OccupationTemplate] = &[
    OccupationTemplate {
        isco_code: "ISCO-2512",
        isco_label_ja: "ソフトウェア開発技術者",
        job_titles: &[
            "【大手フィンテック】Go / TypeScript 決済マイクロサービスAPI開発（週3リモート可）",
            "【メガバンクDX】React / Next.js 法人向け融資ポータルフロントエンド刷新",
            "【クラウドSaaS】Python / FastAPI 生成AI・RAGナレッジ検索バックエンド開発",
            "【大手ECサイト】Java / Spring Boot 注文・在庫管理基盤モダナイゼーション",
            "【モビリティDX】C# / .NET 8 コネクテッドカー遠隔診断クラウドAPI開発",
        ],
        clients: &[
            ("cli-it-01", "メトロポリタンデジタル株式会社", "丸の内テックタワー 19F DX開発本部"),
            ("cli-it-02", "ネクストクラウド証券株式会社", "六本木フィナンシャルゲート 22F システム統括部"),
            ("cli-it-03", "日本リテールAIプラットフォーム株式会社", "渋谷ストリームスクエア 15F プロダクト開発部"),
        ],
        skills: &["TypeScript", "React", "Go", "Python", "FastAPI", "Azure", "PostgreSQL", "Docker", "GitHub Actions"],
        qualifications: &["応用情報技術者", "Azure Developer Associate", "AWS Solutions Architect Associate"],
        duties_template: "アジャイル開発チームにおけるWebアプリケーション・APIマイクロサービスの設計・実装・単体テスト・コードレビュー業務（GitHub / CI/CD環境、週2〜3日リモート併用）。",
        base_hourly_yen: 3150,
        base_charge_yen: 4450,
        embedding: [0.90, 0.87, 0.80, 0.82, 0.89, 0.38, 0.32, 0.81],
    },
    OccupationTemplate {
        isco_code: "ISCO-2511",
        isco_label_ja: "データサイエンティスト・BIエンジニア",
        job_titles: &[
            "【大手流通グループ】Microsoft Fabric / Power BI 全社需要予測データマート構築",
            "【デジタル広告】Python / SQL / BigQuery 顧客LTV・離脱予測モデル開発",
            "【総合商社DX】Snowflake / dbt / Tableau グローバルサプライチェーン可視化",
            "【大手通信】Azure OpenAI / Fabric IQ 社内データ分析アシスタント構築",
        ],
        clients: &[
            ("cli-bi-01", "グローバルリテールアナリティクス株式会社", "品川シーズンテラス 14F データ戦略室"),
            ("cli-bi-02", "丸の内データインテリジェンス株式会社", "大手町プレイスタワー 20F AI推進部"),
        ],
        skills: &["Python", "SQL", "Microsoft Fabric", "Power BI", "Tableau", "Snowflake", "dbt", "統計解析"],
        qualifications: &["統計検定2級", "Fabric Analytics Engineer Associate", "G検定"],
        duties_template: "データウェアハウス（Microsoft Fabric / Snowflake）上のETLパイプライン整備、BIダッシュボード設計、および事業部門向けKPI分析レポート作成。",
        base_hourly_yen: 3100,
        base_charge_yen: 4400,
        embedding: [0.85, 0.90, 0.82, 0.79, 0.86, 0.42, 0.36, 0.80],
    },
    OccupationTemplate {
        isco_code: "ISCO-2522",
        isco_label_ja: "クラウドインフラ・ネットワーク・SRE",
        job_titles: &[
            "【金融SOC】Microsoft Sentinel / Entra ID ゼロトラスト監視・セキュリティ運用",
            "【大手製造業】Azure Kubernetes Service / Bicep / Terraform クラウド基盤SRE",
            "【グローバル通信】Cisco / Fortigate 拠点間SD-WAN・クラウドネットワーク設計構築",
            "【医療クラウド】Linux / PostgreSQL / Azure Monitor ミッションクリティカル基盤運用",
        ],
        clients: &[
            ("cli-inf-01", "首都圏クラウドセキュリティ株式会社", "西新宿プライムタワー 26F クラウド基盤統括部"),
            ("cli-inf-02", "ベイエリア通信インフラ株式会社", "みなとみらいセンタービル 17F SRE推進部"),
        ],
        skills: &["Azure", "Kubernetes", "Terraform", "Bicep", "Linux", "Entra ID", "Microsoft Sentinel", "Cisco"],
        qualifications: &["Azure Administrator Associate (AZ-104)", "Azure Security Engineer Associate", "CCNA", "LPIC-2"],
        duties_template: "マルチテナントクラウド基盤のIaC（Bicep / Terraform）構成管理、死活・パフォーマンス監視、セキュリティアラート一次切り分けおよび定常変更作業。",
        base_hourly_yen: 2900,
        base_charge_yen: 4100,
        embedding: [0.80, 0.77, 0.91, 0.83, 0.80, 0.48, 0.38, 0.87],
    },
    OccupationTemplate {
        isco_code: "ISCO-4110",
        isco_label_ja: "一般事務・営業事務・受発注管理",
        job_titles: &[
            "【大手総合商社】SAP受発注入力・納期調整・営業アシスタント事務（残業月10h以内）",
            "【大手食品メーカー】専用システム受発注・請求書チェック・電話メール対応（17:30定時）",
            "【外資系IT企業】Salesforce契約データ入力・見積書作成・部門アシスタント（週2在宅）",
            "【大手不動産グループ】契約書ファイリング・Excel集計・来客応対（未経験歓迎・研修充実）",
        ],
        clients: &[
            ("cli-ofc-01", "丸の内マテリアル通商株式会社", "丸の内ビルディング 11F 営業第一本部"),
            ("cli-ofc-02", "東京ライフスタイルフーズ株式会社", "品川イーストワンタワー 9F 営業管理部"),
            ("cli-ofc-03", "パシフィッククラウドジャパン株式会社", "六本木ヒルズ森タワー 28F パートナー営業部"),
        ],
        skills: &["Excel(VLOOKUP・ピボットテーブル)", "Word", "PowerPoint", "SAP S/4HANA 受発注", "Salesforce", "見積・請求書作成", "納期調整"],
        qualifications: &["MOS Excel Expert", "日商簿記3級", "秘書検定2級"],
        duties_template: "営業部門における専用システム（SAP / Salesforce）への受注データ入力、出荷・納期確認、見積書・請求書の発行補助、Excelによる週次売上集計業務。",
        base_hourly_yen: 1850,
        base_charge_yen: 2600,
        embedding: [0.35, 0.40, 0.32, 0.92, 0.45, 0.94, 0.89, 0.40],
    },
    OccupationTemplate {
        isco_code: "ISCO-3313",
        isco_label_ja: "経理・財務・決算・英文経理",
        job_titles: &[
            "【東証プライム上場】月次・年次決算補助・仕訳入力・売掛買掛管理（SAP FI / 勘定奉行）",
            "【外資系製薬メーカー】英文経理・AP/AR債権債務管理・US-GAAP本社レポーティング",
            "【急成長SaaS企業】freee / マネーフォワード クラウド経理・インボイス対応（週3在宅）",
            "【大手ホールディングス】シェアードサービスセンター 固定資産・連結決算サポート",
        ],
        clients: &[
            ("cli-acc-01", "日本プライムホールディングス株式会社", "大手町フィナンシャルシティ 16F 経理財務部"),
            ("cli-acc-02", "ヘルヴェティア・ファーマ株式会社", "虎ノ門タワーズ 18F ファイナンス部門"),
        ],
        skills: &["月次・年次決算", "仕訳計上", "売掛・買掛金管理", "インボイス制度対応", "SAP FI", "勘定奉行", "固定資産管理"],
        qualifications: &["日商簿記2級", "日商簿記1級", "FASS検定B以上", "TOEIC 750以上"],
        duties_template: "経理部門における日次・月次仕訳入力、請求書照合（インボイス適格確認）、売掛金消込、買掛金支払データ作成、および四半期・年次決算の補助業務。",
        base_hourly_yen: 2150,
        base_charge_yen: 3000,
        embedding: [0.40, 0.44, 0.36, 0.94, 0.50, 0.92, 0.88, 0.45],
    },
    OccupationTemplate {
        isco_code: "ISCO-3331",
        isco_label_ja: "貿易事務・国際物流・通関手配",
        job_titles: &[
            "【大手海運・フォワーダー】輸出入B/L・インボイス作成・乙仲通関手配（英語活かせる）",
            "【外資系医療機器】輸入コレポン・L/C決済・保税倉庫在庫コントロール業務",
            "【総合化学メーカー】アジア・北米向け機能材輸出船積書類作成・SAP SD/MM登録",
        ],
        clients: &[
            ("cli-trd-01", "丸の内グローバル通商株式会社", "丸の内グローバルビル 12F 国際物流本部"),
            ("cli-trd-02", "オーシャンエクスプレス物流株式会社", "品川インターシティ 8F 国際フレイト部"),
        ],
        skills: &["輸出入船積書類(I/V・P/L・B/L)", "L/C決済", "英文コレポン", "通関手配", "SAP SD/MM", "NACCS"],
        qualifications: &["貿易実務検定B級", "TOEIC 800以上", "通関士"],
        duties_template: "海外現地法人・サプライヤーとの英文メール（コレポン）による出荷調整、Invoice / Packing List / B/L の作成・チェック、通関業者への手配指示およびSAP入力。",
        base_hourly_yen: 2100,
        base_charge_yen: 2950,
        embedding: [0.36, 0.41, 0.33, 0.93, 0.46, 0.95, 0.90, 0.41],
    },
    OccupationTemplate {
        isco_code: "ISCO-4416",
        isco_label_ja: "人事労務・採用アシスタント・法務事務",
        job_titles: &[
            "【大手ITグループ】社会保険手続・勤怠給与計算（SmartHR / 奉行）・年末調整BPO",
            "【外資系コンサル】中途・新卒採用オペレーション・面接日程調整・エージェント連携",
            "【上場企業法務】NDA・業務委託・派遣個別契約書リーガルチェック補助・電子契約管理",
        ],
        clients: &[
            ("cli-hr-01", "東京ヒューマンキャピタルBPO株式会社", "新宿センタービル 21F 人事シェアード部"),
            ("cli-hr-02", "グローバルストラテジー・パートナーズ", "六本木アークヒルズ 19F タレントアクイジション部"),
        ],
        skills: &["社会保険・雇用保険手続", "給与計算・勤怠管理", "SmartHR", "採用日程調整", "契約書管理(CloudSign)", "労働者派遣法実務"],
        qualifications: &["衛生管理者(第1種)", "ビジネス実務法務検定2級", "社会保険労務士試験合格"],
        duties_template: "人事・総務・法務部門における入退社手続（SmartHR）、社会保険算定・月額変更届の作成補助、勤怠データ集計、または採用候補者の面接調整・電子契約締結管理。",
        base_hourly_yen: 2000,
        base_charge_yen: 2800,
        embedding: [0.38, 0.42, 0.35, 0.90, 0.48, 0.91, 0.87, 0.44],
    },
    OccupationTemplate {
        isco_code: "ISCO-2221",
        isco_label_ja: "正看護師・治験CRC・健診看護（紹介予定派遣）",
        job_titles: &[
            "【紹介予定派遣】高度救命救急・ICU病棟 正看護師（6ヶ月後常勤登用・電子カルテ）",
            "【紹介予定派遣・日勤のみ】大学病院 外来・内視鏡センター 正看護師（土日祝休）",
            "【大手CRO・治験】オンコロジー・希少疾患領域 治験コーディネーター（CRC）",
            "【紹介予定派遣】健診クリニック 人間ドック採血・心電図・保健指導（残業ほぼなし）",
        ],
        clients: &[
            ("cli-med-01", "慶應みらい総合医療センター", "新宿医療センター中央棟 4F 看護部"),
            ("cli-med-02", "東京ベイサイド健診クリニック", "品川メディカルモール 5F 予防医療センター"),
        ],
        skills: &["ICU・救急看護", "電子カルテ運用", "採血・静脈注射", "内視鏡介助", "バイタル管理", "治験CRC被験者対応"],
        qualifications: &["正看護師", "BLS/ACLS", "救急看護認定"],
        duties_template: "紹介予定派遣（6ヶ月派遣後に常勤正職員登用）における病棟・外来・健診看護業務全般（バイタル測定、採血・点滴、電子カルテ記録、医師診療介助）。",
        base_hourly_yen: 2650,
        base_charge_yen: 3750,
        embedding: [0.31, 0.34, 0.41, 0.51, 0.31, 0.91, 0.95, 0.90],
    },
    OccupationTemplate {
        isco_code: "ISCO-2262",
        isco_label_ja: "薬剤師・医薬品情報（DI）・PV安全性管理",
        job_titles: &[
            "【紹介予定派遣】総合病院門前薬局 調剤・服薬指導・在宅訪問薬剤師（高時給）",
            "【外資系製薬メーカー】学術DI（医薬品情報）問い合わせ対応・資材審査業務",
            "【大手製薬PV】医薬品安全性情報（有害事象・ICSR）評価・PMDA報告データ作成",
        ],
        clients: &[
            ("cli-pha-01", "みらいファーマシー東京本店", "新宿メディカルプラザ 1F 調剤薬局"),
            ("cli-pha-02", "ノヴァ・バイオファーマ株式会社", "日本橋ライフサイエンスビル 10F 安全性情報部"),
        ],
        skills: &["処方監査・調剤", "服薬指導・電子薬歴", "医薬品情報(DI)回答作成", "安全性情報(PV/ICSR)評価", "英語医学文献読解"],
        qualifications: &["薬剤師", "認定薬剤師", "TOEIC 700以上"],
        duties_template: "処方箋に基づく調剤・監査・服薬指導、または製薬企業における医療従事者向け学術情報（DI）提供・有害事象（PV）症例データ評価業務。",
        base_hourly_yen: 3300,
        base_charge_yen: 4600,
        embedding: [0.34, 0.38, 0.43, 0.55, 0.35, 0.89, 0.94, 0.88],
    },
    OccupationTemplate {
        isco_code: "ISCO-3118",
        isco_label_ja: "機械3D-CAD設計・建築BIMオペレーター",
        job_titles: &[
            "【大手自動車サプライヤー】CATIA V5 / SolidWorks EVバッテリー筐体3D-CAD設計",
            "【スーパーゼネコン】Revit / AutoCAD 都心再開発ビルBIMモデリング・施工図作成",
            "【半導体製造装置】AutoCAD / Inventor 精密ウェハ搬送機構の図面修正・BOM登録",
        ],
        clients: &[
            ("cli-cad-01", "関西モビリティエンジニアリング株式会社", "横浜テクノパーク 7F EV筐体設計部"),
            ("cli-cad-02", "メトロポリタン建設コンサルタント株式会社", "新宿アイランドタワー 16F BIM推進室"),
        ],
        skills: &["AutoCAD", "SolidWorks", "CATIA V5", "Revit(BIM)", "機械製図・公差解析", "BOM部品表管理"],
        qualifications: &["CAD利用技術者試験1級", "機械設計技術者2級", "2級建築士"],
        duties_template: "3D-CAD（SolidWorks / CATIA V5 / Revit）およびAutoCADを用いた製品・建築設備のモデリング、詳細図・組立図の作成、設計変更に伴うBOMデータ更新業務。",
        base_hourly_yen: 2450,
        base_charge_yen: 3450,
        embedding: [0.68, 0.62, 0.75, 0.70, 0.72, 0.65, 0.58, 0.74],
    },
    OccupationTemplate {
        isco_code: "ISCO-3116",
        isco_label_ja: "研究開発・化学機器分析・品質管理（QC/QA）",
        job_titles: &[
            "【大手化学メーカー研究所】HPLC・GC-MSを用いた機能性高分子材料の機器分析・物性評価",
            "【医薬品製造所】GMP準拠 原薬・製剤の理化学試験・安定性試験（QC/QA）",
            "【化粧品・食品R&D】成分分析・微生物検査・エビデンス試験データ集計（残業少なめ）",
        ],
        clients: &[
            ("cli-qc-01", "日本アドバンストマテリアルズ研究所", "みなとみらいリサーチセンター 6F 分析評価部"),
            ("cli-qc-02", "関西ファインケミカル株式会社", "梅田イノベーションタワー 12F 品質保証部"),
        ],
        skills: &["HPLC(高速液体クロマトグラフィー)", "GC-MS", "GMP/GLP準拠試験", "滴定・分光分析", "試験成績書作成", "Excel統計処理"],
        qualifications: &["危険物取扱者(乙種4類)", "毒物劇物取扱責任者", "有機溶剤作業主任者"],
        duties_template: "研究所・品質管理部門におけるHPLC / GC-MS等の分析機器を用いたサンプル前処理・測定、GMP手順書に基づく理化学試験、および試験成績書の作成業務。",
        base_hourly_yen: 2250,
        base_charge_yen: 3150,
        embedding: [0.62, 0.58, 0.70, 0.68, 0.66, 0.72, 0.68, 0.71],
    },
    OccupationTemplate {
        isco_code: "ISCO-2431",
        isco_label_ja: "Webマーケティング・UI/UXデザイン・カスタマーサクセス",
        job_titles: &[
            "【大手SaaSプロダクト】Figma / デザインシステム BtoB WebアプリUI/UXデザイナー",
            "【大手EC・D2C】Google/SNS広告運用・GA4/Looker Studio CVR改善Webマーケター",
            "【エンタープライズSaaS】法人導入オンボーディング・利活用支援カスタマーサクセス",
            "【ITメディア】SEOコンテンツディレクション・CRMメルマガ施策・MAツール運用",
        ],
        clients: &[
            ("cli-mkt-01", "ネクストジェン・クラウドデザイン株式会社", "渋谷スクランブルスクエア 27F グロース推進部"),
            ("cli-mkt-02", "東京デジタルコマース株式会社", "六本木ゲートタワー 14F デジタルマーケティング部"),
        ],
        skills: &["Figma", "UI/UXデザイン", "Google Analytics 4 (GA4)", "Web広告運用", "SEO/CRM", "カスタマーサクセス", "HubSpot / Salesforce"],
        qualifications: &["ウェブデザイン技能検定2級", "Googleアナリティクス認定資格", "Salesforce認定アドミニストレーター"],
        duties_template: "デジタルプロダクトのUI/UXデザイン（Figma）、GA4 / BIツールを用いたファネル分析・Web広告運用改善、または法人顧客向けオンボーディング・定着支援業務。",
        base_hourly_yen: 2550,
        base_charge_yen: 3600,
        embedding: [0.76, 0.84, 0.68, 0.80, 0.78, 0.60, 0.52, 0.69],
    },
];

const LAST_NAMES: &[(&str, &str, &str)] = &[
    ("佐藤", "サトウ", "佐*"),
    ("鈴木", "スズキ", "鈴*"),
    ("高橋", "タカハシ", "高*"),
    ("田中", "タナカ", "田*"),
    ("伊藤", "イトウ", "伊*"),
    ("渡辺", "ワタナベ", "渡*"),
    ("山本", "ヤマモト", "山*"),
    ("中村", "ナカムラ", "中*"),
    ("小林", "コバヤシ", "小*"),
    ("加藤", "カトウ", "加*"),
    ("吉田", "ヨシダ", "吉*"),
    ("山田", "ヤマダ", "山*"),
    ("佐々木", "ササキ", "佐*"),
    ("山口", "ヤマグチ", "山*"),
    ("松本", "マツモト", "松*"),
    ("井上", "イノウエ", "井*"),
    ("木村", "キムラ", "木*"),
    ("林", "ハヤシ", "林*"),
    ("斎藤", "サイトウ", "斎*"),
    ("清水", "シミズ", "清*"),
];

const FIRST_NAMES: &[(&str, &str)] = &[
    ("陽葵", "ヒマリ"),
    ("蓮", "レン"),
    ("凛", "リン"),
    ("湊", "ミナト"),
    ("結衣", "ユイ"),
    ("樹", "イツキ"),
    ("葵", "アオイ"),
    ("大和", "ヤマト"),
    ("紬", "ツムギ"),
    ("悠真", "ユウマ"),
    ("美咲", "ミサキ"),
    ("健太", "ケンタ"),
    ("彩乃", "アヤノ"),
    ("翔太", "ショウタ"),
    ("舞", "マイ"),
    ("大輔", "ダイスケ"),
    ("真由美", "マユミ"),
    ("拓海", "タクミ"),
    ("恵美", "エミ"),
    ("直樹", "ナオキ"),
];

pub fn build_five_tenants() -> Vec<TenantSummary> {
    vec![
        TenantSummary {
            tenant_id: TENANT_1_ID.into(),
            tenant_slug: "tokyo-staffing".into(),
            display_name: "東京エキスパート派遣株式会社".into(),
            tier: "Enterprise".into(),
            isolation_mode: IsolationMode::SharedPoolRls,
            stamp_id: None,
            stack_name: "stack-tenant-tokyo-staffing".into(),
            stack_status: DemoTenantStackStatus::DemoFixture,
            active_staff_count: STAFF_PER_TENANT,
            open_jobs_count: JOBS_PER_TENANT,
            enabled_plugins: vec!["it-cloud-cert-accelerator".into()],
            tags: mandatory_azure_tags("tokyo-staffing", IsolationMode::SharedPoolRls),
        },
        TenantSummary {
            tenant_id: TENANT_2_ID.into(),
            tenant_slug: "mirai-med-staff".into(),
            display_name: "みらいメディカルスタッフ株式会社".into(),
            tier: "DedicatedStamp".into(),
            isolation_mode: IsolationMode::DeploymentStamp,
            stamp_id: Some("stamp-jpe-01".into()),
            stack_name: "stack-tenant-mirai-med-staff".into(),
            stack_status: DemoTenantStackStatus::DemoFixture,
            active_staff_count: STAFF_PER_TENANT,
            open_jobs_count: JOBS_PER_TENANT,
            enabled_plugins: vec!["nursing-night-shift-bonus".into()],
            tags: mandatory_azure_tags("mirai-med-staff", IsolationMode::DeploymentStamp),
        },
        TenantSummary {
            tenant_id: TENANT_3_ID.into(),
            tenant_slug: "kansai-mfg-staff".into(),
            display_name: "関西ものづくりキャリア株式会社".into(),
            tier: "Enterprise".into(),
            isolation_mode: IsolationMode::SharedPoolRls,
            stamp_id: None,
            stack_name: "stack-tenant-kansai-mfg-staff".into(),
            stack_status: DemoTenantStackStatus::DemoFixture,
            active_staff_count: STAFF_PER_TENANT,
            open_jobs_count: JOBS_PER_TENANT,
            enabled_plugins: vec!["it-cloud-cert-accelerator".into()],
            tags: mandatory_azure_tags("kansai-mfg-staff", IsolationMode::SharedPoolRls),
        },
        TenantSummary {
            tenant_id: TENANT_4_ID.into(),
            tenant_slug: "nextgen-digital".into(),
            display_name: "ネクストジェン・デジタル派遣株式会社".into(),
            tier: "DedicatedStamp".into(),
            isolation_mode: IsolationMode::DeploymentStamp,
            stamp_id: Some("stamp-jpe-02".into()),
            stack_name: "stack-tenant-nextgen-digital".into(),
            stack_status: DemoTenantStackStatus::DemoFixture,
            active_staff_count: STAFF_PER_TENANT,
            open_jobs_count: JOBS_PER_TENANT,
            enabled_plugins: vec!["it-cloud-cert-accelerator".into()],
            tags: mandatory_azure_tags("nextgen-digital", IsolationMode::DeploymentStamp),
        },
        TenantSummary {
            tenant_id: TENANT_5_ID.into(),
            tenant_slug: "japan-fintech-bpo".into(),
            display_name: "日本フィンテック＆BPOスタッフ株式会社".into(),
            tier: "Enterprise".into(),
            isolation_mode: IsolationMode::SharedPoolRls,
            stamp_id: None,
            stack_name: "stack-tenant-japan-fintech-bpo".into(),
            stack_status: DemoTenantStackStatus::DemoFixture,
            active_staff_count: STAFF_PER_TENANT,
            open_jobs_count: JOBS_PER_TENANT,
            enabled_plugins: vec!["it-cloud-cert-accelerator".into()],
            tags: mandatory_azure_tags("japan-fintech-bpo", IsolationMode::SharedPoolRls),
        },
    ]
}

/// 5 operators per tenant × 5 tenants = 25 operators total
pub fn build_twenty_five_operators() -> BTreeMap<String, OperatorWeights> {
    let entries: Vec<OperatorWeights> = vec![
        // Tenant 1: 東京エキスパート派遣株式会社 (5名)
        OperatorWeights {
            tenant_id: TENANT_1_ID.into(),
            operator_id: "op-a".into(),
            operator_name: "佐藤 美咲（シニアコーディネーター・IT/DX担当 / 定着重視）".into(),
            weights_bp: [1650, 1850, 1800, 1300, 1900],
            feedback_count: 142,
            historical_6m_retention_pct: 94.2,
        },
        OperatorWeights {
            tenant_id: TENANT_1_ID.into(),
            operator_id: "op-b".into(),
            operator_name: "鈴木 健太（法人営業兼コーディネーター / 単価・スピード重視）".into(),
            weights_bp: [1750, 1200, 1050, 2250, 1150],
            feedback_count: 118,
            historical_6m_retention_pct: 78.4,
        },
        OperatorWeights {
            tenant_id: TENANT_1_ID.into(),
            operator_id: "op-c".into(),
            operator_name: "高橋 彩乃（オフィス・経理・貿易デスク / 資格・正確性重視）".into(),
            weights_bp: [1600, 2100, 1750, 1350, 1850],
            feedback_count: 96,
            historical_6m_retention_pct: 92.8,
        },
        OperatorWeights {
            tenant_id: TENANT_1_ID.into(),
            operator_id: "op-d".into(),
            operator_name: "田中 翔太（紹介予定派遣・ハイクラス専任 / 専門スキル重視）".into(),
            weights_bp: [2150, 1950, 1450, 1550, 1750],
            feedback_count: 84,
            historical_6m_retention_pct: 91.5,
        },
        OperatorWeights {
            tenant_id: TENANT_1_ID.into(),
            operator_id: "op-e".into(),
            operator_name: "伊藤 舞（ワークライフバランス・時短派遣担当 / 通勤・定着重視）".into(),
            weights_bp: [1450, 1550, 2200, 1200, 2100],
            feedback_count: 109,
            historical_6m_retention_pct: 95.6,
        },
        // Tenant 2: みらいメディカルスタッフ株式会社 (5名)
        OperatorWeights {
            tenant_id: TENANT_2_ID.into(),
            operator_id: "op-med-1".into(),
            operator_name: "高橋 由紀（救命救急・ICU紹介予定派遣デスク）".into(),
            weights_bp: [1700, 1900, 1850, 1200, 1950],
            feedback_count: 89,
            historical_6m_retention_pct: 95.1,
        },
        OperatorWeights {
            tenant_id: TENANT_2_ID.into(),
            operator_id: "op-med-2".into(),
            operator_name: "渡辺 誠一（大学病院・クリニック日勤看護担当）".into(),
            weights_bp: [1600, 1850, 2050, 1250, 1900],
            feedback_count: 74,
            historical_6m_retention_pct: 93.8,
        },
        OperatorWeights {
            tenant_id: TENANT_2_ID.into(),
            operator_id: "op-med-3".into(),
            operator_name: "小林 奈々（調剤薬局・製薬DI・PV薬剤師専任）".into(),
            weights_bp: [1850, 2150, 1650, 1400, 1800],
            feedback_count: 68,
            historical_6m_retention_pct: 94.4,
        },
        OperatorWeights {
            tenant_id: TENANT_2_ID.into(),
            operator_id: "op-med-4".into(),
            operator_name: "吉田 健一（製薬CRO・治験コーディネーターCRC担当）".into(),
            weights_bp: [1950, 2000, 1550, 1500, 1750],
            feedback_count: 55,
            historical_6m_retention_pct: 91.2,
        },
        OperatorWeights {
            tenant_id: TENANT_2_ID.into(),
            operator_id: "op-med-5".into(),
            operator_name: "中村 里奈（健診センター・医療事務・介護福祉担当）".into(),
            weights_bp: [1500, 1700, 2100, 1300, 1950],
            feedback_count: 81,
            historical_6m_retention_pct: 94.0,
        },
        // Tenant 3: 関西ものづくりキャリア株式会社 (5名)
        OperatorWeights {
            tenant_id: TENANT_3_ID.into(),
            operator_id: "op-mfg-1".into(),
            operator_name: "山本 剛（自動車・機械3D-CAD設計エンジニア担当）".into(),
            weights_bp: [2050, 1850, 1650, 1450, 1800],
            feedback_count: 92,
            historical_6m_retention_pct: 93.1,
        },
        OperatorWeights {
            tenant_id: TENANT_3_ID.into(),
            operator_id: "op-mfg-2".into(),
            operator_name: "松本 恵子（半導体装置・エレクトロニクス評価担当）".into(),
            weights_bp: [1950, 1900, 1700, 1500, 1750],
            feedback_count: 77,
            historical_6m_retention_pct: 91.9,
        },
        OperatorWeights {
            tenant_id: TENANT_3_ID.into(),
            operator_id: "op-mfg-3".into(),
            operator_name: "井上 大輔（化学機器分析・医薬品GMP品質管理担当）".into(),
            weights_bp: [1800, 2150, 1750, 1350, 1900],
            feedback_count: 64,
            historical_6m_retention_pct: 94.7,
        },
        OperatorWeights {
            tenant_id: TENANT_3_ID.into(),
            operator_id: "op-mfg-4".into(),
            operator_name: "木村 拓也（建築BIM・施工図CAD・プラント設計担当）".into(),
            weights_bp: [1900, 1800, 1600, 1650, 1700],
            feedback_count: 58,
            historical_6m_retention_pct: 89.8,
        },
        OperatorWeights {
            tenant_id: TENANT_3_ID.into(),
            operator_id: "op-mfg-5".into(),
            operator_name: "林 美穂（生産管理・購買・国際物流サプライチェーン担当）".into(),
            weights_bp: [1650, 1750, 1950, 1400, 1900],
            feedback_count: 71,
            historical_6m_retention_pct: 93.5,
        },
        // Tenant 4: ネクストジェン・デジタル派遣株式会社 (5名)
        OperatorWeights {
            tenant_id: TENANT_4_ID.into(),
            operator_id: "op-dig-1".into(),
            operator_name: "斎藤 蓮（Webマーケティング・デジタル広告運用担当）".into(),
            weights_bp: [1950, 1650, 1700, 1600, 1800],
            feedback_count: 83,
            historical_6m_retention_pct: 90.8,
        },
        OperatorWeights {
            tenant_id: TENANT_4_ID.into(),
            operator_id: "op-dig-2".into(),
            operator_name: "清水 結衣（UI/UXデザイン・プロダクトデザイン担当）".into(),
            weights_bp: [2100, 1750, 1800, 1400, 1850],
            feedback_count: 76,
            historical_6m_retention_pct: 93.4,
        },
        OperatorWeights {
            tenant_id: TENANT_4_ID.into(),
            operator_id: "op-dig-3".into(),
            operator_name: "山崎 翼（BtoB SaaS カスタマーサクセス・導入支援担当）".into(),
            weights_bp: [1750, 1800, 1750, 1500, 1950],
            feedback_count: 69,
            historical_6m_retention_pct: 94.1,
        },
        OperatorWeights {
            tenant_id: TENANT_4_ID.into(),
            operator_id: "op-dig-4".into(),
            operator_name: "森 遥香（データアナリスト・Microsoft Fabric BI担当）".into(),
            weights_bp: [2000, 1950, 1650, 1450, 1850],
            feedback_count: 62,
            historical_6m_retention_pct: 92.7,
        },
        OperatorWeights {
            tenant_id: TENANT_4_ID.into(),
            operator_id: "op-dig-5".into(),
            operator_name: "阿部 智也（クラウドフロントエンド・モバイルUI開発担当）".into(),
            weights_bp: [2050, 1850, 1600, 1550, 1750],
            feedback_count: 54,
            historical_6m_retention_pct: 91.0,
        },
        // Tenant 5: 日本フィンテック＆BPOスタッフ株式会社 (5名)
        OperatorWeights {
            tenant_id: TENANT_5_ID.into(),
            operator_id: "op-bpo-1".into(),
            operator_name: "池田 恵（上場企業 経理・財務・連結決算デスク）".into(),
            weights_bp: [1850, 2150, 1750, 1400, 1900],
            feedback_count: 95,
            historical_6m_retention_pct: 94.9,
        },
        OperatorWeights {
            tenant_id: TENANT_5_ID.into(),
            operator_id: "op-bpo-2".into(),
            operator_name: "橋本 駿（外資系金融・証券ミドルバックオフィス担当）".into(),
            weights_bp: [1950, 2050, 1600, 1650, 1800],
            feedback_count: 78,
            historical_6m_retention_pct: 91.6,
        },
        OperatorWeights {
            tenant_id: TENANT_5_ID.into(),
            operator_id: "op-bpo-3".into(),
            operator_name: "石川 真奈美（国際貿易・通関・グローバル購買BPO担当）".into(),
            weights_bp: [1800, 2000, 1850, 1450, 1900],
            feedback_count: 88,
            historical_6m_retention_pct: 93.9,
        },
        OperatorWeights {
            tenant_id: TENANT_5_ID.into(),
            operator_id: "op-bpo-4".into(),
            operator_name: "山下 浩二（人事労務・給与計算・社会保険BPO担当）".into(),
            weights_bp: [1700, 1950, 1900, 1350, 1950],
            feedback_count: 72,
            historical_6m_retention_pct: 94.5,
        },
        OperatorWeights {
            tenant_id: TENANT_5_ID.into(),
            operator_id: "op-bpo-5".into(),
            operator_name: "前田 沙織（法務コンプライアンス・英文セクレタリー担当）".into(),
            weights_bp: [1850, 1900, 1800, 1500, 1850],
            feedback_count: 66,
            historical_6m_retention_pct: 92.4,
        },
    ];

    let mut map = BTreeMap::new();
    for op in entries {
        map.insert(op.operator_id.clone(), op);
    }
    map
}

fn build_distance_map(work_station: &StationSeed) -> BTreeMap<String, f64> {
    let mut m = BTreeMap::new();
    for st in STATIONS {
        let dlat = (work_station.lat - st.lat) * 111.0;
        let dlon = (work_station.lon - st.lon) * 91.0;
        let dist = ((dlat * dlat + dlon * dlon).sqrt() + 1.1).min(42.0);
        m.insert(st.code.to_string(), (dist * 10.0).round() / 10.0);
    }
    m
}

/// Expands `staff` and `jobs` so that EVERY one of the 5 tenants has:
/// - `STAFF_PER_TENANT` (500) realistic staff profiles
/// - `JOBS_PER_TENANT` (1,000) realistic job requisitions
///
/// Keeps all core verified seed IDs (`stf-1001`..`stf-1005-conflict`, `stf-2001`,
/// `job-3001`..`job-3004-prohibited`, `job-4001`) at the front of their respective tenants.
pub fn expand_realistic_staff_and_jobs(
    mut staff: Vec<StaffProfile>,
    mut jobs: Vec<JobRequisition>,
) -> (Vec<StaffProfile>, Vec<JobRequisition>) {
    let tenant_configs: &[(&str, Option<&str>, &str, &[usize])] = &[
        (TENANT_1_ID, None, "TYO", &[0, 1, 2, 3, 4, 5, 6, 9, 10, 11]),
        (
            TENANT_2_ID,
            Some("stamp-jpe-01"),
            "MED",
            &[7, 8, 10, 3, 6, 1],
        ),
        (TENANT_3_ID, None, "MFG", &[9, 10, 2, 0, 5, 3]),
        (
            TENANT_4_ID,
            Some("stamp-jpe-02"),
            "DIG",
            &[11, 0, 1, 2, 3, 6],
        ),
        (TENANT_5_ID, None, "BPO", &[4, 5, 6, 3, 1, 0]),
    ];

    for (t_idx, &(tenant_id, stamp_id, code_prefix, preferred_occ_indices)) in
        tenant_configs.iter().enumerate()
    {
        let existing_staff_count = staff.iter().filter(|s| s.tenant_id == tenant_id).count();
        let needed_staff = STAFF_PER_TENANT.saturating_sub(existing_staff_count);

        for i in 0..needed_staff {
            let seq = existing_staff_count + i + 1;
            let occ_idx = preferred_occ_indices[(i + t_idx) % preferred_occ_indices.len()];
            let occ = &OCCUPATION_TEMPLATES[occ_idx];
            let station = &STATIONS[(i + t_idx * 2) % STATIONS.len()];
            let (last_kanji, last_kana, last_masked) =
                LAST_NAMES[(i + t_idx * 3) % LAST_NAMES.len()];
            let (first_kanji, first_kana) = FIRST_NAMES[(i * 3 + t_idx + 1) % FIRST_NAMES.len()];

            let staff_id = format!("stf-{}-{:04}", t_idx + 1, 1000 + seq);
            let staff_code = format!("STF-{}-{:04}", code_prefix, 1000 + seq);
            let full_name = format!("{} {}", last_kanji, first_kanji);
            let full_kana = format!("{} {}", last_kana, first_kana);
            let masked_name = format!("{} {} ({})", last_masked, first_kanji, staff_code);

            let exp_years = 2 + (i % 9);
            let s1 = occ.skills[i % occ.skills.len()];
            let s2 = occ.skills[(i + 1) % occ.skills.len()];
            let s3 = occ.skills[(i + 2) % occ.skills.len()];
            let q1 = occ.qualifications[i % occ.qualifications.len()];
            let q2 = occ.qualifications[(i + 1) % occ.qualifications.len()];

            let mut quals = vec![q1.to_string()];
            if i % 2 == 0 && q2 != q1 {
                quals.push(q2.to_string());
            }
            if occ.isco_code == "ISCO-2221" && !quals.iter().any(|q| q.contains("正看護師")) {
                // Keep 92% with mandatory nursing license, 8% as medical assistant without license for compliance filtering realism
                if i % 12 != 0 {
                    quals.insert(0, "正看護師".to_string());
                }
            }

            let desired_hourly_yen =
                (occ.base_hourly_yen.saturating_sub(150) + ((i % 7) as u32) * 50) as i32;
            let rating_score = ((430 + (i % 68)) as f64) / 100.0;
            let retention_rate_6m = ((84 + (i % 15)) as f64) / 100.0;

            let (client_id, client_name, _) = occ.clients[i % occ.clients.len()];
            let mut tenure_map = BTreeMap::new();
            // ~4% of generated staff have reached the 3-year (1,095 days) conflict limit at a specific client
            if i % 25 == 24 {
                tenure_map.insert(client_id.to_string(), 1095);
            } else if i % 4 == 0 {
                tenure_map.insert(client_id.to_string(), 180 + ((i % 5) as u32) * 60);
            }

            let mut skill_levels = BTreeMap::new();
            skill_levels.insert(s1.to_string(), 4 + ((i % 2) as u8));
            skill_levels.insert(s2.to_string(), 3 + ((i % 3) as u8));
            skill_levels.insert(s3.to_string(), 3 + (((i + 1) % 2) as u8));

            let mut emb = occ.embedding;
            let delta = ((i % 9) as f64 - 4.0) * 0.008;
            emb[0] = (emb[0] + delta).clamp(0.1, 0.99);
            emb[1] = (emb[1] - delta * 0.5).clamp(0.1, 0.99);

            staff.push(StaffProfile {
                staff_id: staff_id.clone(),
                tenant_id: tenant_id.to_string(),
                stamp_id: stamp_id.map(|s| s.to_string()),
                staff_code: staff_code.clone(),
                masked_display_name: masked_name,
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: full_name,
                    legal_kana: full_kana,
                    mobile_phone: format!(
                        "090-{:04}-{:04}",
                        2000 + (i % 7999),
                        1000 + ((i * 17) % 8999)
                    ),
                    email: format!(
                        "staff.{}.{}@example.jp",
                        code_prefix.to_lowercase(),
                        1000 + seq
                    ),
                    address_line: format!(
                        "{}{}-{}-{}",
                        station.address_prefix,
                        (i % 5) + 1,
                        (i % 12) + 1,
                        (i % 20) + 1
                    ),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: format!("****-****-{:04}", 1000 + ((i * 37) % 8999)),
                    bank_account_summary: format!(
                        "みずほ銀行 {}支店 普通 ***{:04}",
                        station.name,
                        1000 + ((i * 23) % 8999)
                    ),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: station.code.to_string(),
                home_station_name: station.name.to_string(),
                prefecture_name: station.prefecture.to_string(),
                isco_codes: vec![occ.isco_code.to_string()],
                skill_summary: format!(
                    "{} / {} / {} 実務経験 {}年（{}）",
                    s1, s2, s3, exp_years, occ.isco_label_ja
                ),
                qualifications: quals,
                desired_hourly_yen,
                rating_score,
                retention_rate_6m,
                embedding_proj: emb,
                prior_client_ids: if i % 3 == 0 {
                    vec![client_id.to_string()]
                } else {
                    vec![]
                },
                current_tenure_days_at_client: tenure_map,
                former_direct_employer_ids: vec![],
                home_area_label: station.area_label.to_string(),
                home_area_lat: station.lat + ((i % 7) as f64 - 3.0) * 0.002,
                home_area_lon: station.lon + ((i % 5) as f64 - 2.0) * 0.002,
                max_commute_minutes: 40 + ((i % 4) as u32) * 10,
                availability_text: if i % 3 == 0 {
                    "即日〜参画可 / 週5日（09:00–18:00・週2〜3日在宅併用希望）".into()
                } else if i % 3 == 1 {
                    "2026-05-01〜 週5日（フル出社・時差出勤とも対応可）".into()
                } else {
                    "2026-05-15〜 週4〜5日（残業月20h以内希望）".into()
                },
                skill_levels,
                employment_history: vec![EmploymentRecord {
                    employer: format!("{}（派遣就業）", client_name),
                    occupation: occ.isco_label_ja.to_string(),
                    start_date: "2023-04".into(),
                    end_date: "2026-03".into(),
                    duties: format!("{}および{}を用いた実務担当", s1, s2),
                    evaluations: vec![
                        EmploymentEvaluation {
                            dimension: "勤怠 (Attendance)".into(),
                            rating: 5,
                            comment: "無遅刻・安定稼働".into(),
                        },
                        EmploymentEvaluation {
                            dimension: "品質 (Quality)".into(),
                            rating: if i % 4 == 0 { 5 } else { 4 },
                            comment: "業務手順書遵守・正確なアウトプット".into(),
                        },
                    ],
                }],
                evidence_items: vec![StaffEvidenceRecord {
                    id: format!("ev-{}-1", staff_id),
                    tenant_id: tenant_id.to_string(),
                    staff_id,
                    kind: "work_fact".into(),
                    source: "authorized_reference".into(),
                    verification: "verified".into(),
                    observed_on: Some("2026-03-15".into()),
                    note: format!(
                        "{}スキルチェックおよび資格「{}」確認済（6ヶ月定着実績 {:.0}%）",
                        s1,
                        q1,
                        retention_rate_6m * 100.0
                    ),
                    url: None,
                    recorded_by: "op-a".into(),
                    created_at: "2026-03-15T10:00:00Z".into(),
                }],
            });
        }

        let existing_job_count = jobs.iter().filter(|j| j.tenant_id == tenant_id).count();
        let needed_jobs = JOBS_PER_TENANT.saturating_sub(existing_job_count);

        for j in 0..needed_jobs {
            let seq = existing_job_count + j + 1;
            let occ_idx = preferred_occ_indices[(j + t_idx) % preferred_occ_indices.len()];
            let occ = &OCCUPATION_TEMPLATES[occ_idx];
            let station = &STATIONS[(j + t_idx) % STATIONS.len()];
            let (client_id, client_name, site_name) = occ.clients[j % occ.clients.len()];
            let base_title = occ.job_titles[j % occ.job_titles.len()];

            let job_id = format!("job-{}-{:04}", t_idx + 1, 3000 + seq);
            let job_code = format!("JOB-{}-{:04}", code_prefix, 3000 + seq);
            let business_type = if occ.isco_code == "ISCO-2221" || j % 5 == 4 {
                "placement"
            } else {
                "dispatch"
            };
            let status = if j % 20 == 19 { "closed" } else { "open" };

            let hourly_pay_yen = (occ.base_hourly_yen + ((j % 6) as u32) * 50) as i32;
            let client_charge_yen = (occ.base_charge_yen + ((j % 6) as u32) * 70) as i32;
            let expected_monthly_ot = 600 + ((j % 4) as u32) * 300; // 10h, 15h, 20h, 25h

            let s1 = occ.skills[j % occ.skills.len()];
            let s2 = occ.skills[(j + 1) % occ.skills.len()];
            let s3 = occ.skills[(j + 2) % occ.skills.len()];
            let q1 = occ.qualifications[j % occ.qualifications.len()];

            let mut req_skills = BTreeMap::new();
            req_skills.insert(s1.to_string(), 4);
            req_skills.insert(s2.to_string(), 3);
            req_skills.insert(s3.to_string(), 3);

            jobs.push(JobRequisition {
                job_id,
                tenant_id: tenant_id.to_string(),
                client_id: client_id.to_string(),
                client_name: client_name.to_string(),
                job_code,
                title: format!("{} [{}駅・{}]", base_title, station.name, s1),
                isco_code: occ.isco_code.to_string(),
                isco_label_ja: occ.isco_label_ja.to_string(),
                is_dispatch_permitted_job: true,
                work_station_code: station.code.to_string(),
                work_station_name: station.name.to_string(),
                hourly_pay_yen,
                regional_min_hourly_wage_yen: Some(match station.prefecture {
                    "神奈川県" => 1162,
                    "大阪府" => 1114,
                    _ => 1163,
                }),
                client_charge_yen,
                headcount_limit: 1 + (j % 3),
                expected_monthly_overtime_min: expected_monthly_ot,
                expected_annual_overtime_min: expected_monthly_ot * 10,
                expected_special_months_count: 0,
                expected_holiday_work_days: (j % 2) as u32,
                has_special_clause: true,
                max_monthly_overtime_min: 2700,
                max_annual_overtime_min: 21600,
                max_special_months_count: 6,
                max_holiday_work_days: 2,
                required_qualifications: if occ.isco_code == "ISCO-2221" {
                    vec!["正看護師".to_string()]
                } else {
                    vec![q1.to_string()]
                },
                embedding_proj: occ.embedding,
                distance_km_by_station: build_distance_map(station),
                business_type: business_type.to_string(),
                status: status.to_string(),
                duties: occ.duties_template.to_string(),
                hourly_pay_max_yen: hourly_pay_yen + 250,
                schedule_text: if j % 2 == 0 {
                    "月〜金 09:00–18:00（実働8時間・休憩60分 / 週2日在宅勤務可）".into()
                } else {
                    "月〜金 09:30–18:00（実働7.5時間・休憩60分 / 土日祝休み）".into()
                },
                contract_period: if business_type == "placement" {
                    "2026-05-01 〜 2026-10-31（6ヶ月紹介予定派遣後、双方合意で正社員・常勤登用）"
                        .into()
                } else {
                    "2026-05-01 〜 2026-10-31（3ヶ月毎更新・長期予定）".into()
                },
                experience_months: 12 + ((j % 4) as u32) * 12,
                required_skills: req_skills,
                preferred_qualifications: vec![q1.to_string()],
                worksite: WorksiteInfo {
                    site_name: site_name.to_string(),
                    area_label: station.area_label.to_string(),
                    address: format!(
                        "{}{}-{}-1",
                        station.address_prefix,
                        (j % 4) + 1,
                        (j % 9) + 1
                    ),
                    walking_minutes: 3 + ((j % 6) as u32),
                    lat: station.lat,
                    lon: station.lon,
                    parking: "なし（公共交通機関通勤・交通費全額支給）".into(),
                    accessibility: "エレベーター・バリアフリー対応オフィス".into(),
                    renewal_policy:
                        "契約満了時の業務量・勤務評価により更新する場合があり得る（抵触日管理対象）"
                            .into(),
                    duties_change_scope: format!("{}における関連業務全般", occ.isco_label_ja),
                    location_change_scope: format!(
                        "{}オフィスおよび会社が認めるリモート環境",
                        station.name
                    ),
                },
            });
        }
    }

    (staff, jobs)
}
