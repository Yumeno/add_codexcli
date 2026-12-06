---
name: codex-implement
description: Codex CLIを実装担当として明示的に起動し、cleanなGitリポジトリ内を最小権限で編集させて変更を独立検収する。ユーザーが「codex-implement」「Codexに実装させて」など実装委任を明示した場合に限って使う。
---

# Codex CLIへ実装を委任する

外部エージェントへ書き込み権限を渡す高リスク操作として扱う。ユーザーの明示指定なしに起動しない。

## 実行前チェック

事前確認、実行前スナップショット、安全制約の付与、Codexの実行、検収は、同梱のhelper `codex-implement`（`.ps1` / `.sh`）が1コマンドで行う。`codex-wrapper` や `codex-verify` をこのスキルから個別に呼ばない（手順の抜けを防ぐため）。

1. helperは次を確かめ、当たればCodexを呼ばずに終了コード1で止まる（`[CODEX_IMPLEMENT_ERROR]` の行に理由が出る）。
   - 対象がGitリポジトリで、渡したパスがリポジトリのルートである。
   - `git status --porcelain` が空（clean tree）である。
   - リポジトリの絶対パスがASCIIのみである。
   - タスク指示ファイルがリポジトリの外にある通常のファイルである（symlinkは拒否する）。
   - helperが使う一時ディレクトリ（`TEMP` / `TMPDIR`）がリポジトリの外にある。
   - 引数の誤り（値の欠落、未知の引数、正の整数でないtimeout）も同じ形式で止まる。
2. helperが止まったら、勝手にstash、破棄、上書き、コミットをせず、理由をユーザーへ伝える。パスが非ASCIIなら、ASCIIパスのworktreeへ移るよう案内する。
3. タスク、変更可能範囲、変更禁止範囲、受け入れ条件、実行すべきテストを、リポジトリの外のUTF-8の一時ファイル（タスク指示ファイル）へ具体的に記述する。安全制約は書かない。helperが同梱の `codex-implement-safety.txt` を仕様書の先頭に必ず付ける（`.git/`・`.env`・認証情報に触らない、git操作をしない、変更ファイル一覧を最後に列挙する、関係するテストを実行して報告する、範囲外の修正をしない、矛盾するときは安全制約を優先する）。
4. コミット、push、PR作成、依存追加、破壊的操作を許可しない。dangerous flagや承認回避フラグは既定で禁止する。必要なら個別にユーザー承認を得る。
5. タスクが保護対象ファイル（`.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`*.pfx`、`.git/config`、`.git/hooks`）の編集を意図的に含む場合は、実行の前にユーザーへ明示確認する。承認されたときだけ、helperへ `-Allow <パターン>`（bashは `--allow`）を渡す。パターンはリポジトリのルートからの相対パス（区切りは `/`）に対するglobで、最小限のパスに絞る。

## 実行

この `SKILL.md` のディレクトリ直下の `scripts/` を絶対パスへ解決し、同梱のhelperを単独コマンドで呼ぶ。現在の作業ディレクトリや共通 `$HOME/scripts` を前提にしない。

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File "<解決したscripts>\codex-implement.ps1" -Repo "C:/absolute/repo" -TaskFile "C:/absolute/task.txt"
```

```bash
bash "<解決したscripts>/codex-implement.sh" --repo "/absolute/repo" --task-file "/absolute/task.txt"
```

helperはCodexを `workspace-write` のsandboxで、対象リポジトリを作業ディレクトリにして呼ぶ。sandboxのモードを変える引数は無い。制限時間は `-Timeout` / `--timeout`（秒、既定600）、モデルは `-Model` / `--model`（ユーザーが指定したときだけ）で渡す。権限拡大や対話承認の自動化を行わない。

出力は次の順に並ぶ。

1. `--- codex response ---` の後: Codexの応答。行頭 `[CODEX_WRAPPER_ERROR]` の行があれば、応答ではなく呼び出しの失敗。
2. `--- verification ---` の後: `codex-verify` のcheckの出力（`HEAD` / ブランチの一致、保護対象ファイルのハッシュ比較、`git status --porcelain=v1 --untracked-files=all` と `git diff HEAD --stat` のサマリ）。Codexの呼び出しが失敗したときも実行される。
3. 最終行: `[CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error|skipped>`

helperはCodexの実行の前後で、gitの動作を左右するファイル（`.git/config`、`config.worktree`、`commondir`、worktreeの `.git` ファイル、`hooks/*`、`include.path` / `includeIf.*.path` で読み込まれるファイル）の状態を、gitを呼ばずにファイルを直接読んで記録・比較する（git実行ガード）。これらが変わると次のgitコマンドが任意のコードを実行し得るため、変化があれば検収を含むgitコマンドを一切実行せずに止まる（終了コード6）。hookは `.git/hooks` に加え、configの `core.hooksPath` のすべての値の指す先も対象（優先順位は評価しない）で、sh版は実行ビットも見る。そのため、タスクが `core.hooksPath` の指す作業ツリー内のファイルを正当に編集した場合も終了コード6になる（意図した動作。ユーザーが手で確かめる）。グローバル・システムのgitconfigと環境変数は対象外。

