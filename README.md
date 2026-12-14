# PostViewer (x_post_gallery)

A synchronized multi-platform media gallery application built with Flutter, backed by GitHub Gist, paired with an automated Playwright crawler and SigLIP 2 ONNX media classification pipeline.

---

## English

### Overview
PostViewer is a serverless media gallery application supporting **X**, **Instagram**, and **TikTok**. It uses GitHub Gist as a lightweight, synchronized cloud backend (Master Gist index, per-user child Gists, Favorites Gist, X Following Gist file, and 2-slot Fetch Queue Gists) paired with a local Python/Playwright crawling and optional GPU/CPU media classification pipeline.

### Required Setup Files
Before launching the application or running the crawler scripts, prepare the following git-ignored files:

1. **`.env`** (Project Root)
   Environment variables for GitHub API access and Gist synchronization:
   - Common:
     - `GITHUB_TOKEN`: GitHub Personal Access Token with `gist` (and `repo` if needed) permissions.
     - `GITHUB_USERNAME`: Your GitHub username.
   - X (default):
     - `MASTER_GIST_ID`: Master index Gist ID.
     - `FAVORITE_GIST_ID`: Favorite accounts Gist ID (also stores `following.json` for X following sync).
     - `FETCH_QUEUE_GIST_ID`: Scheduled crawler queue Gist ID (Slot 0 / Favorites ring buffer).
     - `FETCH_QUEUE_SLOT1_GIST_ID` *(optional)*: Secondary queue Gist ID (Slot 1 / App manual fetch requests).
   - Instagram *(optional)*:
     - `IG_MASTER_GIST_ID`, `IG_FAVORITE_GIST_ID`, `IG_FETCH_QUEUE_GIST_ID`, `IG_FETCH_QUEUE_SLOT1_GIST_ID`
   - TikTok *(optional)*:
     - `TIKTOK_MASTER_GIST_ID`, `TIKTOK_FAVORITE_GIST_ID`, `TIKTOK_FETCH_QUEUE_GIST_ID`, `TIKTOK_FETCH_QUEUE_SLOT1_GIST_ID`

   For Flutter Web builds, pass the token via `--dart-define=GITHUB_TOKEN=...`.

2. **Playwright Session Files (`data/`)**
   Browser authentication session files in Playwright `storage_state` JSON format:
   - X: `data/auth.json`
   - Instagram *(optional)*: `data/instagram_auth.json`
   - TikTok *(optional)*: `data/tiktok_auth.json`

   ```json
   {
     "cookies": [
       {
         "name": "example_token",
         "value": "example_value",
         "domain": ".x.com",
         "path": "/"
       }
     ],
     "origins": []
   }
   ```

3. **Python Virtual Environment (`.venv`)**
   The project uses `.venv` by default (with legacy `venv` fallback for older setups):
   ```bash
   python3 -m venv .venv
   ./.venv/bin/python -m pip install -r requirements.txt
   ./.venv/bin/playwright install chromium
   ```
   *(Windows: use `.\.venv\Scripts\python.exe`.)*

### Project Directory Structure
```
├── lib/
│   ├── l10n/         # Localization (en / ja, auto-follows system language)
│   ├── models/       # Data models (DataSource, TweetItem, UserGistEntry)
│   ├── screens/
│   │   ├── gallery/  # Multi-tab gallery, realtime search, swipe & random viewers, shared components
│   │   └── detail/   # Default detail viewer, continuous horizontal viewer, video player
│   ├── services/     # GitHubService (Gist API & 2-slot queue), GalleryRepository (cache & persistence)
│   └── viewmodels/   # GalleryViewModel (ChangeNotifier state management)
├── scripts/          # Playwright scrapers, SigLIP 2 classifier, Gist sync/maintenance, local crawler loops
├── test/             # Flutter unit and widget tests
├── tests/            # Python crawler/classifier unit tests and shell integration tests
├── requirements.txt  # Python dependencies (crawler + optional media classifier)
├── data/             # Auth sessions, resume checkpoints, caches, and crawler state (git-ignored)
└── assets/           # Application icons and local Master Gist mirrors (git-ignored)
```

### Core Features

