# 2026-12-06 Issue #49 codex-implement の helper 化

## 目的

`/codex-implement` は、SKILL.md の文章の手順として「clean tree の確認 → `codex-verify` の
snapshot → 安全制約を先頭に置いた仕様書の組み立て → `codex-wrapper` を `workspace-write` で
実行 → `codex-verify` の check」を別々のコマンドで行っていた。手順が文章にあるため、
呼び出す側が一部を飛ばしたり、安全制約の文面を書き落としたりしても、スクリプトは気づけない。

これを 1 コマンドの helper にまとめる。add_antigravitycli の `antigravity-implement` と
同じ考え方だが、実装は Codex 側の既存スクリプトの上に組んだ。

## 変更内容

- `scripts/codex-implement.sh` / `.ps1` (新規): 事前確認 → 仕様書の作成 → snapshot →
  wrapper → check → 一時ファイルの削除、を 1 コマンドで行う
- `scripts/codex-implement-safety.txt` (新規): Codex へ渡す仕様書の先頭に付ける安全制約。
  文面は従来の SKILL.md にあった 5 点と優先順位宣言のまま
- `scripts/tests/test-implement.sh` / `.ps1` (新規): 偽の `codex` を使う単体テスト
- `tools/sync-skill-scripts.sh` / `.ps1`: `codex-implement` スキルの同梱リストに 3 ファイルを追加
- `.claude/skills/codex-implement/SKILL.md`、`.agents/skills/codex-implement/SKILL.md`:
  helper を使う手順へ書き換え
- `README.md`: 安全設計とファイル構成の節を更新

`codex-wrapper` と `codex-verify` は変更していない。

## 仕様

引数は `--repo` / `--task-file` (必須)、`--model`、`--timeout` (既定 600)、`--allow`
(check へ渡す)。ps1 は `-Repo` `-TaskFile` `-Model` `-Timeout` `-Allow`。

事前確認で止まる条件 (終了コード 1、`[CODEX_IMPLEMENT_ERROR]`、Codex は呼ばない):

- 引数の誤り (値の欠落、未知の引数、正の整数でない timeout、モデル名に使えない文字)
- git リポジトリでない、渡したパスがルートでない、パスが非 ASCII、clean tree でない
- タスク指示ファイルが無い、空、リポジトリ内にある、symlink である
  (ps1 は親ディレクトリの reparse point も拒否)
- 一時ディレクトリ (`TMPDIR` / `TEMP`) がリポジトリ内を指す
  (ps1 は reparse point を通る場合も拒否)

出力は `--- codex response ---`、`--- verification ---`、最終行
`[CODEX_IMPLEMENT_RESULT] codex=<ok|failed(exit=N)> verify=<ok|violation|error>` の順。

| 終了コード | 意味 |
|---|---|
| 0 | Codex も検収も成功 |
| 1 | 事前確認・引数・snapshot の失敗。Codex は呼ばれていない |
| 2 | 検収で違反を検出 |
| 3 | Codex の呼び出しが失敗。検収に違反は無い |
| 4 | 検収自体が失敗 |

## 設計判断

### 既存の 2 スクリプトを残して上に重ねた

add_antigravitycli の helper は検収の処理を自分の中に持つ。こちらは `codex-verify` と
`codex-wrapper` をそのまま子プロセスとして呼ぶ形にした。既存のテスト (verify 25 件、wrapper)
がそのまま有効で、helper 側のテストは「正しい順序と引数で呼ぶか」に絞れる。

### 検収違反の終了コードは 2 のまま

`codex-verify` の check が違反で返す 2 を、helper でもそのまま使う。wrapper は時間切れで 2 を
返すが、helper では Codex の失敗をすべて 3 にまとめ、元の終了コードは結果行の
`failed(exit=N)` に出す。違反 (2) を検収自体の失敗 (4) や Codex の失敗 (3) より優先するのは、
複数が同時に起きたとき、最も先に伝えるべきものが違反だからである。

### Codex の呼び出しが失敗しても check を実行する

時間切れなどで途中まで書かれた変更が残り得る。失敗時こそ作業ツリーの状態を見せる必要がある。

### 安全制約をファイルに外出しした

従来は SKILL.md を読んだ呼び出し側が毎回書き写していた。helper が必ず先頭に付けるので、
書き落としが起きない。ただしプロンプトでの指示であり、技術的な強制ではない点は変わらない。
実際の制限は sandbox と、実行後の check による検出である。

### sandbox のモードを変える引数を持たせなかった

helper は常に `workspace-write` で呼ぶ。`danger-full-access` を helper 経由で選べる経路を
作らないためである。

### ps1 の引数を自前で解析する

型付きの `param()` だと、値の欠落や型の不一致は PowerShell が本体の実行前に処理し、
`[CODEX_IMPLEMENT_ERROR]` を出せない。`$args` を自前で解析し、bash 版と同じ形式に揃えた
(レビュー 1 回目の指摘)。

## レビュー (Codex、`-Cd` でこのリポジトリを読ませて実施)

3 回とも、#47 で定めた手順 (事前確認、実行前後の比較) を行った。事前確認は該当なし。
実行前後の `HEAD`、`git status --short --ignored`、`git diff HEAD --binary` のハッシュ、
未追跡だった新規 5 ファイルのハッシュは、3 回とも一致した。

