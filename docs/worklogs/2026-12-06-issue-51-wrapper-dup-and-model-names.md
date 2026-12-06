# 2026-12-06 Issue #51 wrapper の重複出力、モデル名の固定、ほか

## 目的

#49 の検証中に WSL (codex-cli 0.174.0) で見つけた 2 点を直す。調べる過程で見つかった 2 点も
あわせて直した。

1. `codex-wrapper.sh` の stdout に Codex の応答が 2 回出る
2. テストと文書がモデル名 `gpt-5.5` を固定で指定しており、現在のアカウントでは使えない
3. `list-codex-models` の一覧に、モデルでない名前 (`Fast`、`priority`) が混ざる
4. `codex-wrapper.ps1` が、コンソールの入力 code page が 65001 のとき、Codex へ渡す stdin の
   先頭に UTF-8 BOM (3 バイト) を付ける

## 環境

- Windows 11、Git Bash、Windows PowerShell 5.1、codex-cli 0.155.1
- WSL2 の Ubuntu 24.04、codex-cli 0.174.0

## 調べたこと

### 1. 応答の重複

WSL で `codex exec ... -o <file>` を直接呼ぶと、最終メッセージが stdout に出て、`-o` の
ファイルにも同じ内容が書かれた (1 件)。`codex-wrapper.sh` は codex の stdout をそのまま通し、
そのあと `-o` のファイルの内容も表示していたので、2 回出ていた。

`codex-wrapper.ps1` はもともと codex の stdout を読み捨てており、重複しない。
Windows 側の codex-cli 0.155.1 が stdout にも最終メッセージを出すかは確かめていない。

### 2. モデル名

`codex debug models` の結果に `gpt-5.5` は無かった (Windows、WSL とも)。WSL で wrapper に
`--model gpt-5.5` を渡すと
`The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account.` で失敗した。

### 3. モデル一覧

`codex debug models` の JSON (WSL、0.174.0) で名前らしいフィールドを数えると、モデルごとの
`slug` が 12 種類、`"id":"priority"` と `"name":"Fast"` が各 12 回だった。後の 2 つは各モデルに
付くサービス階層の名前で、モデルではない。従来の抽出は `id` / `name` / `slug` をすべて拾って
いたため、一覧に混ざっていた。

### 4. stdin の BOM

`test-wrapper.ps1` の "No context => stdin is empty" が、この端末 (入力 code page 65001) で
3 バイト届いて失敗していた。同じ作りの単体のプローブで確かめた結果:

| `[Console]::InputEncoding` | 子プロセスが受け取ったバイト数 ("abc" を書いた場合) |
|---|---|
| もとのまま (code page 65001、preamble あり) | 6 |
| BOM なしの UTF-8 に差し替え (code page は 65001 のまま) | 3 |

wrapper は `StandardInput.BaseStream` に BOM なしの writer をかぶせて書いているので、BOM は
wrapper の書き込みより前に出ている。.NET Framework が `Process.Start` の時点で
`Console.InputEncoding` から stdin の writer を作り、そのときに preamble が書かれる、と
推定している (.NET のソースは確かめていない)。code page 932 のコンソールでは 0 バイトだった。

### #49 の作業記録の訂正

#49 の作業記録の「残課題」に、サブエージェントの報告として「実物の `codex` を呼ぶケースが
Git Bash から起動できない」と書いた (未確認と明記していた)。これは誤りだった。
PowerShell から `bash` を呼ぶと `C:\Windows\system32\bash.exe` (WSL) に解決され、WSL の
非対話シェルでは `codex` が PATH に無かったのが原因である。Git Bash からは `codex` を起動できる。
`test-wrapper.sh` を Git Bash で実行すると、該当の 3 件は通った。

## 変更内容

- `scripts/codex-wrapper.sh`: codex の stdout を一時ファイルへ逃がし、wrapper の stdout には
  `-o` の内容だけを出す。失敗の経路 (空の出力、出力ファイルなし、非 0 終了、時間切れ) では、
  逃がした stdout を `Codex stdout:` の見出しで stderr に出す
- `scripts/codex-wrapper.ps1`:
  - 失敗の経路で、読み捨てていた codex の stdout を同じ見出しで stderr に出す (sh と揃えた)
  - `Process.Start` の直前に、入力 code page が 65001 のときだけ BOM なしの UTF-8 を
    `[Console]::InputEncoding` に設定し、`Start` の直後に元へ戻す
- `scripts/list-codex-models.sh` / `.ps1`: `slug` が 1 つでも取れたら `slug` だけを出す。
  無ければ従来の `id` / `name` / `slug` の抽出、それも空なら生の JSON
- テスト:
  - 偽の `codex` しか使わないケースのモデル名を、ダミーの `test-model-x` にした
  - 実物の `codex` を呼ぶ "Supports custom model flag" は、環境変数 `CODEX_TEST_MODEL` が
    あればそれを、無ければ `list-codex-models` の結果から `^gpt-[0-9]` に一致する最初の名前を
    使う。どちらも得られなければ SKIP (PASS に数えない)
  - `MODEL:` 行の表示を確かめる 2 件は、実物の `codex` を呼ぶのをやめ、偽の `codex` にした
  - 重複出力、失敗時の stdout の表示、stdin の BOM、`slug` の優先、のケースを追加
