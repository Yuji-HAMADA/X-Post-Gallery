# PostViewer (x_post_gallery)

A synchronized multi-platform media gallery application built with Flutter, backed by GitHub Gist, paired with an automated Playwright scraping and background crawler pipeline.

---

## English

### Overview
PostViewer is a serverless media gallery application supporting **X**, **Instagram**, and **TikTok**. It uses GitHub Gist as a lightweight, synchronized cloud backend (Master Gist index, per-user child Gists, Favorites Gist, and Fetch Queue Gist) paired with a local Python/Playwright crawling pipeline.

### Required Setup Files
Before launching the application or running the crawler scripts, prepare the following git-ignored files:

1. **`.env`** (Project Root)
   Environment variables for GitHub API access and Gist synchronization:
   - Common:
     - `GITHUB_TOKEN`: GitHub Personal Access Token with `gist` (and `repo` if needed) permissions.
     - `GITHUB_USERNAME`: Your GitHub username.
   - X (default):
     - `MASTER_GIST_ID`: Master index Gist ID.
     - `FAVORITE_GIST_ID`: Favorite accounts Gist ID.
     - `FETCH_QUEUE_GIST_ID`: Scheduled crawler queue Gist ID (Slot 0 / ring buffer).
     - `FETCH_QUEUE_SLOT1_GIST_ID` *(optional)*: Secondary queue Gist ID (Slot 1).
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

### Project Directory Structure
```
├── lib/
│   ├── l10n/         # Localization (en / ja, auto-follows system language)
│   ├── models/       # Data models (DataSource, TweetItem, UserGistEntry)
│   ├── screens/
│   │   ├── gallery/  # 4-tab gallery, realtime search, swipe & random viewers, shared components
│   │   └── detail/   # Default detail viewer, continuous horizontal viewer, video player
│   ├── services/     # GitHubService (Gist API & 2-slot queue), GalleryRepository (cache & persistence)
│   └── viewmodels/   # GalleryViewModel (ChangeNotifier state management)
├── scripts/          # Playwright scrapers, Gist sync/maintenance, and local crawler loop scripts
├── test/             # Flutter unit and widget tests
├── tests/            # Python crawler unit tests and shell integration tests
├── data/             # Local auth sessions and crawler state files (git-ignored)
└── assets/           # Application icons and static assets
```

### Core Features
- **Multi-Platform Cloud Gallery**: Switch between X, Instagram, and TikTok galleries backed by GitHub Gist (`data.json`, with legacy `gallary_data.json` fallback) without managing a backend server.
- **4-Tab Gallery & Slim Interactive Scrollbar**: Organized as `Favorites → Others → Users → Candidates` (`Others` collects non-favorite, non-candidate accounts for easy triaging), with configurable columns, row-height modes, and an always-visible slim draggable vertical scrollbar.
- **Realtime Cross-Gallery User Search**: Search from the AppBar with partial matching (2+ characters) across all galleries simultaneously and open matching accounts directly as a gallery.
- **Multi-Mode Viewers**:
  - **Default Detail Viewer**: Vertical image stack, post text, pinch/pan zoom, video playback, and single-post deletion.
  - **Continuous Horizontal Viewer**: Full-screen white-background continuous horizontal scroll with vertical swipe between posts and post deletion.
  - **Random Viewer**: Global or per-account random post viewing, including a video-only mode with default-muted AppBar toggle.
  - **Playback & Memory Optimizations**: Adjacent image precaching for multi-image posts, 1-column video autoplay progress bar with screen wake-lock, and off-screen video controller disposal.
- **Account & Post Management**: Favorite/pin toggling, Favorites Gist sync (save from AppBar, load from hamburger menu), manual fetch queueing, single-post deletion (with thumbnail resync and `deleted_ids` protection), and full user deletion across child, master, queue, and favorites Gists.
- **System Language Auto-Detection**: Automatically switches UI strings and error messages between English and Japanese.
- **Automated Crawler Pipeline**:
  - **2-Slot Scheduled Fetch & Adaptive Skip**: Runs scheduled crawls (`scripts/run_scheduled_fetch_local.sh`) with exponential skip backoff (`scripts/adaptive_skip.py`) for inactive accounts.
  - **Fast Master Loop**: `scripts/run_fast_master_loop_local.sh` combines new-account capping, Master Gist media freshness filtering (`scripts/master_freshness.py`), Adaptive Skip, and automatic unfavoriting of stale accounts after 0-result crawls (`--unfavorite-stale-days`, default `90`).
  - **Resilience & Multi-Platform Loops**: Platform loops (`run_master_loop_local.sh`, `run_master_loop_instagram_local.sh`, `run_master_loop_tiktok_local.sh`), timeline candidate expansion, checkpoint resume on rate limits (HTTP 429), expired auth detection (exit `41`), and delete-defense checks.

### Development & Testing
```bash
# Flutter app
flutter run
flutter analyze
flutter test

# Crawler tests (always use project venv)
./.venv/bin/python -m unittest discover tests
bash tests/test_crawler_adaptive_skip.sh
bash tests/test_crawler_delete_defense.sh

# Common crawler runners
./scripts/run_fast_master_loop_local.sh
./scripts/run_master_loop_local.sh
./scripts/run_scheduled_fetch_local.sh
./scripts/run_expand_timeline_local.sh
```

---

## 日本語 (Japanese)

### 概要
PostViewer は、**X**・**Instagram**・**TikTok** に対応した GitHub Gist バックエンド型の Flutter メディアギャラリーアプリ、および Playwright ベースの自動クローラーパイプラインです。専用サーバを立てず、マスター Gist・ユーザー別子 Gist・Favorites Gist・巡回キュー Gist を用いて複数端末間で同期閲覧できます。

