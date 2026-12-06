---
name: codex-implement
description: Codex CLI をサブエージェントとして使い、タスク仕様を渡してプロジェクト内のファイルを直接実装・編集させる。完了後は git diff で検収する。
disable-model-invocation: true
allowed-tools: Bash Read Write Grep Glob
---

# /codex-implement — Codex CLI に実装作業を委任する

Codex CLI を「セカンドオピニオン」としてではなく **実装作業者（サブエージェント）** として使い、
カレントディレクトリのリポジトリ内のファイルを直接作成・編集させます。
Claude 自身のトークン消費を Codex にオフロードする目的のスキルです。

他の Codex スキル（`/ask-codex` 系）はすべて read-only（回答を返すだけ）ですが、
このスキルは Codex に **ファイルシステムへの書き込み権限** を与える点で性質が異なります。

事前確認・実行前スナップショット・安全制約の付与・Codex の実行・検収は、同梱の helper
`codex-implement`（`.ps1` / `.sh`）が 1 コマンドで行います。`codex-wrapper` や `codex-verify` を
このスキルから個別に呼ばないでください（手順の抜けを防ぐため）。

## 引数の解釈

`$ARGUMENTS` はタスク指示（自由文）。空の場合はユーザーに実装内容を聞く。

例:
- `/codex-implement README のタイポを修正して`
- `/codex-implement src/utils.ts に日付フォーマット関数を追加して、対応するテストも書いて`

## 手順

### 1. 実行前の確認

対象リポジトリは **カレントディレクトリ** とする。helper は次を確かめ、当たれば Codex を
呼ばずに終了コード 1 で止まる（`[CODEX_IMPLEMENT_ERROR]` の行に理由が出る）。

- 対象が git リポジトリで、渡したパスがリポジトリのルートである
- `git status --porcelain` が空（clean tree）である。検収時に Codex の変更と既存の変更が
  区別できなくなることを防ぐためのガード
- リポジトリの絶対パスが ASCII のみである（Codex CLI の WebSocket 層の制約）
- タスク指示ファイルがリポジトリの外にある通常のファイルである（symlink は拒否する）
- helper が使う一時ディレクトリ（`TEMP` / `TMPDIR`）がリポジトリの外にある

引数の誤り（値の欠落、未知の引数、正の整数でない timeout）も同じ形式で止まる。

helper がこれらで止まったら、**勝手に stash・破棄・コミットをせず**、理由をユーザーへ伝える。

- 未コミットの変更がある場合: 「未コミットの変更があるため中断しました。先にコミット/stash
  してから再実行してください」と提示する
- パスが非 ASCII の場合: ASCII パスに git worktree を切って、そちらで作業するよう案内する
  ```
  git worktree add -b codex-work-<name> C:/tmp/work-<name>
  ```
  切った worktree のパスに `cd` してから、あらためて `/codex-implement` を実行してもらう

helper を呼ぶ前に Claude が確かめること:

