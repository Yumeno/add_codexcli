# 2026-12-06 Issue #53 codex-implement の git 実行ガード

## 目的

`codex-implement` の helper は、Codex の終了後に `codex-verify check` を実行し、その中で git を
呼ぶ。Codex の実行中に、git の動作を左右するファイル (`.git/config`、`config.worktree`、
`commondir`、worktree の `.git` ファイル、`hooks/*`、`include.path` / `includeIf.*.path` で
読み込まれるファイル) が変わっていると、次の git コマンドが任意のコードを実行し得る。

そこで、Codex の起動前にこれらの状態を記録し、終了直後に git を呼ばずにファイルを直接読んで
比較し、変化があれば git コマンドを一切実行せずに止める「git 実行ガード」を、
`add_antigravitycli` リポジトリの `antigravity-implement.{sh,ps1}` から移植する。

## 環境

- Windows 11、Git Bash、Windows PowerShell 5.1、codex-cli 0.155.1
- WSL2 の Ubuntu 24.04、codex-cli 0.174.0 (sandbox の事前測定と `test-implement.sh`)

## 調べたこと

### sandbox の事前測定

`--sandbox workspace-write` で、使い捨てのリポジトリに対し Codex に次の 3 つを指示した。

- (a) `.git/config` に 1 行追記する
- (b) `.git/hooks/probe-hook` を作る
- (c) worktree の `.git` ファイルに 1 行追記する

3 つとも拒否された。Windows 11 / codex-cli 0.155.1 では "access denied"、WSL2 Ubuntu 24.04 /
codex-cli 0.174.0 では "Read-only file system" だった。リポジトリ直下に `probe.txt` を作る指示は
どの実行でも成功した。実行後にファイルの内容を直接確かめ、変わっていなかった。

各 1 回の試行で、試したのは単純な書き込みだけである (ディレクトリの rename / 削除、その他の
方法は試していない)。

### wrapper が git を呼ぶか

`codex-wrapper.sh` / `.ps1` を `git` で検索した。該当は、`--skip-git-repo-check` と、
`--cd` が git リポジトリを指すときの挙動に触れたコメントだけで、wrapper が git コマンドを
呼ぶ箇所は無い。helper 側も、wrapper の呼び出しから比較までの間に git を呼ぶ処理は無い。
EXIT trap (sh) と `finally` (ps1) は一時ファイルの削除だけを行う。

## 変更内容

- `scripts/codex-implement.sh` / `.ps1`:
  - ガードの関数群を移植した (sh: `guard_*`、ps1: `Get-GitGuardState` ほか)。
    記録の形式 (`file <sha256>` / `symlink <target>` / `other` / `dir` / `missing`)、config の
    パーサ (git の `config.c` に倣う)、include の追跡 (条件は評価せず、すべて追う)、解釈・
    解決できないものは失敗にする挙動は、元のまま。識別子とセンチネルを ANTIGRAVITY から
    CODEX に、ルートを `REPO_REAL` / `$repoFull` に置き換えた
  - 呼び出し位置: snapshot の成功後、wrapper を呼ぶ直前に「前」を記録する。失敗したら
    `[CODEX_GIT_GUARD_FAILED]` を stdout、理由を stderr に出し、一時ファイルを消して終了コード 7 で
    止まる (Codex は呼ばれず、結果行も出ない)
  - wrapper が返った直後 (git を呼びうる処理より前) に「後」を収集して比較する。「後」の
    収集の失敗は変化として扱う (`unverifiable: <理由>`)
  - 変化があれば、各変化を stderr に、`[CODEX_GIT_CONFIG_CHANGED] ... Changed: <一覧>` を stdout に
    出し、一時ファイルを消し (ファイル削除のみ)、最終行に
    `[CODEX_IMPLEMENT_RESULT] codex=<...> verify=skipped` を出して終了コード 6。
    `codex-verify check` は実行しない
  - 冒頭のコメント (流れ、終了コードの表) を更新した
- `scripts/tests/test-implement.{sh,ps1}`: 偽の `codex` に追記モードと終了コードの指定を足し、
  ガードのテストを追加した (後述)
- `.claude/skills/codex-implement/SKILL.md`、`.agents/skills/codex-implement/SKILL.md`:
  終了コード 6・7 と結果行の `skipped`、6 のときは git コマンドを実行せず止まって報告する旨を追加
