# CLAUDE.md

## プロジェクト概要

Claude Code から Codex CLI をセカンドオピニオンとして呼び出すスキルを開発するリポジトリ。

## 技術スタック

- Claude Code Skills（`.claude/skills/` 内の SKILL.md）
- Bash ラッパースクリプト
- Codex CLI v0.117.0+（`codex exec` による非対話実行）

## 重要な制約

- Codex CLI は ChatGPT Plus 認証では限定されたモデルセットのみ利用可（2026-12 時点の例: `gpt-6-sol`）。使える名前は時期と Codex CLI の版で変わるため、文書やテストに固定のモデル名を前提として書かない。利用可能なモデルは `codex debug models` または `/list-codex-models` で確認
- 日本語パスで WebSocket エラーが出るため、`codex exec` 呼び出し時は `-C /tmp` 等で ASCII パスを指定する
- 外部パッケージは一切使わない（サプライチェーン攻撃対策）
- スキルは `disable-model-invocation: true` で手動起動のみにする