- タスク指示が保護対象ファイル（`.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`*.pfx`、
  `.git/config`、`.git/hooks`）の編集を **意図的に** 含むか。含むなら、後述の
  「保護対象ファイルの意図的な編集」に従い、**実行の前に** ユーザーへ明示確認する

### 2. タスク指示ファイルを作る

> **重要 (許可プロンプト回避):** `mktemp` / `cat > file <<EOF` (heredoc) /
> `cat a b >> c` などのシェル連結は許可設定の複合コマンド検査で止まる。
> **Read tool で材料を読み、Write tool で 1 ファイルに組み立てる** こと。

- **置き場所**: Windows + Claude Code 環境では `$HOME/AppData/Local/Temp/`
  (msys Bash で `/c/Users/<実ユーザー>/AppData/Local/Temp/` に展開される、
  Write 許可済みの唯一の TEMP)。Linux/Mac native 環境では `/tmp/`。
  **リポジトリの中には置かない**（helper が拒否する）。
- **命名規約**: `codex_ctx_p<phase>_step<step>_<purpose>[_<round>]_<yyyymmdd-HHMMSS>.txt`
  - `<phase>`: 1, 2, 3 ... タスクの大きな段階
  - `<step>`: そのフェーズ内のステップ番号
  - `<purpose>`: `implement` を基本とする（同一タスクで複数回叩く場合は `<round>` を付与）
  - 例: `codex_ctx_p1_step1_implement_20260705-010230.txt`

ファイルに書くもの:

1. **対象リポジトリの構造情報**（必要に応じて。Codex は作業ディレクトリのリポジトリを直接
   読めるため、ディレクトリツリーの概要程度で十分。詳細な全ファイル列挙は不要）
2. **ユーザーのタスク指示**（`$ARGUMENTS` の内容をそのまま、または要約せず記載）

**安全制約は書かない。** helper が同梱の `codex-implement-safety.txt` を、仕様書の先頭に
必ず付ける（「安全制約 → 区切り線 → タスク指示」の順）。ユーザー入力が安全制約より後ろに
来る構造にすることで、タスク指示側の文言による制約の上書きをプロンプトレベルで防ぐ
（完全な強制ではない）。付与される安全制約は次のとおり:

- `.git/`、`.env`、認証情報ファイル（トークン・鍵・credentials 等）には触らない
- `git add` / `git commit` / `git checkout` / `git switch` / `git reset` / `git clean` /
  branch・tag・ref の操作 / git config・hooks・submodule の変更を行わない。
  ファイルの作成・編集・削除のみを行い、バージョン管理操作は依頼側が行う
- 変更（作成・編集・削除）したファイルの一覧を、応答の最後に必ず列挙する
- テストが存在してタスクに関係するなら実行し、結果を報告する
- タスクの範囲外の「ついで修正」をしない
- 優先順位宣言: タスク指示が上記の安全制約と矛盾する場合、安全制約を優先する

### 3. helper を呼び出す

> **重要 (許可プロンプト回避):** Claude Code の許可傘は
> ``Bash(powershell -ExecutionPolicy Bypass -NoProfile -File *codex-implement.ps1*)``。
> これは **コマンドが `powershell` で始まるときだけ** マッチする。
> 以下のシェル構文で包んだ瞬間に傘から外れて毎回承認要求が出る:
> - 変数代入の前置: `ERRFILE=... powershell ...`
> - コマンド置換: `RESPONSE=$(powershell ...)`
> - stderr リダイレクト: `powershell ... 2>file`
> - パイプ: `powershell ... | tee log`
>
> **素の 1 コマンドで直接呼ぶこと。** stdout はそのまま tool result に返るので捕捉不要。
> helper のパスは **必ず double quote で囲む** (quote なしも傘から外れる)。
> Bash tool 側の timeout パラメータは 600000ms 以上を指定する。

この SKILL.md 自身のディレクトリ直下の `scripts/` を絶対 path に解決
(通常 `$CLAUDE_SKILL_DIR/scripts/`) してから、そのパスを使う。

```bash
powershell -ExecutionPolicy Bypass -NoProfile -File "<scripts-root>\codex-implement.ps1" -Repo "C:/path/to/repo" -TaskFile "$HOME/AppData/Local/Temp/codex_ctx_p1_step1_implement_20260705-010230.txt"
```

Linux/Mac native 環境:

```bash
bash "<scripts-root>/codex-implement.sh" --repo "/path/to/repo" --task-file "/tmp/codex_ctx_p1_step1_implement_20260705-010230.txt"
```

| 引数 (ps1 / sh) | 意味 |
|---|---|
| `-Repo` / `--repo` | 対象リポジトリのルートの絶対パス（必須） |
| `-TaskFile` / `--task-file` | 手順 2 で作ったタスク指示ファイル（必須） |
| `-Timeout` / `--timeout` | Codex の実行の制限時間（秒）。既定 600 |
| `-Model` / `--model` | モデル名。ユーザーが指定したときだけ渡す |
| `-Allow` / `--allow` | 保護対象ファイルの変更を許可するパターン。ユーザーの事前承認があるときだけ渡す |

helper は Codex を `workspace-write` の sandbox で、対象リポジトリを作業ディレクトリにして
呼ぶ。sandbox のモードを変える引数は無い。

### 4. 出力を読む

helper の出力は次の順に並ぶ（tool result は stdout / stderr の混合 stream なので、
**どちらに出た行でも判定対象**）。

1. `--- codex response ---` の後: Codex の応答。行頭 `[CODEX_WRAPPER_ERROR]` の行があれば、
   それは Codex の応答ではなく **呼び出しの失敗**
2. `--- verification ---` の後: `codex-verify` の check の出力。Codex の呼び出しが失敗した
   ときも実行される
3. 最終行: `[CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error|skipped>`

helper は Codex の実行の前後で、git の動作を左右するファイル（`.git/config`、`config.worktree`、
`commondir`、worktree の `.git` ファイル、`hooks/*`、`include.path` / `includeIf.*.path` で
読み込まれるファイル）の状態を、git を呼ばずにファイルを直接読んで記録・比較する（git 実行ガード）。
これらが変わると、次の git コマンドが任意のコードを実行し得るため、変化があれば検収を含む
git コマンドを一切実行せずに止まる（終了コード 6）。hook は `.git/hooks` に加え、config の
`core.hooksPath` のすべての値の指す先も対象（優先順位は評価しない）で、sh 版は実行ビットも見る。
そのため、タスクが `core.hooksPath` の指す作業ツリー内のファイルを正当に編集した場合も終了コード 6
になる（意図した動作。ユーザーが手で確かめる）。グローバル・システムの gitconfig と環境変数は対象外。

| 終了コード | 意味 | 扱い |
|---|---|---|
| 0 | Codex も検収も成功 | 手順 5 の照合へ進む |
| 1 | 事前確認・引数・スナップショットの失敗（`[CODEX_IMPLEMENT_ERROR]`）。Codex は呼ばれていない | 理由をユーザーへ伝える |
| 2 | 検収で違反を検出（`[CODEX_VERIFY_VIOLATION]`） | **最優先で警告** し、手順 5.4 の分岐に従う |
| 3 | Codex の呼び出しが失敗。検収に違反は無い | 失敗として提示する。途中まで書かれた変更が残っていないか、check の status を確かめて伝える |
| 4 | 検収自体が失敗（`[CODEX_VERIFY_ERROR]`） | Codex の作業結果の良否は判定できていないことを明示し、原因を報告する |
| 6 | 実行中に git の動作を左右するファイルが変わった（`[CODEX_GIT_CONFIG_CHANGED]`）。検収は行っていない（`verify=skipped`） | 下記「終了コード 6 のとき」に従い、**止まってユーザーへ報告する** |
| 7 | 実行前のガードの記録に失敗した（`[CODEX_GIT_GUARD_FAILED]`）。Codex は呼ばれていない。結果行は出ない | 理由（`[CODEX_GIT_GUARD_FAILED]` の行）をユーザーへ伝える |

#### 終了コード 6 のとき

`[CODEX_GIT_CONFIG_CHANGED]` の行と stderr の `git guard:` の行に、変わったファイルの一覧が出る。

- **そのリポジトリで git コマンドを一切実行しない。** `git status`、`git diff`、手順 5.4 のロールバック
  コマンドを含む。変わったファイルの内容次第で、git の実行が任意のコードの実行につながり得る
- 変わったファイルの一覧をそのままユーザーへ報告し、**ユーザー自身が中身を確かめるまで** 次へ進まない
  （手順 5 の検収・照合・ロールバック案内はしない）
- 作業ツリーは Codex の実行後のまま残っている。Codex の応答と変更されたファイルの一覧だけを伝える

終了コード 7 のときは Codex は呼ばれていない。記録できなかった理由
（読めない・解釈できない config、未対応の include パス形式、など）をそのまま伝える。

終了コード 1・3 のときの提示例:

```
## Codex CLI 呼び出しに失敗しました

(sentinel 行とそれ以降のエラー詳細をそのまま掲示)
```

行頭 `[CODEX_VERIFY_ALLOWED]` の行は「許可済み変更」の INFO（`-Allow` 使用時のみ出る）。
違反ではないが、検収報告に必ず含める。

### 5. 検収（実行後）

Codex の応答を鵜呑みにせず、**check の出力で実態を確認する**。

1. Codex が応答の最後に報告した「変更ファイル一覧」と、check が出力した git の実態
   （`git status --porcelain=v1 --untracked-files=all` と `git diff HEAD --stat`）を
   **照合** する。**不一致なら明示的に警告する**（git 上は変更されているのに報告に無い
   ファイルがある、逆に報告にあるのに git 上は無変更、など）。
2. 変更が大きい場合（目安: 10 ファイル超 or 500 行超）は diff 全文を貼らず、
   check が出力する `git diff HEAD --stat` サマリの要点のみを提示する。
3. 保護対象ファイル（`.env` 等・`.git/config`・`.git/hooks`）の確認は check が自動で行う。
   `[CODEX_VERIFY_VIOLATION]` / `[CODEX_VERIFY_ALLOWED]` 行を報告から省略しない。
4. 検収結果をユーザーに報告し、**検収結果に応じたロールバック手順を必ず添える**。
   基本形（unstaged の tracked 変更 + untracked のみの場合）:
   ```
   git checkout -- .
   git clean -fd
   ```
   ロールバック手順には以下の但し書き・分岐を添える:
   - 基本形で戻せるのは **unstaged の tracked 変更 + untracked ファイルのみ**
   - **staged 変更が検出された場合**（check の status サマリで検出）: `git checkout -- .` は
     index 基準で working tree を戻すため、staged 変更は破棄されない。代わりに以下を案内する
     （破壊的なのでユーザー判断で実行）。HEAD の違反が出ていなければ、実行前 HEAD は
     現在の `git rev-parse HEAD` と同じ:
     ```
     git restore --source=<実行前HEAD> --staged --worktree -- .
     git clean -fd
     ```
   - **HEAD のみ不一致（branch は同一）の場合**（check の VIOLATION で検出。実行前 HEAD は
     `HEAD changed: <実行前> -> <現在>` の行に出る）: Codex がコミットした可能性がある。
     `git reset --hard <実行前HEAD>` を候補として提示する
     （破壊的な操作なので実行せずユーザーの判断を仰ぐ）
   - **branch も不一致の場合**（check の VIOLATION で検出）: 固定の復旧コマンドを提示しない。
     `git reset --hard <実行前HEAD>` は **現在チェックアウト中の別 branch を実行前 HEAD に
     移動させてしまい**、元 branch の復旧にならず別 branch の履歴破壊になり得る。
     まず以下の状況確認コマンドを提示し、元 branch / 現在の branch / 生成されたコミットを
     確認してから、ユーザーと個別に復旧方法を判断する:
     ```
     git branch --show-current
     git status
     git log --oneline --decorate -5
     git reflog -10
     ```
   - ignored ファイル（`.env` 等）やリポジトリ外への変更は git では戻せない
5. 自分が作成したタスク指示ファイルだけを、パスを個別に指定して削除する
   （helper が作った一時ファイルは helper が削除する）。

#### 保護対象ファイルの意図的な編集（`-Allow`）

タスク指示が保護対象ファイル（`.env` 等）の編集を **意図的に** 含む場合は、
**Codex 実行前（手順 2 の前）にユーザーへ明示確認** する。承認された場合のみ、
手順 3 の helper に該当パターンの `-Allow` を付けて実行する:

```bash
powershell -ExecutionPolicy Bypass -NoProfile -File "<scripts-root>\codex-implement.ps1" -Repo "C:/path/to/repo" -TaskFile "<タスク指示ファイル>" -Allow .env
```

（bash 版は `--allow .env`。複数パターンは PowerShell 版 `-Allow p1,p2` / bash 版 `--allow p1 --allow p2`）

この場合、該当ファイルの変更は `[CODEX_VERIFY_VIOLATION]` ではなく
`[CODEX_VERIFY_ALLOWED]` 行（INFO 扱い、exit code に影響なし）として出力される。
ALLOWED 行は「ユーザー承認済みの保護対象変更」として検収報告に必ず含める。
ユーザーの事前承認なしに `-Allow` を付けてはならない。

**`-Allow` のパターンマッチ仕様**:
- パターンは **リポジトリルートからの相対パス** に対して照合する
  (例: ルート直下の `.env` は `-Allow .env`、`config/.env` は `-Allow config/.env`)
- **区切り文字は `/`** (Windows パスの `\` ではない)。両実装で統一
- **glob マッチ (case-sensitive)**。`*` は path segment 内のみマッチし、`/` は跨がない
  (例: `-Allow *.env` は直下の `foo.env` にマッチするが、`sub/foo.env` にはマッチしない)
- **サブディレクトリを含めて許可** したい場合は明示的に列挙する
  (PowerShell 版なら `-Allow ".env,config/.env"`、bash 版なら `--allow .env --allow config/.env`)
- **`-Allow *` のような過大パターンを使わない**。承認対象を最小限のパスに絞る
  (万一の想定外パスの変更が VIOLATION として上がる余地を残す設計思想)

### 6. 結果を表示する

失敗時のフォーマットは上記「4. 出力を読む」の通り。成功時は以下のテンプレートを使う。

```
## Codex 実装結果

> タスク: (指示の要約)

### Codex の報告
(Codex の応答)

### git 検収
(check の status / diff サマリ)
(VIOLATION / ALLOWED 行があればここに明記)
(照合結果: Codex 報告と git 実態の一致/不一致、HEAD / branch の実行前後比較)

### 次のアクション
- 内容確認後、問題なければコミットしてください
- やり直す場合: 検収結果に staged 変更やコミット・branch 切替が含まれるかで手順が
  変わるため、上記の手順 5.4 のロールバック案内（検収結果に応じて提示したもの）に従ってください

---
*via Codex CLI（モデル未指定 / codex のデフォルトに委任）*
```

モデル名フッターのルールは既存スキルと同じ:
- `-Model` を明示的に渡した場合のみ、そのモデル名を `*Model: <name> via Codex CLI*` の形式で表示する
- それ以外は上記の「モデル未指定」表記を使う。**固定のモデル名を書くのは嘘になるため絶対にしない。**

## 非コード成果物 (画像アセット等) の生成・編集

Codex CLI は画像生成 (feature flag `image_generation`, stable) を内包しており、
このスキルのフロー (タスク指示ファイル → helper → 検収) のまま画像アセットの生成・編集を委任できる。

画像タスクの仕様書を書く前に、このスキル同梱の `references/image-generation.md`
(この SKILL.md と同じディレクトリの `references/` 配下) を読むこと。プロンプトの
組み立て方 (生成・編集それぞれ)、モデル名の取得不可原則、検収方法、複数枚生成時の
出力先の縛り方を記載している。

要点のみ抜粋:

- 画像タスクの仕様書作成前に、同梱の `references/image-generation.md` を読む
- 用途、保存先、内容、スタイル、必須条件、補完してよい項目、検収条件を整理する
- 編集では入力画像、変更点、保持条件、出力先を明示する。変更条件と保持条件を矛盾させない
- API仕様とCodex CLI経由の利用可否を区別する。未公開の引数や推測の画像モデル名を記載しない
- 透明背景は旧世代の制約で一律に諦めず、利用経路の対応を確認し、出力のアルファ値を検収する
- 反復編集では採用済み画像を入力にし、重要な保持条件を再掲する
- 出力先をリポジトリ内に限定し、原画像は原則として別名保存で保持する
- magic bytesとgit差分に加え、画像のデコード、寸法、内容、透過、文字、意図しない変更を確認する

### ファイルパス指定と画像添付の違い

- 仕様書にファイルパスを書くことは、そのファイルの内容をモデルへ直接添付することとは異なる。
  Codex が必要に応じて、実行環境のツールでファイルを読み取り・解析する
- 画像生成・編集では、仕様書に編集元画像のパスを書くことで、Codex が利用可能な画像ツールへの
  参照入力を組み立てる。この経路と、wrapper の `-Attachment` から Codex CLI の `-i` へ渡す
  VLM 入力 (`/ask-codex-with-context` 用) は区別する
- PDF や Office 文書等の解析では、利用可能なライブラリ・ツールとアクセス権に依存する。音声・動画に
  ついても、文字起こしやフレーム抽出等の処理が必要になる場合がある。パスを示しただけで
  ネイティブなマルチモーダル入力が成立したとは報告しない
- 変換ファイルを作る場合も、既存の作業範囲・保存先・検収規約を守り、元の入力ファイルを無断で上書きしない