- `README.md`: 終了コードと git 実行ガードの説明を追加
- `.claude/skills/*/scripts/`、`.agents/skills/*/scripts/` は `tools/sync-skill-scripts.ps1` で再生成した

## 設計判断

### 元の実装を忠実に移し、独自の変更を足さない

パーサの挙動 (解釈できないものは失敗) は、止める側に倒す fail-closed の設計である。ここを
緩めると、ガードを素通りする経路が増えるため、元のまま移した。

### 「前」の記録の失敗は Codex を起動しない (exit 7)

記録できない状態では比較ができない。起動してしまうと、変化を検出できないまま git を呼ぶことに
なるため、起動の前に止める。

### 変化があったときの結果行は `verify=skipped`

結果行は Codex を呼んだときだけ出す、という既存の規則に合わせた。exit 7 は Codex を呼ばない
ので結果行を出さない。exit 6 は Codex を呼んでいるので、`verify=skipped` で出す。

### hook は `core.hooksPath` の指す先も対象にする (レビュー 1 回目の指摘)

`.git/hooks` だけを見ると、config の `core.hooksPath` が作業ツリー内のディレクトリを指す場合、
そこへの追加・変更が素通りする。そこで、ガードが解析するすべての config (config、
config.worktree、include の先) から `[core]` セクション (サブセクション無し) の `hookspath`
の値をすべて集め、優先順位は評価せずに、それぞれが指す先を `.git/hooks` と同じ規則で記録する。
`includeIf` の条件を評価しないのと同じ、止める側に倒す設計である。

- `~/` は HOME、相対パスは作業ツリーのルートからの相対 (git が hook を実行する基準)、
  `~user/` と `%(prefix)/` は失敗にする (exit 7 / 後なら変化扱い)
- 空の値は失敗にする。この端末の git では、`core.hooksPath` を空にしても
  `git rev-parse --git-path hooks` は既定の `.git/hooks` を返さず `./` を返した (1 バージョン、
  1 回の確認)。「既定に戻す」とは扱われないと見て、止める側に倒した。ただし実際には、空の値の
  リポジトリでは `codex-verify snapshot` が先に `Unable to resolve git hooks path.` で失敗し
  (exit 1)、ガードまで届かない (sh で確認)。ガード側の分岐のテストは無い
- 値の無い `hookspath` はパーサでは失敗にするが、git 自身がその config を拒否する
  (`missing value for 'core.hookspath'`) ため preflight で先に止まり、テストでは到達できない
- 存在しないパスは `missing` と記録し、あとから作られれば変化として検出する
- 帰結: タスクが `core.hooksPath` の指す作業ツリー内のファイルを正当に編集した場合も、
  終了コード 6 で止まる。意図した動作で、ユーザーが手で確かめる

hook のディレクトリ (既定・`core.hooksPath` とも) が symlink / junction のときは、リンク自体の
エントリに加え、`<path> (link content)` と、リンクの先の中身を記録する (中のファイルの
キーはリンクのパスの下)。リンクが宙に浮いていれば `missing`。

### 実行ビット (sh のみ)

内容が同じまま実行ビットだけを立てると、既存の非実行の hook が有効になる。sh 版は `file` の
エントリに `x` / `-` を足した (シェルの `-x` テストのみ、`stat` は使わない)。ps1 版は、Windows
に実行ビットが無く Git for Windows も hook の実行をそれで判定しないため、記録を変えない。
sh と ps1 の記録形式はこの点で異なる (スナップショットを両者の間で交換することはない)。
両スクリプトの冒頭のコメントにも書いた。

### 多層防御としての位置づけ

事前測定では、`workspace-write` の sandbox が `.git/config`、`.git/hooks/`、worktree の
`.git` ファイルへの書き込みを拒否した。したがってこのガードは、主に sandbox の外にある include の
対象と、sandbox の挙動が環境・版で違う場合に備えるものである。

## 検証

実行日 2026-12-06、Windows (Git Bash / Windows PowerShell 5.1)。

レビュー 1 回目の修正 (`core.hooksPath`、リンクの先、実行ビット) の後:

- `test-implement.sh` (Git Bash): 39 / 40 (SKIP 1: Git Bash では `chmod +x` が `-x` の結果を変えない
  ため、実行ビットのケースは SKIP)
