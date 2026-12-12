# 2026-12-12 SECURITY.md の追加とリポジトリ設定

## 背景

姉妹リポジトリ(add_antigravitycli、add_claudecode、add_grokcli)と設定を比べたところ、このリポジトリだけ `SECURITY.md` が無く、脆弱性の報告先が公開の issue しか無かった。

## 変更

- `SECURITY.md` を追加した。報告先(GitHub Private Vulnerability Reporting)、対応方針、サポート範囲を書いた。文面は add_antigravitycli のものに揃えた。
- README の「セキュリティ」の節に、報告先への1文を足した。

## リポジトリ設定(GitHub 側、2026-12-12)

- Private Vulnerability Reporting を有効にした。
- Secret scanning と push protection を有効にした。有効にした直後の警告は 0 件(履歴全体の走査が終わっているかは確かめていない)。

## 残課題

- リポジトリの説明文が古い(`gpt-5.2-codex`、対応ホストが Claude Code だけの書き方)。
- merge 済みのブランチがリモートに残っている。`exp/issue-44-image-e2e` は main に無いコミットがあるので、消す前に確認が要る。
