# skills

masahirompp の Claude Code 用 [Agent Skills](https://docs.claude.com/en/docs/agents-and-tools/agent-skills/overview) 集。[Claude Code plugin](https://code.claude.com/docs/en/plugins) として配布している。このリポジトリは plugin marketplace で、プラグイン dev-tools を載せている。

| プラグイン | 中身 |
| --- | --- |
| `dev-tools` | どのリポジトリでも使う開発作業の道具（スキル review-loop・housekeeping・issue-framing・issue-loop） |

## 構成

プラグインは `plugins/<plugin-name>/` に1つずつ置き、スキルはその中の `skills/<skill-name>/` に置く。各スキルは[Agent Skills の仕様](https://docs.claude.com/en/docs/agents-and-tools/agent-skills/skill-authoring-best-practices)に従い、`SKILL.md`（YAML frontmatter の `name` はディレクトリ名と一致、`description` は 1024 文字以内。`description` に `: ` などを含む場合は `>-` のブロックスカラーで書く。Claude Code は寛容に読むが、`npx skills` は厳密な YAML パーサーを使うため、そのままだと読み込みに失敗する）と、必要に応じて `references/` などの補助ファイルを置く。スキルを追加するときは、合うプラグインの `skills/` にディレクトリを足すだけでそのプラグインに含まれる。

```
.claude-plugin/
└── marketplace.json        # マーケットプレイス定義（名前 "masahirompp"。plugins/dev-tools を載せる）
plugins/
└── dev-tools/              # スキルのプラグイン（README.md に issue を片付ける流れ）
    ├── .claude-plugin/plugin.json   # skills/ を参照
    └── skills/
        └── <skill-name>/
            ├── SKILL.md    # frontmatter (name, description) + 本文
            ├── references/ # 必要なときだけ読む補助の文書（必要なスキルだけ）
            └── scripts/    # スキルが実行するスクリプト（必要なスキルだけ）
skill-dev/                  # 開発用資産（どのプラグインにも含まれない）
```

`skill-dev/` はスキル本体ではなく開発用資産（スクリプトのテストと偽コマンド、レビュー役の構成を比べた記録）。プラグインのディレクトリの外にあるので、インストール時にプラグインのキャッシュへ複製されず、Claude Code にも読み込まれない。

## スキル一覧

| スキル | プラグイン | 概要 |
| --- | --- | --- |
| [housekeeping](plugins/dev-tools/skills/housekeeping/SKILL.md) | dev-tools | git リポジトリの後片付け。PR マージ済み・ローカルでマージ済みのブランチと worktree をまとめて削除する。作業中のものと監査用ブランチ（entire.io の `entire/*`）は残す |
| [issue-framing](plugins/dev-tools/skills/issue-framing/SKILL.md) | dev-tools | 開発・企画・施策の依頼や issue（1件でも、open な issue の全体でも）を着手前に確かめる。課題は本物か、提案された手段はその課題を解くかを事実で確かめ、「この事業とシステムではこうあるべきだ」という立場と、依頼ごとの帰結（進める・形を変えて進める・やらない・待つ・後に回す）を提案として返す。対象が複数あれば、いま答えを出すべきものと、後に回すものも見極める。人間に問いを返さず、採らなかった案と置いた前提を添える。作業自体は行わない |
| [issue-loop](plugins/dev-tools/skills/issue-loop/SKILL.md) | dev-tools | 積み残した issue の全体から、いま答えを出す issue（スコープ）を提案して人間と決め、スコープを出し切るまで、作る・検証する・出荷する・本番で確かめるを自律して回し続ける。これを繰り返して、open な issue をすべて完了（出荷済み・却下・保留）にしていく。手順ではなく、目標、完了の定義、制約（検証済みだけを出荷する、人間の領分は提案にして渡す、委任された範囲で動く）を定める。`/dev-tools:issue-loop` と名指しで呼んだときだけ動く |
| [review-loop](plugins/dev-tools/skills/review-loop/SKILL.md) | dev-tools | 自分の PR のレビューループ。レビュースキルを並行に実行し、指摘のうち再現できたものだけを直す、を直す対象が無くなるまで回す |

dev-tools の issue を扱うスキル（issue-loop・issue-framing・review-loop）の役割と、人間の関わり方（委任、スコープの決定、提案への答え、依頼された作業）は [plugins/dev-tools/README.md](plugins/dev-tools/README.md) にまとめている。

## インストール

### skills CLI（Claude Code 以外のエージェントにも対応）

[skills](https://github.com/vercel-labs/skills) CLI でインストールする:

```bash
npx skills add masahirompp/skills
```

特定のスキルだけ入れる場合は `--skill <name>`、含まれるスキルの一覧は `--list` で確認できる。

### Claude Code プラグイン

Claude Code のプラグインとしてインストールする:

```
/plugin marketplace add masahirompp/skills
/plugin install dev-tools@masahirompp
```

インストール後、各スキルは `<プラグイン名>:<スキル名>`（例: `/dev-tools:review-loop`）として呼び出せる。更新は `/plugin marketplace update masahirompp`。

プラグインを使わず user scope に直接置く場合はシンボリックリンクを張る:

```sh
ln -s ../../ghq/github.com/masahirompp/skills/plugins/dev-tools/skills/review-loop ~/.claude/skills/review-loop
```

## 開発（検証の仕方）

検証用の資産は `skill-dev/<skill-name>/` にある。

housekeeping は判定と削除をスクリプトで行うので、スクリプトのテストで検証する。`skill-dev/housekeeping/test.sh` を実行すると、使い捨てのリポジトリを作り、そこでマージ済み・作業中・監査用などの各ケースを走査・削除して結果を照合する。origin にはローカルの bare リポジトリを、PR 一覧には偽の JSON を使うので、GitHub には触れない。

review-loop はスクリプトを持たない(手順と終了の基準だけ)。`skill-dev/review-loop/bench/` は、既定のレビュー役の構成を選んだときの比較で、bench が子を起動する部品は `python3 skill-dev/review-loop/bench/test_claude_p.py` で確かめる。

## ライセンス

[MIT](LICENSE)
