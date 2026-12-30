# multiagents Docker Sandbox

Windows ホストの他フォルダを隔離した状態で `multiagents`（Broker + Claude Code / Codex CLI + Web ダッシュボード）を実行するための Docker テンプレートです。

## 構成（2つの層）

| 層 | 場所 | image / コンテナ | 中身 |
|---|---|---|---|
| ベースの層（プロファイル①） | `docker/base/` | `sandbox-base:local` / `sandbox-base` | CLI（Claude / Codex / agy）、非 root、`cap_drop: ALL`、メモリ・CPU・PID の上限、認証のボリューム、`/data`・`/out` のマウント、GPU の指定。**multiagents のコードを含まない**（build context が `docker/base` だけ） |
| multiagents の層（プロファイル②） | `docker/` | `multiagents-sandbox:local` / `multiagents-sandbox` | `FROM sandbox-base:local` に、このリポジトリ（`/opt/multiagents`）、Broker、ダッシュボードを足したもの。compose は `extends` でベースのサービスを引き継ぐ |

- 認証のボリューム（`docker_claude_auth`、`docker_codex_auth`、`docker_gemini_auth`）は①と②で共有します（名前を固定。①の起動時に「created for project "docker"」という警告が出ますが、同じボリュームを使っているだけです）。
- 同時に動かすサンドボックスは1つ（WSL2 のメモリのため）。もう一方が動いていると、起動の前に止まります（`-AllowConcurrent` で外せます）。
- `sandbox.ps1 -Rebuild` はベースの層から順に作り直します。素の `docker compose build` を使うときは、先に `docker/base/docker-compose.yml` を build してください。
- 共通の処理（マウントのガード、実行 ID、`/data`・`/out`、GPU、`RUN.md`）は `docker/base/sandbox-lib.ps1` にあり、①と②の両方が使います。確認：`pwsh -File docker/base/sandbox-lib.tests.ps1`（`bun test` からも実行）。

## プロファイル①：コンテナ1つ＋CLI 1つ（`docker/base/run.ps1`）

Broker もチームも使わず、CLI を非対話で1回動かします。実行ごとにコンテナを作り直し、終わったら止めます（ボリュームは残す）。

```powershell
.\docker\base\run.ps1 -Workspace C:\AIWS\research\sandbox\<研究> `
    -Data <名前>=D:\Data\<研究>\datasets\<名前>\<版>@<MANIFEST.sha256 の sha256> `
    -PolicyRepo <研究のリポジトリの URL> `
    -OutRoot D:\Data\<研究>\runs -RunName <短い名前> -PromptFile .\task.md
# ログインだけしたいとき（出力フォルダなし）
.\docker\base\run.ps1 -Workspace C:\AIWS\research\sandbox\<研究> -Shell
```

計画の frontmatter の `executor:` と引数の対応：

| `executor:` のキー | 引数 | 備考 |
|---|---|---|
| `profile: base` | `docker/base/run.ps1` | `multiagents` なら `docker/sandbox.ps1 -TeamSpec` |
| `cli` | `-Cli claude\|codex\|none` | `codex` は 2026-12-29 以降に確認（未確認）。`none` は下の「LLM の無い実行」 |
| `command` | `-Command "<コマンド>"` | `-Cli none` のときだけ。`/workspace` で `bash -c` で動かす |
| （前の実行） | `-PrevRun name=<前の実行の出力フォルダ>,...` | `/in/<name>` に読み取り専用。①②とも |
| `stage: 2` | `-OutRoot`（と `-Data`） | 段階1は `sandbox.ps1` を `-OutRoot` なしで |
| `workspace` | `-Workspace` | sandbox の clone。`/workspace` にマウント |
| `data[].name` / `data[].path` / `data[].manifest_sha256` | `-Data name=path@sha256,...` | 宣言したものだけ、確かめてから `/data/<name>` に読み取り専用 |
| （データの方針） | `-PolicyRepo <URL>`（`-PolicyBranch main`、`-PolicyFile policy/data.yaml`） | `-Data` があるときは必須。下の「入力の確かめ」 |
| `run_id` | `-RunId <ID>` / `auto`＋`-RunName` | `<YYYYMMDD-HHMM>_<短い名前>[_sm<ID>]` |
| `mem` | `-Mem 4g` | 既定 4g |
| `gpu` | `-Gpu none\|0\|1\|all` | |
| `push: host` | （なし） | コンテナの中からは push しない。ホストの担当が作業ブランチを push |

### 入力の確かめ（データの取り決め S7、マウントの前）

`-Data` で宣言した版ごとに、次をすべて通ったときだけマウントします。1つでも違えば、出力フォルダもコンテナも作らずに止まります。

1. 宣言に `@<sha256>`（その版の `MANIFEST.sha256` のファイルの sha256）がある。
2. パスに `_staging` を含まない。最後のフォルダが版の名前（英小文字・数字・`-`・`_`）。junction / symlink を含まない。
3. **データの方針**に、そのパスと同じハッシュで載っている（`restricted: true` の版は、holdout の承認の確かめがまだ無いので拒否）。方針は `-PolicyRepo` の `main` を、ホストの一時的な bare clone で読みます。**作業先の clone からは読みません**（コンテナから `origin/main` や `.git/config` を書き換えられるため）。作業先やデータと重なるローカルのパスは拒否します。
4. `MANIFEST.sha256` のハッシュが宣言と一致し、**全ファイルの sha256** がマニフェストと一致する（余分・欠けも止める）。マニフェストの形は保全の道具（`ops/preservation/preserve.py`）と同じ「`<sha256>␣␣<相対パス>`」。当面は大きさに関係なく毎回すべて（人の決定 2026-12-06）。確かめ方は `Assert-DataInputs -Mode` で、境目と軽い確かめを後で足せます。

方針のファイル（`policy/data.yaml`）で起動の口が読むのは `datasets:` だけです（`- key: value` の並び。引用は単引用符か、引用なし）：

```yaml
datasets:
  - name: fx_usdjpy
    version: v1
    path: 'D:\Data\finance\datasets\fx_usdjpy\v1'
    manifest_sha256: <64桁>
    restricted: false