### 必要なセットアップファイル
アプリ起動やクローラー実行の前に、以下の Git 管理外ファイルを用意してください：

1. **`.env`**（プロジェクトルート）
   GitHub API 連携・Gist 同期に必要な環境変数：
   - 共通：
     - `GITHUB_TOKEN`: `gist`（必要に応じて `repo`）権限を持つ GitHub Personal Access Token
     - `GITHUB_USERNAME`: GitHub ユーザー名
   - X（デフォルト）：
     - `MASTER_GIST_ID`: 全体インデックス用マスター Gist ID
     - `FAVORITE_GIST_ID`: お気に入りアカウント一覧用 Gist ID
     - `FETCH_QUEUE_GIST_ID`: 巡回キュー用 Gist ID（Slot 0 / リングバッファ）
     - `FETCH_QUEUE_SLOT1_GIST_ID` *（任意）*: 第2スロット巡回キュー用 Gist ID（Slot 1）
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

### ディレクトリ構成
```
├── lib/
│   ├── l10n/         # 多言語化クラス（ja / en、システム言語自動追従）
│   ├── models/       # データモデル（DataSource, TweetItem, UserGistEntry）
│   ├── screens/
│   │   ├── gallery/  # 4タブギャラリー、リアルタイム検索、スワイプ・ランダム画面、共通部品
│   │   └── detail/   # 詳細画面、横方向連続ビューア、動画プレイヤー
│   ├── services/     # GitHubService（Gist API・2スロット制御）、GalleryRepository（キャッシュ・永続化）
│   └── viewmodels/   # GalleryViewModel（ChangeNotifier 状態管理）
├── scripts/          # Playwright スクレイパー、Gist 同期・保守、ローカル巡回ループスクリプト群
├── test/             # Flutter 単体・ウィジェットテスト
├── tests/            # Python クローラー単体テスト・シェル結合テスト
├── data/             # 認証セッション・巡回ステート保持ディレクトリ（.gitignore 対象）
└── assets/           # アプリアイコン等の静的リソース
```

### 主な機能
- **マルチプラットフォーム・クラウドギャラリー**: X / Instagram / TikTok の各ギャラリーを GitHub Gist（`data.json`、旧 `gallary_data.json` フォールバック対応）経由で切り替えて閲覧可能。
- **4タブ構成 & 極細インタラクティブスクロールバー**: `Favorites → Others → Users → Candidates` の順で整理（`Others` には Favorites・Candidates いずれにも属さないアカウントを表示し、お気に入り登録や削除対象の発見を容易化）。列数変更・行高さモード切替・右端の常時薄表示ドラッグ可能スクロールバーに対応。
- **横断リアルタイム部分一致ユーザー検索**: AppBar の検索アイコンから2文字以上の入力で全ギャラリー横断の部分一致絞り込みを行い、検索結果をギャラリー表示。
- **多彩なビューア機能**:
  - **デフォルト詳細ビューア**: 縦並び画像、ポスト本文、ピンチ/パン拡大縮小、動画再生、単一ポスト削除。
  - **横方向連続ビューア**: 白背景・全画面・左寄せの連続横スクロール、上下スワイプでの前後ポスト遷移、ポスト削除対応。
  - **ランダムビューア**: 全体またはアカウント単位でのランダム閲覧（動画限定モード・AppBar ミュートトグル付き）。
  - **再生・描画最適化**: 複数画像ポストの隣接先読み、1列動画自動再生時のプログレスバー表示とスリープ抑止、画面外動画コントローラの解放。
- **アカウント・ポスト管理**: お気に入り/ピン留め、Favorites Gist 同期（AppBar から保存、ハンバーガーメニューから読込）、手動取得キュー登録、単一ポスト削除（マスターサムネイル同期・`deleted_ids` による再復活防止）、アカウント完全削除（子 Gist・マスター Gist・キュー Gist・Favorites から一括削除）。
- **システム言語自動追従**: 端末の言語設定に応じて日本語・英語を自動切替。
- **自動クローラーパイプライン**:
  - **2スロット巡回 & Adaptive Skip**: `scripts/run_scheduled_fetch_local.sh` と `scripts/adaptive_skip.py` により、未更新アカウントを指数バックオフでスキップしながら巡回。
  - **高速マスターループ**: `scripts/run_fast_master_loop_local.sh` で新規アカウント上限・マスター Gist 新鮮度フィルタ（`scripts/master_freshness.py`）・Adaptive Skip に加え、長期間未更新アカウントの0件取得後に Favorites を自動解除（`--unfavorite-stale-days`、既定 90日）。
  - **高耐障害性・各プラットフォーム対応**: X / Instagram / TikTok 各ループ、タイムライン候補発掘、レート制限（HTTP 429）時のチェックポイント再開、認証切れ検知（終了コード `41`）、削除済みアカウント・ポストの復活防止防御を搭載。

### 開発・テストコマンド
```bash
# Flutter アプリ
flutter run
flutter analyze
flutter test

# クローラーテスト（プロジェクトの venv を使用）
./.venv/bin/python -m unittest discover tests
bash tests/test_crawler_adaptive_skip.sh
bash tests/test_crawler_delete_defense.sh

# 主な巡回スクリプト
./scripts/run_fast_master_loop_local.sh
./scripts/run_master_loop_local.sh
./scripts/run_scheduled_fetch_local.sh
./scripts/run_expand_timeline_local.sh
```
