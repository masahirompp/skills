#!/usr/bin/env bash
# マージ済みのローカルブランチと、その worktree を消す。リモートブランチには触れない。
# 結果を1行ずつ TSV で出す。列は result kind name sha detail。
# 最後まで進んだときだけ、末尾に `end` の行を出す(途中で止まったかを、終了コードを見られなくても見分けるため)。
#   result: done(消した) / error(消そうとして git が拒否した) / keep(消す対象でない)
#   kind:   worktree / branch
#
# 消す対象は、git がエラーを出さずに消してしまうものだけを事前に判定する。
# 未コミットの変更・未追跡ファイル・ロック中の worktree、チェックアウト中のブランチは、
# git 自身が拒否するので、消してみて error として出す。
#
# 環境変数:
#   HOUSEKEEPING_REMOTE   対象リモート(既定 origin)
#   HOUSEKEEPING_PROTECT  追加の保護パターン(空白区切りの glob。例 "release/* sandbox")
#   HOUSEKEEPING_PR_LIMIT 取得する PR の最大数(既定 1000)
#   HOUSEKEEPING_PRS      gh の代わりに読む PR 一覧(テスト用。headRefName state number headRefOid baseRefName の TSV)
# git config:
#   housekeeping.protect  追加の保護パターン(複数指定可)
set -euo pipefail
set -f # 保護パターンの glob をファイル名に展開させない

remote=${HOUSEKEEPING_REMOTE:-origin}
git rev-parse --git-dir >/dev/null
cwd=$(pwd -P)

git fetch --prune --quiet "$remote" || echo "warn: $remote の fetch に失敗した。リモートの状態は古い可能性がある" >&2
git worktree prune # ディレクトリが消えた worktree の管理情報だけを消す

default=$(git symbolic-ref --quiet --short "refs/remotes/$remote/HEAD" 2>/dev/null || true)
default=${default#"$remote/"}
[ -n "$default" ] || default=$(gh repo view --json defaultBranchRef -q .defaultBranchRef.name)

# 保護パターン。git config の終了コード 1 はキーが無いだけで、それ以外の失敗は止まる
cfg=$(git config --get-all housekeeping.protect) || [ $? = 1 ]
protect="entire/* main master develop gh-pages $default ${HOUSEKEEPING_PROTECT:-} $cfg"
is_protected() {
  local p
  for p in $protect; do case $1 in $p) return 0 ;; esac; done
  return 1
}

# PR 一覧(fork からの同名ブランチは除く)
if [ -n "${HOUSEKEEPING_PRS:-}" ]; then
  prs=$(cat "$HOUSEKEEPING_PRS")
else
  prs=$(gh pr list -R "$(git remote get-url "$remote")" --state all --limit "${HOUSEKEEPING_PR_LIMIT:-1000}" \
    --json number,state,headRefName,headRefOid,baseRefName,isCrossRepository \
    --jq '.[] | select(.isCrossRepository | not) | [.headRefName, .state, (.number | tostring), .headRefOid, .baseRefName] | @tsv')
fi

merged_into_default() {
  git merge-base --is-ancestor "$1" "refs/remotes/$remote/$default" 2>/dev/null ||
    git merge-base --is-ancestor "$1" "refs/heads/$default" 2>/dev/null
}

# classify <branch> <sha>: グローバル変数 action(delete / keep)と reason を決める
classify() {
  local name=$1 sha=$2 pr st num oid
  action=keep
  if is_protected "$name"; then
    reason="保護対象"
    return
  fi
  if printf '%s\n' "$prs" | awk -F'\t' -v b="$name" '$2 == "OPEN" && $5 == b { f = 1 } END { exit !f }'; then
    reason="オープン PR のベースブランチ"
    return
  fi
  # オープンな PR があればそれを、無ければ番号が最大の PR を見る
  pr=$(printf '%s\n' "$prs" | awk -F'\t' -v b="$name" '$1 == b { if ($2 == "OPEN") o = $0; else if ($3 + 0 > n) { n = $3 + 0; l = $0 } }
    END { print (o != "" ? o : l) }')
  IFS=$'\t' read -r _ st num oid _ <<<"$pr" || true
  case ${st:-} in
    OPEN) reason="PR #$num がオープン" ;;
    CLOSED) reason="PR #$num は未マージのままクローズ" ;;
    MERGED)
      git cat-file -e "$oid^{commit}" 2>/dev/null || git fetch --quiet "$remote" "refs/pull/$num/head" 2>/dev/null || true
      if ! git cat-file -e "$oid^{commit}" 2>/dev/null; then
        reason="PR #$num の head コミットを取得できず、照合できない"
      elif git merge-base --is-ancestor "$sha" "$oid"; then
        action=delete reason="PR #$num マージ済み"
      else
        reason="PR #$num のマージ後に追加コミットがある"
      fi
      ;;
    '')
      if merged_into_default "$sha"; then
        action=delete reason="PR なし・$default に取り込み済み"
      else
        reason="PR なし・$default に未取り込みのコミットがある"
      fi
      ;;
    *) reason="PR の状態が不明($st)" ;;
  esac
}

out() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "${5//$'\n'/ }"; } # git のエラーは複数行のことがある

# 進行中の rebase / merge / cherry-pick / revert / bisect(worktree remove はこれを拒否しない)
# 終了コード 0: 進行中 / 1: 無し / 2: 確かめられない
# 条件の位置で呼ばれて set -e が効かないので、失敗は明示的に返す。
# 印のファイルは worktree ごとの git ディレクトリにできる。--path-format(git 2.31 以降)は使わない。
in_progress() {
  local gd f
  gd=$(git -C "$1" rev-parse --absolute-git-dir) || return 2
  [ -n "$gd" ] && [ -d "$gd" ] || return 2
  for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
    if [ -e "$gd/$f" ]; then return 0; fi
  done
  return 1
}

# --- worktree(ブランチより先に消す。チェックアウト中のブランチは消せないため) ---
main_wt=''
handle_wt() {
  local name=${branch:-"(detached)"} rp ign st=0
  [ -n "$main_wt" ] || { main_wt=$path; return; }
  if [ -n "$branch" ]; then classify "$branch" "$head"
  elif merged_into_default "$head"; then action=delete reason="detached HEAD・$default に含まれる"
  else action=keep reason="detached HEAD・$default に未取り込み"
  fi
  [ "$action" = delete ] || return 0 # 残すブランチの worktree は、ブランチの行で理由を出す
  # ここから先で失敗しても止まらず、その worktree の行を出してほかの処理を続ける
  # (ロック中の worktree は、ディレクトリが消えても prune されずに一覧に残る)
  if ! rp=$(cd "$path" 2>/dev/null && pwd -P); then
    out error worktree "$name" "$head" "$path: ディレクトリに入れない(消えていてロック中なら、git worktree unlock で外すと prune される)"
    return
  fi
  if [ "$cwd" = "$rp" ] || [ "${cwd#"$rp"/}" != "$cwd" ]; then
    out keep worktree "$name" "$head" "$path: このスクリプトを実行している場所"
    return
  fi
  in_progress "$path" || st=$?
  case $st in
    0) out keep worktree "$name" "$head" "$path: rebase などの操作が進行中"; return ;;
    2) out keep worktree "$name" "$head" "$path: rebase などの操作が進行中かを確かめられない"; return ;;
  esac
  # head は途中で閉じて pipefail で落ちるので awk で切る
  if ! ign=$(git -C "$path" ls-files --others --ignored --exclude-standard --directory | awk 'NR <= 5' | paste -sd, -); then
    out keep worktree "$name" "$head" "$path: 一緒に消える ignored ファイルを確かめられない"
    return
  fi
  # 未追跡ファイルを見落とさないよう、status.showUntrackedFiles の設定を上書きする(remove が中で動かす status にも効く)
  if err=$(git -c status.showUntrackedFiles=normal worktree remove "$path" 2>&1); then
    out done worktree "$name" "$head" "$path${ign:+(一緒に消えた ignored ファイル: $ign)}"
  else
    out error worktree "$name" "$head" "$path: $err"
  fi
}

path='' head='' branch=''
while IFS= read -r line || [ -n "$path" ]; do
  case $line in
    "worktree "*) path=${line#worktree } ;;
    "HEAD "*) head=${line#HEAD } ;;
    "branch "*) branch=${line#branch refs/heads/} ;;
    "")
      if [ -n "$path" ]; then handle_wt; fi # && の右辺で呼ぶと、関数の中で set -e が効かない
      path='' head='' branch=''
      ;;
  esac
done < <(git worktree list --porcelain)

# --- ローカルブランチ ---
while IFS=$'\t' read -r name sha; do
  classify "$name" "$sha"
  if [ "$action" != delete ]; then
    out keep branch "$name" "$sha" "$reason"
  elif err=$(git branch -D "$name" 2>&1); then
    out done branch "$name" "$sha" "$reason"
  else
    out error branch "$name" "$sha" "$err"
  fi
done < <(git for-each-ref --format='%(refname:lstrip=2)%09%(objectname)' refs/heads/)

echo end