```

`RUN.md` には、image の ID、方針の commit、入力ごとの版・ハッシュ・確かめ方・結果と、保全の台帳の `inputs` にそのまま写せる JSON が出ます。

- `/out` は `<OutRoot>\<実行 ID>`。**既にあれば何も始めずに止まります**。作業先やデータの中は指定できません。
- `/out` には `PROMPT.md`、CLI の出力（`cli.jsonl`、`cli.stderr`）、終わった後にホストが書く `RUN.md`（実行 ID、作業先の commit の前後と一覧、`.git/config` が変わっていないか、時間、cgroup のメモリの最大、出力の大きさ、起動時のプロセス）が残ります。
- git はコンテナの中のグローバル設定で `safe.directory` を許可します（作業先の `.git/config` は変えません）。

### LLM の無い実行（`-Cli none -Command`）

長い計算を、チームの節目から切り出して動かすための入口です（起動役 その2 の R1）。CLI は起動しません。

```powershell
.\docker\base\run.ps1 -Workspace C:\AIWS\research\sandbox\<研究> -Cli none `
    -Command "python3 scripts/compute.py --out /out" -OutRoot D:\Data\<研究>\runs -RunName <短い名前> `
    -PrevRun prep=D:\Data\<研究>\runs\<準備の実行 ID>
```

- コマンドは環境変数で渡し、`timeout`（`-TimeoutMinutes`）の下で `bash -c` で動かします。出力は `/out/command.log`、コマンドは `/out/COMMAND.txt` と `RUN.md` に残ります。終了コードはコマンドのもの（124 は時間切れ）。
- `RUN.md` に、終わった後のコンテナの中の CLI のプロセスの有無を書きます。
- `-PrevRun` のフォルダは、`RUN.md` がある（終わった実行の）フォルダだけ。junction・symlink、作業先・データ・新しい出力フォルダと重なるものは拒否します。
  - 例外は1つ：フォルダが `-OutRoot` の下にあるとき、`-OutRoot` **より上** の **ボリュームのマウント点**（例：別のボリュームを載せた `D:\Data`）は通します。`-OutRoot` そのもの、その下、`-OutRoot` より上の普通の junction・symlink は拒否します。`-Data` には、この例外はありません。

## プロファイル②で `/data`・`/out` を使う（`sandbox.ps1`）

```powershell
# 段階2のマウントで、チームを非対話で1回動かす（全員 approved で終わり、RUN.md を書く）
.\docker\sandbox.ps1 -ProjectDir C:\AIWS\research\sandbox\<研究> `
    -Data <名前>=D:\Data\<研究>\datasets\<名前>\<版>@<MANIFEST.sha256 の sha256> -PolicyRepo <研究のリポジトリの URL> `
    -OutRoot D:\Data\<研究>\runs -RunName <短い名前> `
    -TeamSpec C:\AIWS\research\sandbox\<研究>\<spec>.json
```