1 回目: Critical 0、Major 2、Minor 3。すべて反映した。

- Major: リポジトリ外に置いた symlink を通して、リポジトリ内のファイルをタスク指示として
  読ませられる。task file の symlink を拒否する形にした。
- Major: ps1 の引数エラーが統一形式を通らない。上の「ps1 の引数を自前で解析する」のとおり。
- Minor: 一時ディレクトリがリポジトリ内を指すと、仕様書が一度リポジトリ内に作られる。
  仕様書を作る前に止めるようにした。
- Minor: `--- codex response ---` の前に snapshot の出力が出ていて、文書と合わない。
  snapshot の出力は失敗時だけ表示する形にした。
- Minor: bash 版で一時ファイルの削除に失敗すると、結果行と終了コードが失われ得る。
  削除の失敗は警告にとどめるようにした。

2 回目: Critical 0、Major 1。反映した。

- Major: ps1 で `TEMP` が junction 経由でリポジトリ内を指す場合に検出できない。task file と
  同じ reparse point の検査を `TEMP` にも適用した。

3 回目: Critical 0、Major 0。指摘なし。

## 検証

環境: Windows 11、Git Bash、Windows PowerShell 5.1、codex-cli 0.155.1。

- `test-implement.sh`: 23 / 23
- `test-implement.ps1`: 25 / 26。1 件は SKIP (「task file の symlink を拒否」。この環境の
  PowerShell では symlink を作れない)。junction を親に持つ task file のケースは通っている
- `test-skill-bundles.sh` / `.ps1`: PASS
- `test-verify.sh` / `.ps1`: 25 / 25 (既存の表示どおり、symlink を作れないケースは SKIP と
  表示されたうえで PASS に数えられている。この PR では変更していない)
- 実物の Codex での実行 (ps1、使い捨てリポジトリ、「ファイルを 1 つ新規作成する」タスク):
  初版、1 回目の修正後、2 回目の修正後に各 1 件、計 3 件。すべて終了コード 0、
  `codex=ok verify=ok`、check の status に作成したファイルだけが出た

### WSL (Linux) での検証 (PR 作成後に追加)

環境: WSL2 の Ubuntu 24.04、git 2.43.0、codex-cli 0.174.0 (Windows 側の 0.155.1 とは版が違う)。
リポジトリは Windows 側の作業ツリーを `/mnt/c/` 経由で使った。

- `test-implement.sh`: 23 / 23 (symlink のケースも実行された)
- `test-verify.sh`: 25 / 25
- `test-wrapper.sh`: 53 / 54。失敗は "Supports custom model flag" の 1 件で、テストが固定で
  指定するモデル名 `gpt-5.5` が現在のアカウントで使えないため (wrapper を単体で呼んで
  エラー文を確認した)
- bash 版 helper を実物の Codex で実行 (1 件、`/tmp` 下の使い捨てリポジトリ、「ファイルを
  1 つ新規作成する」タスク): 終了コード 0、`codex=ok verify=ok`、check の status に作成した
  ファイルだけが出た。仕様書の一時ファイルは残っていなかった

この実行で、`--- codex response ---` の後に Codex の応答が 2 回続けて出た。
`codex-wrapper.sh` を単体で呼んでも同じく 2 回出たので、helper ではなく wrapper 側の動きである。
この PR では wrapper を変更しないため、issue #51 に記録した。

### Windows での `test-wrapper`

wrapper を変更していないため、この PR の検証には含めていない。サブエージェントが初版の時点で
実行したところ `.sh` 版 3 件、`.ps1` 版 2 件が失敗した。同じ失敗が変更前にも出るかは
確かめていない (下の「残課題」)。

## 確かめていないこと

- macOS での動作
- 実物の Codex が違反 (コミットなど) をした場合の動き (偽の `codex` でのテストのみ)
- 一時ファイルの削除に失敗した場合の動き (テストなし)
- 実物の Codex での実行は単純なタスクだけ (Windows 3 件、WSL 1 件) で、時間のかかるタスクや
  失敗するタスクは試していない

## 既知の限界

- ps1 の一時ディレクトリの検査は 8.3 短縮名を展開しない
- 検査と使用の間にファイルが差し替えられる場合には対処していない。task file は呼び出し側が
  自分で作る前提である
- ps1 は、`TEMP` や task file の親ディレクトリに junction / symlink があると止まる。
  そのような構成の環境では `TEMP` を別の場所へ向ける必要がある

## 残課題

- `codex-wrapper.sh` の応答の重複と、`test-wrapper` のモデル名固定による失敗 (issue #51)
- Windows での `test-wrapper` の失敗 (`.sh` 3 件、`.ps1` 2 件) の原因の確認。サブエージェントの
  報告では、実物の `codex` を呼ぶケースが Git Bash から起動できないこと、`codex-wrapper.ps1` が
  コンテキストなしのとき stdin に 3 バイトを送っていることが原因とされるが、確かめていない
- `.git` 配下の変化の検出の強化 (別 issue で扱う)
- 継続委任 (保留)