#### Flutter App
- **Multi-Platform Cloud Gallery**: Switch between X, Instagram, and TikTok galleries backed by GitHub Gist (`data.json`, with legacy `gallary_data.json` fallback) without managing a backend server.
- **Customizable Multi-Tab Gallery & AI Category Tabs**:
  - Account tabs: `Pinned`, `Favorites`, `Others`, `Users`, `Candidates`, and `Unavailable` (deleted/suspended accounts).
  - Media category tabs: `Real People`, `Anime Characters`, and `Other Media` (`real` / `anime` / `other`), with per-tab visibility toggles in the hamburger menu (`Pinned` and `Favorites` remain always visible).
  - Configurable grid columns, row-height modes, and an always-visible slim draggable vertical scrollbar.
- **Rich Account Badges & Unified Exclusive Pin/Favorite UI**:
  - **Exclusive Pin/Favorite Action** (both on `UserCard` and per-account gallery AppBar): Displays `Pinned` (amber pin), `Favorite` (red heart), or `Not favorite` (outline heart). Short-tap toggles Favorite; long-press (or hamburger menu in the account gallery) toggles Pin (auto-favoriting when pinning a non-favorite).
  - **Full-Fetched Badge**: Green `verified` badge (`full_fetched` / `full_classified`) shown on thumbnail cards and in the per-account gallery AppBar.
  - **Following Badge & Media Counts**: X following indicator (`following.json`), per-card total media count badge, and per-account AppBar media summary (`media (saved / X media_tweets)`).
- **Realtime Cross-Gallery User Search**: Partial-match search (2+ characters) from the AppBar across all galleries simultaneously.
- **Multi-Mode Viewers**:
  - **Default Detail Viewer**: Vertical image stack, post text, pinch/pan zoom, video playback, and single-post deletion.
  - **Continuous Horizontal Viewer**: Full-screen white-background continuous horizontal scroll with vertical swipe between posts and post deletion.
  - **Random Viewer**: Global or per-account random post viewing, including a video-only mode, date range filter, and default-muted AppBar toggle.
  - **Playback & Memory Optimizations**: Adjacent image precaching, 1-column video autoplay progress bar with wake-lock, and off-screen video controller disposal.
- **Account & Post Management**:
  - Fetch queue requests supporting `Stop on Existing`, `Skip Existing`, `From Scratch`, and **`Fetch All`** (`--fetch-all`, crawling back to the first post while preserving saved Gist posts).
  - Favorites Gist sync, single-post deletion (with Master thumbnail/category sync via GitHub REST API to prevent stale CDN rollbacks and `deleted_ids` protection), automatic stale child Gist recovery after migrations, and full user deletion across child, master, queue, and favorites Gists.
- **System Language Auto-Detection**: Automatically switches all UI strings, tooltips, and error messages between English and Japanese.

#### Automated Crawler & Classifier Pipeline
- **Master Loops & 2-Slot Scheduled Fetch**:
  - `scripts/run_master_loop_local.sh`: Integrated loop running timeline expansion (`run_expand_timeline_local.sh`), 2-slot queue crawl (`run_scheduled_fetch_local.sh` with `scripts/adaptive_skip.py`), X following sync (`scripts/sync_x_following.py`), and lightweight Master sorting (`run_sort_master_local.sh`). Handles HTTP 429 (`exit 42`) by waiting `--rate-limit-wait` and resuming Step 2 slot entries from saved checkpoints.
  - `scripts/run_fast_master_loop_local.sh`: Fast loop with new-account capping, Master Gist media freshness filtering (`scripts/master_freshness.py`), Adaptive Skip, and stale-favorite auto-unfavoriting (`--unfavorite-stale-days`, default `90`).
  - Platform loops for Instagram (`run_master_loop_instagram_local.sh`) and TikTok (`run_master_loop_tiktok_local.sh`, `run_tiktok_following_loop_local.sh`).
- **AI Media Classification & Auto-Pruning (`SigLIP 2 ONNX`)**:
  - `scripts/classify_media.py` & `scripts/run_classify_users_loop.sh`: Classifies posts into `real` / `anime` / `other` using SigLIP 2 ONNX (`CUDAExecutionProvider` with `CPUExecutionProvider` fallback), persistent local cache, rolling GitHub Gist-edit rate-limit budgeting, and Windows Git Bash support.
  - `--classify-and-prune`: Classifies newly fetched posts (or all posts in `--fetch-all`) and automatically prunes `other` posts (recorded in `deleted_ids`, guarded against emptying an account) for non-Candidate accounts across Step 1, Slot 0, and Slot 1; gracefully skips when classifier packages are not installed.