- `-Data` の確かめは①と同じ（上の「入力の確かめ」）。`-PolicyRepo` が要ります。
- `-PrevRun name=<前の実行の出力フォルダ>` で、前の実行の出力を `/in/<name>` に読み取り専用で見せます（①と同じ決まり）。

- `-TeamSpec` は `create_team` と同じ形の JSON（`project_dir`、`agents`、`plan` など）。`-ProjectDir` の中なら、そのまま読みます。外（例：起動役の置き場）なら、新しい出力フォルダに `team-spec.json` として写し、`/out/team-spec.json` を読みます（研究のリポジトリにファイルを置かずに済む。`RUN.md` に元のパスと sha256）。コンテナの中で `docker/run-team.ts` が TeamRunner を動かし、ログを `/out/team/` に書きます（ホストの `multiagents-orch` はホストの Broker につながるため使いません）。
- `-TeamSpec` なしなら、これまでどおり対話のシェルが開きます。

## 収集のコンテナ（`docker/collect/collect.ps1`、データの取り決め S7 の 3-1）

足りないデータを、**方針に載った取得元からだけ** `_staging` に取ってくるコンテナです。LLM の CLI も git も鍵も入れません。ホストの担当が起動します（実験のチームは `DATA_REQUEST.md` を書くだけ）。

```powershell
.\docker\collect\collect.ps1 -Source <取得元の名前> -Version <版> `
    -DatasetsRoot D:\Data\<研究>\datasets -PolicyRepo <研究のリポジトリの URL> -PolicyFile <方針のパス> `
    -OutRoot D:\Data\<研究>
uns -RunName <短い名前>
```

- 方針（`main` のもの。読み方は `run.ps1` と同じ一時的な bare clone）の `sources:` に載った取得元だけを動かします。**取得のスクリプトも同じ commit から取り出す**ので、merge されたスクリプトだけが動きます。ブランチは `main` に固定で、引数では変えられません（`run.ps1` の `-PolicyBranch` に当たるものは無い）。方針の確かめは Docker に触る前に行うので、止まるときは何も作りません。
  ```yaml
  sources:
    - name: ecb_eurofxref
      dataset: ecb_eurofxref          # この取得元が書いてよいデータセット
      script: finance/collectors/ecb_eurofxref.py
      url_prefix: 'https://www.ecb.europa.eu/stats/eurofxref/'   # 複数は空白で区切る
      max_bytes: 20000000
      license: '...'
      terms: '<利用の条件の URL>'
  ```
- コンテナ（`sandbox-collect:local`、`python:3.12-alpine` に標準ライブラリだけ）：ルートは読み取り専用、`cap_drop ALL`、`no-new-privileges`、非 root、メモリ（既定 512m）・CPU・PID の上限。ホストから見えるのは、取り出したスクリプト（`/collector`、読み取り専用）と、新しく作った `<名前>\_staging\<版>`（`/staging`、**書けるのはここだけ**）。ホストの環境変数は渡しません（`COLLECT_*` の秘密でない値だけ）。
- スクリプトは `collectlib.fetch(url)`（方針の `url_prefix` の外、https 以外、`max_bytes` 超えは止める。読んだ URL とハッシュを記録）と `collectlib.output(名前)`（英小文字・数字・`.-_` だけ、上書きしない）を使います。宛先の強制（proxy）はまだ無く、これは記録と事故よけです（計画 §4.2、B）。
- 終わるとコンテナが `SOURCE.md` と `MANIFEST.sha256` / `MANIFEST.tsv`（保全の道具と同じ形・同じ並び）を書き、ホストが全ファイルを確かめて、`<OutRoot>\<実行 ID>\COLLECT.md`（image の ID と大きさ、cgroup のメモリの最大、読んだ URL、書けた場所の確かめ）を書きます。
- `<版>` か `_staging\<版>` が既にある、方針に無い取得元、版の名前が違う、ほかのサンドボックスが動いている、のどれでも、何も作らずに止まります。失敗したときは `_staging` を消さずに残します（消すのは人）。
- 公開と登録は Study Manager の保全の道具で行います：`preserve.py publish <_staging\版>` → `register <版> --study … --requirement …` → `catalog <版> --study … --origin collected`。
- 確かめ：`python -I docker/collect/test_collect.py` と `pwsh -File docker/collect/collect.tests.ps1`（どちらも `bun test` からも実行）。後者に `MULTIAGENTS_DOCKER_TESTS=1` を付けると、コンテナを実際に動かす2件（成功と失敗）も走ります。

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