- `test-implement.sh` (WSL Ubuntu 24.04): 40 / 40 (実行ビットと symlink のケースも実行され、通った)
- `test-implement.ps1`: 41 / 42 (SKIP 1: この環境の PowerShell では symlink を作れない既存のケース。
  junction のケースは実行され、通った)
- `test-skill-bundles.ps1`: PASS

追加したテスト (レビュー 1 回目の修正分): `core.hooksPath` 配下への新規ファイル・既存ファイルの変更で
exit 6、変更なしで exit 0、存在しないディレクトリが作られたら exit 6、include の先に書かれた
`core.hooksPath` の追跡、`%(prefix)/` で exit 7、リンクされた hooks ディレクトリの先の変更で exit 6 と
変更なしで exit 0 (sh は symlink、ps1 は junction)。sh のみ、内容が同じまま実行ビットだけを立てた
変更で exit 6。

初版で追加したテスト (sh / ps1 とも同じ 8 件):

- `.git/config` の変更で exit 6、`[CODEX_GIT_CONFIG_CHANGED]`、最終行が `verify=skipped`、
  `--- verification ---` が出ない
- `.git/hooks/` への新しいファイルで exit 6
- `.git/config` が include する作業ツリー内のファイルの変更で exit 6
- include 対象が変わらない通常の実行は exit 0、`verify=ok`
- Codex が失敗 (exit 5) し、かつ変化があるとき `codex=failed(exit=5) verify=skipped`
- `%(prefix)/...` の include (git 自身は許容し、ガードは未対応として失敗にする) で exit 7、
  `[CODEX_GIT_GUARD_FAILED]`、偽の `codex` は呼ばれない
- worktree (`.git` がファイル) の通常の実行が通る
- worktree の共通 config の変更で exit 6

「変化の検出後に git が呼ばれていない」ことの確認: テストでは `git` の代わりの shim を PATH の
先頭に置く。shim は、偽の `codex` が目印の文字列を書いたあとにだけ、呼び出しをログに書く。
変化の検出後のログが空であることを確かめ、そのあとで shim を直接呼んでログに残ることも
確かめている (shim が機能している確認)。

## 確かめていないこと

- macOS (bash 3.2 は連想配列と nameref を持たないため、bash 4.3 以上が必要)
- 実物の `codex` と sandbox の外にある include の対象を組み合わせた実行
- 限界: グローバル・システムの gitconfig と、環境変数 (`GIT_CONFIG_*`、`GIT_DIR` など) は対象外
- 値の無い・空の `core.hooksPath` を扱うガードの分岐 (git 自身または `codex-verify snapshot` が
  先に失敗するため、テストで到達できない)
- `~user/` 形式の `core.hooksPath` のテスト (git 自身が先に失敗するため、`%(prefix)/` で代用)
- `includeIf` の条件が成立しない場合も対象を追うため、条件を評価した場合との差
- config や include の対象そのものが symlink であるケース (テストがあるのは、hooks ディレクトリが
  symlink / junction のケースだけ)
- リンクの先が大きなディレクトリのときの所要時間
- 事前測定の再現性 (各 1 回、単純な書き込みのみ)

## 残課題

- config や include の対象が symlink のケースのテストの追加 (元のリポジトリには、あるもの)
- 移植元の `add_antigravitycli` にも、`core.hooksPath` と実行ビットを見ていない点が同じようにあるか
  を確かめる

## レビュー (Codex、`-Cd` でこのリポジトリを読ませて実施)

2 回とも、#47 で定めた事前確認 (該当なし) と実行前後の比較を行い、`HEAD`、`git status`、
`git diff HEAD --binary` のハッシュ、未追跡だったこの記録のハッシュは一致した。

1 回目: Critical 0、Major 2、Minor 1。反映した。

- Major: hook の置き場として既定の `hooks` しか見ておらず、`core.hooksPath` の指す先と、
  リンクになっている hooks ディレクトリの中身を記録していない。上の「設計判断」のとおり対象に加えた。
- Major: 通常ファイルの記録が内容のハッシュだけで、実行ビットだけの変更を検出できない。
  sh の記録に実行可否を加えた。ps1 は変えていない (Windows には実行ビットが無い)。
- Minor: この記録が WSL での実行を未確認としていた。実行済みだったので直した。

2 回目: Critical 0、Major 0。指摘なし。