- **Rate-Limit Pacing, Stall Recovery & Data Integrity**:
  - `AdaptiveRateLimitPacer` (`--min-page-interval`): Monitors X `x-rate-limit-*` headers and measured page intervals to slow down as remaining quota drops and wait cleanly for window reset before hitting HTTP 429.
  - Scroll stall recovery (jiggle scroll, inline Retry click, in-flight GraphQL wait), `bottom_cursor` end-of-timeline detection, and rich HTTP/GraphQL empty-timeline diagnostics.
  - Up to **20,000 tweets** per dedicated user Gist (compact JSON), concurrent-safe Master Gist writes with HTTP 409/5xx retry + API re-fetch/diff-merge, deferred batch Master Gist flushing (`data/.pending_master_updates*.json`), automatic Master/child drift repair, dead-link pruning (`scripts/prune_dead_media.py`), and standardized exit codes (`41` auth expired, `42` rate limit, `43` server/DOM error, `44` account unavailable, `45` GitHub API 401).

### Development & Testing
```bash
# Flutter app
flutter run
flutter analyze
flutter test

# Crawler & classifier tests (always use project .venv)
./.venv/bin/python -m unittest discover tests
bash tests/test_crawler_adaptive_skip.sh
bash tests/test_crawler_delete_defense.sh

# Common crawler & classifier runners
./scripts/run_master_loop_local.sh --min-stale-days 1 --classify-and-prune
./scripts/run_fast_master_loop_local.sh
./scripts/run_scheduled_fetch_local.sh
./scripts/run_expand_timeline_local.sh
./scripts/run_classify_users_loop.sh --max-accounts 80 --max-child-gists 60 --apply-delay 2.0
```

---

## 日本語 (Japanese)

### 概要
PostViewer は、**X**・**Instagram**・**TikTok** に対応した GitHub Gist バックエンド型の Flutter メディアギャラリーアプリ、および Playwright ベースの自動クローラー・SigLIP 2 ONNX メディア自動分類パイプラインです。専用サーバを立てず、マスター Gist・ユーザー別子 Gist・Favorites Gist・2 スロット巡回キュー Gist を用いて複数端末間で同期閲覧できます。

### 必要なセットアップファイル
アプリ起動やクローラー実行の前に、以下の Git 管理外ファイルを用意してください：

1. **`.env`**（プロジェクトルート）
   GitHub API 連携・Gist 同期に必要な環境変数：
   - 共通：
     - `GITHUB_TOKEN`: `gist`（必要に応じて `repo`）権限を持つ GitHub Personal Access Token
     - `GITHUB_USERNAME`: GitHub ユーザー名
   - X（デフォルト）：
     - `MASTER_GIST_ID`: 全体インデックス用マスター Gist ID
     - `FAVORITE_GIST_ID`: お気に入りアカウント一覧用 Gist ID（X フォロー中同期 `following.json` も同 Gist に格納）
     - `FETCH_QUEUE_GIST_ID`: 巡回キュー用 Gist ID（Slot 0 / Favorites リングバッファ）
     - `FETCH_QUEUE_SLOT1_GIST_ID` *（任意）*: 第2スロット巡回キュー用 Gist ID（Slot 1 / アプリ手動取得リクエスト）
   - Instagram *（任意）*：
     - `IG_MASTER_GIST_ID`, `IG_FAVORITE_GIST_ID`, `IG_FETCH_QUEUE_GIST_ID`, `IG_FETCH_QUEUE_SLOT1_GIST_ID`
   - TikTok *（任意）*：
     - `TIKTOK_MASTER_GIST_ID`, `TIKTOK_FAVORITE_GIST_ID`, `TIKTOK_FETCH_QUEUE_GIST_ID`, `TIKTOK_FETCH_QUEUE_SLOT1_GIST_ID`

   Flutter Web ビルド時は `--dart-define=GITHUB_TOKEN=...` でトークンを渡せます。

2. **Playwright 認証セッションファイル（`data/`）**
   Playwright の `storage_state` 形式 JSON ファイル：
   - X: `data/auth.json`
   - Instagram *（任意）*: `data/instagram_auth.json`
   - TikTok *（任意）*: `data/tiktok_auth.json`

   ```json
   {
     "cookies": [
       {
         "name": "example_token",
         "value": "example_value",
         "domain": ".x.com",
         "path": "/"
       }
     ],
     "origins": []
   }
   ```

