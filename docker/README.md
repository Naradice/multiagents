# multiagents Docker Sandbox

Windows ホストの他フォルダを隔離した状態で `multiagents`（Broker + Claude Code / Codex CLI + Web ダッシュボード）を実行するための Docker テンプレートです。

## 隔離される内容
- コンテナから見えるホストファイルは **`-ProjectDir` で指定した 1 プロジェクトのみ**（`/workspace`）。`C:\Users` や他の `C:\AIWS` フォルダは物理的に不可視。
- 非 root ユーザー（`agent`）・`cap_drop: [ALL]`・`no-new-privileges: true`・メモリ/CPU/PID 上限付きで起動。
- Web ダッシュボードはホストの **`127.0.0.1:7990`** のみに公開（ホスト側の `:7900` と衝突せず、LAN にも露出しない）。
- コンテナ内からホストの `review_pipelines` 等へ繋ぐ場合は `http://host.docker.internal:8765` を利用可能。

## クイックスタート（PowerShell）

1. **Docker Desktop を起動**する。
2. API キーを環境変数にセット（または `docker/.env.example` を `docker/.env` にコピーして記入）：
   ```powershell
   $env:ANTHROPIC_API_KEY = "sk-ant-..."
   $env:OPENAI_API_KEY = "sk-..."
   ```
3. 対象プロジェクトだけを指定して起動（初回はイメージをビルド）：
   ```powershell
   cd C:\AIWS\tools\multiagents
   .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Rebuild
   ```
4. コンテナ内の `/workspace` シェルに入ったら確認・実行：
   ```bash
   multiagents status
   claude
   ```
   ブラウザで **http://127.0.0.1:7990** を開くと、このサンドボックス専用のダッシュボードが見えます。

## 停止・完全初期化

```powershell
# 停止のみ（状態ボリュームは保持）
.\docker\sandbox.ps1 -Down

# コンテナ＋状態ボリューム（SQLite DB 等）を丸ごと破棄して初期化
.\docker\sandbox.ps1 -Reset
```

## 補足
- `sandbox.ps1` は誤って `C:\`・`C:\Users`・`C:\AIWS` のような広すぎるフォルダをマウントしないようガードしています。
- テンプレート（`~/.multiagents/agent-templates.json`）をコンテナ内へ持ち込みたい場合は、ホストの `http://127.0.0.1:7990` の Templates タブから登録するか、`docker-compose.yml` に `:ro` マウントを追記してください。