| 終了コード | 意味 |
|---|---|
| 0 | Codexも検収も成功 |
| 1 | 事前確認・引数・スナップショットの失敗。Codexは呼ばれていない |
| 2 | 検収で違反を検出（`[CODEX_VERIFY_VIOLATION]`） |
| 3 | Codexの呼び出しが失敗。検収に違反は無い |
| 4 | 検収自体が失敗（`[CODEX_VERIFY_ERROR]`） |
| 6 | 実行中にgitの動作を左右するファイルが変わった（`[CODEX_GIT_CONFIG_CHANGED]`、`verify=skipped`）。検収は行っていない |
| 7 | 実行前のガードの記録に失敗した（`[CODEX_GIT_GUARD_FAILED]`）。Codexは呼ばれていない。結果行は出ない |

終了コード6のとき: `[CODEX_GIT_CONFIG_CHANGED]` の行とstderrの `git guard:` の行に、変わったファイルの一覧が出る。**そのリポジトリでgitコマンドを一切実行しない**（`git status`、`git diff`、ロールバックのコマンドを含む。変わったファイルの内容次第で、gitの実行が任意のコードの実行につながり得る）。一覧をそのままユーザーへ報告し、ユーザー自身が中身を確かめるまで検収・照合・ロールバック案内へ進まずに止まる。終了コード7のときはCodexは呼ばれていない。記録できなかった理由をそのまま伝える。

## 独立検収

1. Codexの成功申告を根拠に完了扱いしない。
2. helperの終了コードと `--- verification ---` 以降の出力で判定する。
3. 行頭 `[CODEX_VERIFY_VIOLATION]` があれば禁止操作（コミット・branch切替・保護対象改変等）が発生している。最優先で警告する。行頭 `[CODEX_VERIFY_ERROR]` は検収自体の失敗で、Codexの作業結果の良否は判定できていない。`[CODEX_VERIFY_ALLOWED]` は事前承認済み変更のINFOで、報告に必ず含める。終了コード3のときは、途中まで書かれた変更が残っていないかをcheckのstatusで確かめて伝える。
4. Codexが応答末尾に列挙した変更ファイル一覧とcheckの実態を照合する。不一致なら明示的に警告する。
5. 依頼外変更、秘密情報、生成物、依存追加、危険なコマンド、テスト弱体化を検査する。
6. 既存環境で受け入れ条件に対応するテストを実行する。新しいテスト依存を勝手に追加しない。
7. 問題があれば、変更内容を保持したまま具体的に報告する。無断でresetやcheckoutを行わない。検収結果と検収結果に応じたロールバック手順（unstaged / staged / commit・branch切替の各分岐）をユーザーへ添える。
8. 自分が作成したタスク指示ファイルだけを、絶対パスと対象範囲を確認して削除する（helperが作った一時ファイルはhelperが削除する）。

## 画像アセットの生成・編集

Codex CLIは画像生成を内包しており、このスキルのフローのまま画像の生成・編集を委任できる。仕様書を書く前に、この `SKILL.md` のディレクトリ直下の `references/image-generation.md` を読む。

- 画像タスクの仕様書作成前に、同梱の `references/image-generation.md` を読む。
- 用途、保存先、内容、スタイル、必須条件、補完してよい項目、検収条件を整理する。
- 編集では入力画像、変更点、保持条件、出力先を明示する。変更条件と保持条件を矛盾させない。
- API仕様とCodex CLI経由の利用可否を区別する。未公開の引数や推測の画像モデル名を記載しない。
- 透明背景は旧世代の制約で一律に諦めず、利用経路の対応を確認し、出力のアルファ値を検収する。
- 反復編集では採用済み画像を入力にし、重要な保持条件を再掲する。
- 出力先をリポジトリ内に限定し、原画像は原則として別名保存で保持する。
- magic bytesとgit差分に加え、画像のデコード、寸法、内容、透過、文字、意図しない変更を確認する。

### ファイルパス指定と画像添付の違い

仕様書にファイルパスを書くことは、そのファイルの内容をモデルへ直接添付することとは異なる。Codexが必要に応じて、実行環境のツールでファイルを読み取り・解析する。

画像生成・編集では、仕様書に編集元画像のパスを書くことで、Codexが利用可能な画像ツールへの参照入力を組み立てる。この経路と、wrapperのAttachmentからCodex CLIの`-i`へ渡すVLM入力(`ask-codex-with-context`用)は区別する。

PDFやOffice文書等の解析では、利用可能なライブラリ・ツールとアクセス権に依存する。音声・動画についても、文字起こしやフレーム抽出等の処理が必要になる場合がある。パスを示しただけでネイティブなマルチモーダル入力が成立したとは報告しない。

変換ファイルを作る場合も、既存の作業範囲・保存先・検収規約を守り、元の入力ファイルを無断で上書きしない。