- 文書:
  - `README.md`、`CLAUDE.md`: 例のモデル名を `gpt-6-sol` にし、「例であり、使える名前は
    時期と版で変わる。`/list-codex-models` で確認する」と添えた
  - `.claude/skills/` の `ask-codex`・`ask-codex-with-context`・`set-codex-model` の SKILL.md:
    例のモデル名を `gpt-6-sol` に置き換えた (注意書きは足していない)
  - 過去の作業記録は書き換えていない

## 設計判断

### テストにモデル名を固定しない

別の名前に置き換えるだけだと、次にモデルが入れ替わったとき同じ失敗になる。実物を呼ぶケースは
実行時に一覧から選び、偽の `codex` のケースは実在しない名前にした。一覧に出ていても
使えないモデルを選ぶ可能性は残る。その場合はテストが失敗して気づけ、`CODEX_TEST_MODEL` で
指定し直せる。

### BOM の対策は、グローバルな設定の一時的な差し替えにした

`[Console]::InputEncoding` はプロセス全体の設定なので、差し替えは `Process.Start` の前後だけに
絞り、code page が 65001 以外のときは触らない。wrapper は通常 `powershell -File` の子プロセス
として動くので、呼び出し元のコンソールには影響しない。

`ProcessStartInfo.StandardInputEncoding` で子プロセスごとに指定する方法は、Windows PowerShell 5.1
(.NET Framework) では使えなかった (代入すると "property cannot be found" になり、プロパティの
一覧にも無いことを確かめた)。元へ戻す処理が失敗したときは stderr に Warning を出す。

### 時間切れのときも、途中までの出力を見せる

codex の stdout を逃がすようにしたことで、時間切れのときに途中までの出力が見えなくなる
(レビュー 1 回目の指摘)。sh は時間切れの終了の前に、codex の stderr と逃がした stdout を
stderr に出す。ps1 は kill のあと、プロセスの終了を最大 5 秒、stdout / stderr の読み取りを
それぞれ最大 3 秒待ち、取れたものを表示する。取れなければあきらめて終了する
(kill した後も子孫プロセスがパイプを握り、読み取りが終わらない場合に固まらないため)。

## レビュー (Codex、`-Cd` でこのリポジトリを読ませて実施)

2 回とも、#47 で定めた事前確認 (該当なし) と実行前後の比較を行い、`HEAD`、`git status`、
`git diff HEAD --binary` のハッシュは一致した (2 回目は未追跡だったこの記録のハッシュも一致)。
レビューの呼び出しには、修正後の `codex-wrapper.ps1` を使った。

1 回目: Critical 0、Major 1、Minor 2。反映した。

- Major: 時間切れのとき、逃がした codex の stdout が表示されない。上の「時間切れのときも、
  途中までの出力を見せる」のとおり。
- Minor: `[Console]::InputEncoding` の差し替えはプロセス全体の設定で、元へ戻す処理の失敗が
  握りつぶされる。失敗時に Warning を出すようにした。`StandardInputEncoding` は使えないことを
  確かめた。
- Minor: `list-codex-models` の sh は正規表現での抽出で、壊れた JSON からも名前らしいものを拾う。
  ps1 は JSON の解析に失敗すると生の JSON を出す。挙動は変えず、この違いを両スクリプトの
  冒頭のコメントに書いた。

2 回目: Critical 0、Major 0、Minor 1。反映した。

- Minor: この記録の「変更内容」で、注意書きを SKILL.md にも足したように読める。
  実際に足したのは `README.md` と `CLAUDE.md` だけなので、書き分けた。

## 検証

Windows (Git Bash / Windows PowerShell 5.1 / codex-cli 0.155.1):

- `test-wrapper.sh`: 57 / 57 (Git Bash で実行)
- `test-wrapper.ps1`: 53 / 53
- `test-list-models.sh`: 8 / 8 (1 回目の修正後に実行。その後の変更はコメントのみ)
- `test-list-models.ps1`: 6 / 6
- `test-implement.ps1`: 25 / 26 (SKIP 1。この環境の PowerShell では symlink を作れない)
- `test-skill-bundles.ps1`: PASS、`test-media-wrapper.ps1`: PASS

WSL (Ubuntu 24.04 / codex-cli 0.174.0):

- `test-wrapper.sh`: 57 / 57
- `test-list-models.sh`: 8 / 8、`test-implement.sh`: 23 / 23、`test-skill-bundles.sh`: PASS
- `bash scripts/codex-wrapper.sh --prompt 'Reply with exactly: PONG' 2>/dev/null` の出力が
  `PONG` 1 行になった (修正前は 2 行)

実物の `codex` を呼ぶ "Supports custom model flag" は、Windows・WSL とも自動で
`gpt-5.6-luna` を選び、通った。

## 確かめていないこと

- Windows 側の codex-cli 0.155.1 が、stdout にも最終メッセージを出すか
- kill した後も子孫プロセスがパイプを握り続ける場合の ps1 の動き (待ちに上限を付けたが、
  その状況を再現するテストは無い)
- 入力 code page 932 のコンソールで wrapper 全体を動かすこと (プローブでは BOM が出ないことを
  確かめたが、修正後の wrapper は 65001 の環境でしか実行していない)
- macOS での動作

## 残課題

- `.git` 配下の変化の検出の強化 (別 issue で扱う)