3. **Python 仮想環境（`.venv`）**
   デフォルトはプロジェクト直下の `.venv` を使用します（未移行環境向けに旧 `venv` フォールバック対応）：
   ```bash
   python3 -m venv .venv
   ./.venv/bin/python -m pip install -r requirements.txt
   ./.venv/bin/playwright install chromium
   ```
   *（Windows の場合は `.\.venv\Scripts\python.exe` を使用）*

### ディレクトリ構成
```
├── lib/
│   ├── l10n/         # 多言語化クラス（ja / en、システム言語自動追従）
│   ├── models/       # データモデル（DataSource, TweetItem, UserGistEntry）
│   ├── screens/
│   │   ├── gallery/  # 多タブギャラリー、リアルタイム検索、スワイプ・ランダム画面、共通部品
│   │   └── detail/   # 詳細画面、横方向連続ビューア、動画プレイヤー
│   ├── services/     # GitHubService（Gist API・2スロット制御）、GalleryRepository（キャッシュ・永続化）
│   └── viewmodels/   # GalleryViewModel（ChangeNotifier 状態管理）
├── scripts/          # Playwright スクレイパー、SigLIP 2 分類器、Gist 同期・保守、ローカル巡回ループ群
├── test/             # Flutter 単体・ウィジェットテスト
├── tests/            # Python クローラー・分類器単体テスト、シェル結合テスト
├── requirements.txt  # Python 依存パッケージ一覧（クローラー＋任意のメディア分類器）
├── data/             # 認証セッション・再開チェックポイント・キャッシュ・巡回ステート（.gitignore 対象）
└── assets/           # アプリアイコン・ローカル Master Gist ミラー（.gitignore 対象）
```

### 主な機能

#### Flutter アプリ
- **マルチプラットフォーム・クラウドギャラリー**: X / Instagram / TikTok の各ギャラリーを GitHub Gist（`data.json`、旧 `gallary_data.json` フォールバック対応）経由で切り替えて閲覧可能。
- **表示切替可能な多タブ構成 & AI カテゴリタブ**:
  - アカウント系タブ: `Pinned`・`Favorites`・`Others`・`Users`・`Candidates`・`Unavailable`（凍結・削除済みアカウント）。
  - AI メディアカテゴリタブ: `実写人物`・`アニメ人物`・`その他(画像)`（`real` / `anime` / `other`）。ハンバーガーメニューから表示タブを自由に切替可能（`Pinned`・`Favorites` は常時表示）。
  - 列数変更・行高さモード切替・右端の常時薄表示ドラッグ可能スクロールバーに対応。
- **各種バッジ & 排他ピン留め／お気に入り UI**:
  - **排他ステータスボタン**（一覧カード右上 & アカウント単位ギャラリー AppBar 共通）: `ピン留め中`（琥珀ピン）／`お気に入り`（赤ハート）／`未登録`（空ハート）の 3 状態を排他表示。短押しでお気に入りトグル、長押し（およびアカウント画面メニュー）でピン留め切替（非お気に入りからのピン留め時は自動でお気に入り追加）。
  - **全件取得済みバッジ**: `full_fetched` / `full_classified` アカウントに緑の `verified` アイコンを表示（サムネイル左上＆アカウント単位ギャラリー AppBar）。
  - **フォロー中バッジ & メディア件数表示**: X フォロー中マーク（`following.json` 同期）、カード右下の総メディア数、アカウント画面 AppBar の取得状況サマリー（`件数 (取得済み / X総投稿数)`）。
- **横断リアルタイム部分一致ユーザー検索**: AppBar の検索アイコンから 2 文字以上の入力で全ギャラリー横断の部分一致絞り込みを行い、そのままギャラリー表示。
- **多彩なビューア機能**:
  - **デフォルト詳細ビューア**: 縦並び画像、ポスト本文、ピンチ/パン拡大縮小、動画再生、単一ポスト削除。
  - **横方向連続ビューア**: 白背景・全画面の連続横スクロール、上下スワイプでの前後ポスト遷移、ポスト削除対応。
  - **ランダムビューア**: 全体またはアカウント単位のランダム閲覧（動画限定モード・日付範囲フィルタ・AppBar ミュートトグル付き）。
  - **再生・描画最適化**: 複数画像ポストの隣接先読み、1 列動画自動再生プログレスバー＆スリープ抑止、画面外動画コントローラ解放。
