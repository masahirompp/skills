---
name: housekeeping
description: >-
  git リポジトリの後片付け。PR マージ済み・ローカルでマージ済みのブランチと、その worktree をまとめて削除する。
  作業中のもの(未コミットの変更、オープン PR、マージ後の追加コミット、ロック中の worktree など)と監査用ブランチ(entire.io の entire/*)は残す。
  マージ済みブランチや不要になった worktree の掃除・整理を頼まれたときに使う。
---

# housekeeping — マージ済みブランチと worktree の後片付け

`scripts/clean.sh` が、判定と削除を1回で行う。ユーザーの承認は取らない。消すかどうかは clean.sh の判定に任せ、エージェントの目視判断で足したり外したりしない。

## 手順

### 1. 実行する

対象リポジトリの中(どの worktree からでもよい)で、Bash ツールに `dangerouslyDisableSandbox: true` を付けて実行する。サンドボックスの中では、gh と `.git` への書き込みが通らない。外で実行できなければ、同じコマンドをユーザーに `!` で実行してもらう(パスは展開済みの絶対パスで書く)。

```sh
<skill-dir>/scripts/clean.sh
```

出力の最後の行が `end` でなければ、途中で止まっている。stderr の内容を伝えて止まる(`!` での実行では終了コードが見えないので、この行で見分ける)。gh の未認証なら、ユーザーに `! gh auth login` を案内する。

### 2. 報告する

出力は TSV で、列は `result kind name sha detail`。`kind` は `worktree` か `branch`。

- `done`(消した): 名前と sha。ブランチは `git branch <name> <sha>` で戻せる(コミットが gc されるまで)。detail に「一緒に消えた ignored ファイル」があれば必ず伝える。`.env` などは戻せない
- `error`(git が拒否した): 未コミットの変更・未追跡ファイル・ロック中の worktree と、その worktree に載っているブランチ。理由をまとめて伝える
- `keep`(消す対象でない): 理由ごとの件数の要約。監査用ブランチ(`entire/*`)を残したことは明記する

## 判定基準

次のどれかに当たるブランチと worktree を消す。

- PR マージ済みで、手元の先端が PR の head に含まれる(squash マージも含む)
- PR が無く、先端が既定ブランチに含まれる(作ったばかりで未着手のブランチも消える。中身は既定ブランチにある)
- detached HEAD の worktree で、既定ブランチに含まれるコミットを指している

次は残す(`keep`)。

- 保護対象の名前: 既定ブランチ、`main` `master` `develop` `gh-pages`、`entire/*`、ユーザー設定のパターン(後述)
- オープンな PR がある、別のオープン PR のベースになっている(消すとその PR が閉じる)、未マージのままクローズされた、マージ後に追加コミットがある、PR の head コミットを取得できず照合できない
- worktree: clean.sh を実行している場所、rebase / merge などが進行中(どちらも git は拒否せずに消してしまう)

worktree はブランチより先に消す。未コミットの変更・未追跡ファイル(`status.showUntrackedFiles=no` の設定があっても見る)・ロック中の worktree は `git worktree remove` が、worktree に載っているブランチは `git branch -D` が拒否し、`error` になる。ディレクトリが消えた worktree の管理情報は、毎回 `git worktree prune` で消す。

- worktree を使っているプロセスは調べない。シェルやエディタ、dev サーバーがカレントディレクトリにしていても消える
- ignored ファイルは worktree と一緒に消える(`git worktree remove` は拒否しない)。消えたものは detail に出る
- リモートブランチには触れない。GitHub の「Automatically delete head branches」に任せる
- entire.io の一時ブランチ `entire/<commit>-<worktree>` の後始末は、Entire 自身(`entire clean`)に任せる

## 設定と前提

- 保護するブランチ名は glob パターンで足せる。リポジトリごとの設定は `git config --add housekeeping.protect 'release/*'` で、その場限りなら環境変数 `HOUSEKEEPING_PROTECT='release/* sandbox'` で指定する
- `git` と `gh` が要る
- 対象のリモートは `origin`。変えるときは `HOUSEKEEPING_REMOTE` を使う。PR は、そのリモートの GitHub リポジトリから `gh` で取得する
- fork から upstream へ PR を出す運用には対応していない。PR が見つからないので「PR なし」として判定され、未取り込みのコミットがあるブランチは残る
