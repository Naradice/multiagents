# multiagents Docker Sandbox

Windows ホストの他フォルダを隔離した状態で `multiagents`（Broker + Claude Code / Codex CLI + Web ダッシュボード）を実行するための Docker テンプレートです。

## 隔離される内容
- コンテナから見えるホストファイルは **`-ProjectDir` で指定した 1 プロジェクトのみ**（`/workspace`）。`C:\Users` や他の `C:\AIWS` フォルダは物理的に不可視。
- 非 root ユーザー（`agent`）・`cap_drop: [ALL]`・`no-new-privileges: true`・メモリ/CPU/PID 上限付きで起動。
- Web ダッシュボードはホストの **`127.0.0.1:7990`** のみに公開（ホスト側の `:7900` と衝突せず、LAN にも露出しない）。起動ごとに自動生成されるトークン付き URL（`?token=...`）で認証され、`Host` / `Origin` / `Content-Type` 検証と `/workspace` 配下への `project_dir` 制限も有効。
- コンテナ内からホストの `review_pipelines` 等へ繋ぐ場合は `http://host.docker.internal:8765` を利用可能。

## クイックスタート（サブスク定額ログイン推奨・PowerShell）

1. **Docker Desktop を起動**する。
2. 対象プロジェクトだけを指定して起動（API キーは**未設定のまま**で OK）：
   ```powershell
   cd C:\AIWS\tools\multiagents
   .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Rebuild
   ```
3. **初回だけ**コンテナ内でサブスク認証を通す（認証情報は Docker ボリューム `claude_auth` / `codex_auth` / `gemini_auth` に永続化され、2回目以降は再ログイン不要です）：
   ```bash
   # Claude Code（Pro / Max サブスク）
   claude
   # → 初回ログイン画面の URL を Windows ブラウザで開いて承認し、コードを貼り付け

   # Codex CLI（ChatGPT Plus / Pro サブスク）
   codex login --device-auth
   # → 表示された URL とデバイスコードを Windows ブラウザで入力

   # Antigravity CLI（個人 Google AI Pro / Ultra 等）
   agy
   # → 表示された認可 URL を Windows ブラウザで開いて承認し、コードを貼り付け
   ```

> **会社環境で Gemini CLI (`@google/gemini-cli`) も入れる場合（オプション）**：
> `$env:INSTALL_GEMINI = "1"`（または `docker/.env` に `INSTALL_GEMINI=1`）を設定して `-Rebuild` してください。
> 法人向け Gemini Code Assist を利用する場合は、ホストの環境変数（または `docker/.env`）に `GOOGLE_CLOUD_PROJECT`（必要なら `GOOGLE_CLOUD_LOCATION` も）を設定すると自動でコンテナへ引き継がれます。
> 初回ログインはコンテナ内で `gemini` を起動（必要なら `/auth` で「Login with Google」を選択）し、表示された OAuth URL をブラウザで開いた後、リダイレクト先の `http://localhost:...` URL を別ターミナルからコンテナ内で `curl "<URL>"` すると認証完了します（認証は `gemini_auth` ボリュームに永続化されます）。
4. 確認・利用：
   ```bash
   multiagents status
   claude
   ```
   ブラウザで **http://127.0.0.1:7990** を開くと、このサンドボックス専用のダッシュボードが見えます。

> **従量 API キーで使う場合**：`ANTHROPIC_API_KEY` / `OPENAI_API_KEY` を環境変数または `docker/.env` に設定すると、そちらが優先されます。

## GPU 選択・メモリ指定（オプション）

デフォルトでは GPU はマウントされません（GPU なしの会社 PC 等でもそのまま動作します）。
NVIDIA GPU を使う場合は `-Gpu` で割り当てる GPU を指定できます：

```powershell
# 利用可能な GPU 一覧を確認（GPU 0 / GPU 1 の番号確認）
.\docker\sandbox.ps1 -ListGpus

# GPU 1（例: RTX 3060 Ti）だけ割り当て、メモリ上限を 8GB にして起動
.\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Gpu 1 -MemLimit 8g

# 複数指定や全 GPU 指定
.\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Gpu 0,1
.\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Gpu all
```

> **Windows Docker Desktop（WSL2）での補足**：WSL2 は `/dev/dxg` 経由で GPU を共有するため、コンテナ内の `nvidia-smi -L` 自体は全 GPU を表示しますが、`-Gpu 1` 指定時は `CUDA_DEVICE_ORDER=PCI_BUS_ID` と `CUDA_VISIBLE_DEVICES=1` が自動設定されるため、PyTorch / CUDA / Ollama 等の実処理は指定した GPU のみを使用します。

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
