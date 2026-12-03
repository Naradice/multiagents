# multiagents Docker Sandbox

Windows ホストの他フォルダを隔離した状態で `multiagents`（Broker + Claude Code / Codex CLI + Web ダッシュボード）を実行するための Docker テンプレートです。

## 隔離される内容
- コンテナから見えるホストファイルは **`-ProjectDir` で指定した 1 プロジェクトのみ**（`/workspace`）。`C:\Users` や他の `C:\AIWS` フォルダは物理的に不可視。
- 非 root ユーザー（`agent`）・`cap_drop: [ALL]`・`no-new-privileges: true`・メモリ/CPU/PID 上限付きで起動。
- Web ダッシュボードはホストの **`127.0.0.1:7990`** のみに公開（ホスト側の `:7900` と衝突せず、LAN にも露出しない）。
- コンテナ内からホストの `review_pipelines` 等へ繋ぐ場合は `http://host.docker.internal:8765` を利用可能。

## クイックスタート（サブスク定額ログイン推奨・PowerShell）

1. **Docker Desktop を起動**する。
2. 対象プロジェクトだけを指定して起動（API キーは**未設定のまま**で OK）：
   ```powershell
   cd C:\AIWS\tools\multiagents
   .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Rebuild
   ```
3. **初回だけ**コンテナ内でサブスク認証を通す（認証情報は Docker ボリューム `claude_auth` / `codex_auth` に永続化され、2回目以降は再ログイン不要です）：
   ```bash
   # Claude Code（Pro / Max サブスク）
   claude
   # → 初回ログイン画面の URL を Windows ブラウザで開いて承認し、コードを貼り付け

   # Codex CLI（ChatGPT Plus / Pro サブスク）
   codex login --device-auth
   # → 表示された URL とデバイスコードを Windows ブラウザで入力
   ```
4. 確認・利用：
   ```bash
   multiagents status
   claude
   ```
   ブラウザで **http://127.0.0.1:7990** を開くと、このサンドボックス専用のダッシュボードが見えます。

> **従量 API キーで使う場合**：`ANTHROPIC_API_KEY` / `OPENAI_API_KEY` を環境変数または `docker/.env` に設定すると、そちらが優先されます。

## 停止・完全初期化

```powershell
# 停止のみ（認証ボリューム claude_auth / codex_auth と状態ボリュームを保持）
.\docker\sandbox.ps1 -Down

# コンテナ＋全ボリューム（認証・SQLite DB 含む）を丸ごと破棄して初期化
.\docker\sandbox.ps1 -Reset
```

## 補足
- `sandbox.ps1` は誤って `C:\`・`C:\Users`・`C:\AIWS` のような広すぎるフォルダをマウントしないようガードしています。
- テンプレート（`~/.multiagents/agent-templates.json`）をコンテナ内へ持ち込みたい場合は、ホストの `http://127.0.0.1:7990` の Templates タブから登録するか、`docker-compose.yml` に `:ro` マウントを追記してください。