- **アカウント・ポスト管理**:
  - 手動取得キュー投入：`ストップオン`・`スキップ`・`初めから` に加え、既存データを保持しつつ初回投稿まで遡る **`全件取得`（`--fetch-all`）** に対応。
  - Favorites Gist 同期、単一ポスト削除（GitHub REST API 経由の Master 最新取得＆差分マージにより CDN キャッシュ巻き戻りを防止、`deleted_ids` 保護付き）、子 Gist 移行後の古い参照の自動リカバリ、アカウント完全削除（子 Gist・マスター Gist・キュー Gist・Favorites から一括削除）。
- **システム言語自動追従**: 端末の言語設定に応じて日本語・英語を自動切替。

#### 自動クローラー & AI 分類パイプライン
- **マスターループ & 2 スロット巡回**:
  - `scripts/run_master_loop_local.sh`: タイムライン巡回（`run_expand_timeline_local.sh`）・2 スロットキュー取得（`run_scheduled_fetch_local.sh` + `scripts/adaptive_skip.py`）・X フォロー中同期（`scripts/sync_x_following.py`）・軽量ソート（`run_sort_master_local.sh`）を統合実行。Step 2 で HTTP 429（`exit 42`）発生時は `--rate-limit-wait` 待機後にそのまま Step 2 を再開し、チェックポイントと残件を消化。
  - `scripts/run_fast_master_loop_local.sh`: 新規アカウント上限・マスター Gist 新鮮度フィルタ（`scripts/master_freshness.py`）・Adaptive Skip・長期未更新お気に入り自動解除（`--unfavorite-stale-days`、既定 90 日）を組み合わせた高速ループ。
  - Instagram（`run_master_loop_instagram_local.sh`）・TikTok（`run_master_loop_tiktok_local.sh`, `run_tiktok_following_loop_local.sh`）向けループ対応。
- **AI メディア自動分類 & `other` 自動剪定（`SigLIP 2 ONNX`）**:
  - `scripts/classify_media.py` / `scripts/run_classify_users_loop.sh`: SigLIP 2 ONNX（`CUDAExecutionProvider` / `CPUExecutionProvider` 自動選択）で `real` / `anime` / `other` を分類。ローカルキャッシュ・GitHub 編集レート制限のローリング予算制御・Windows Git Bash 実行に対応。
  - `--classify-and-prune`: Candidate 以外の全取得経路（Step 1 既存アカウント・Slot 0 Favorites・Slot 1 手動キュー）で新規取得ポスト（`--fetch-all` 時は全投稿）を自動分類し、`other` 判定ポストを自動削除（`deleted_ids` 記録・全削除防止ガード付き）。分類依存未導入環境では警告のうえ安全にスキップ。
- **レート制限ペーシング・ストール回復・データ整合性**:
  - `AdaptiveRateLimitPacer`（`--min-page-interval`）: X の `x-rate-limit-*` ヘッダと実測ページ間隔から動的減速および枯渇直前のリセット待機を行い、HTTP 429 到達を抑制。
  - スクロールストール回復（揺さぶりスクロール・インライン Retry ボタン押下・進行中 GraphQL 待機）、`bottom_cursor` による正確な終端判定、詳細な HTTP/GraphQL 空タイムライン診断ログ。
  - 単独ユーザー子 Gist 最大 **20,000 件**（コンパクト JSON）、Master Gist の HTTP 409/5xx リトライ付き API 再取得＆差分マージ、バッチまとめフラッシュ（`data/.pending_master_updates*.json`）、Master/子 Gist ズレ自動修復、リンク切れ整理（`scripts/prune_dead_media.py`）、終了コード標準化（`41` 認証切れ、`42` レート制限、`43` サーバー/DOM 異常、`44` アカウント取得不可、`45` GitHub API 401）。

### 開発・テストコマンド
```bash
# Flutter アプリ
flutter run
flutter analyze
flutter test

# クローラー・分類器テスト（プロジェクトの .venv を使用）
./.venv/bin/python -m unittest discover tests
bash tests/test_crawler_adaptive_skip.sh
bash tests/test_crawler_delete_defense.sh

# 主な巡回・分類スクリプト
./scripts/run_master_loop_local.sh --min-stale-days 1 --classify-and-prune
./scripts/run_fast_master_loop_local.sh
./scripts/run_scheduled_fetch_local.sh
./scripts/run_expand_timeline_local.sh
./scripts/run_classify_users_loop.sh --max-accounts 80 --max-child-gists 60 --apply-delay 2.0
```
