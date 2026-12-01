#!/usr/bin/env bash
# housekeeping の clean.sh を使い捨てリポジトリで検証する。
# origin はローカルの bare リポジトリ、PR 一覧は HOUSEKEEPING_PRS の偽データを使うので GitHub には触れない。
#   skill-dev/housekeeping/test.sh        # 実行して後片付けする
#   KEEP=1 skill-dev/housekeeping/test.sh # 作業ディレクトリを残す
set -euo pipefail

clean="$(cd "$(dirname "$0")/../../plugins/dev-tools/skills/housekeeping/scripts" && pwd)/clean.sh"
root=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/hk-test.XXXXXX")" && pwd -P)
# 終了コードを控えてから後片付けし、控えた値で終わる。
cleanup() {
  local rc=$?
  if [ -n "${KEEP:-}" ]; then echo "作業ディレクトリ: $root"; else rm -rf "$root"; fi
  exit "$rc"
}
trap cleanup EXIT

fails=0
pass() { printf 'ok    %s\n' "$*"; }
fail() {
  printf 'FAIL  %s\n' "$*"
  fails=$((fails + 1))
}

git init -q --bare -b main "$root/origin.git"
git clone -q "$root/origin.git" "$root/repo" 2>/dev/null
cd "$root/repo"
git config user.name test
git config user.email test@example.com
commit() {
  echo "$1" >"$1.txt"
  git add -A
  git commit -qm "$1"
}
printf '*.local\n' >.gitignore
commit init
git push -q -u origin main
git remote set-head origin main >/dev/null

: >"$root/prs.tsv"
add_pr() { # number state head oid [base]
  printf '%s\t%s\t%s\t%s\t%s\n' "$3" "$2" "$1" "$4" "${5:-main}" >>"$root/prs.tsv"
}
branch_with() { # name commits...
  local name=$1
  shift
  git switch -q -c "$name" main
  for c in "$@"; do commit "$c"; done
  git switch -q main
}

# --- ブランチ -------------------------------------------------------------
branch_with nopr-ff ff1 # PR なし・fast-forward でローカルマージ
git merge -q --ff-only nopr-ff
branch_with nopr-merge m1 # PR なし・merge コミットでローカルマージ
git merge -q --no-ff -m "merge nopr-merge" nopr-merge
branch_with squashed s1 s2 # PR マージ済み(squash)
add_pr 1 MERGED squashed "$(git rev-parse squashed)"
git merge -q --squash squashed >/dev/null && git commit -qm "squash #1"
branch_with more-after a1 # PR マージ後に追加コミット
add_pr 2 MERGED more-after "$(git rev-parse more-after)"
git switch -q more-after && commit a2 && git switch -q main
branch_with open-pr o1
add_pr 3 OPEN open-pr "$(git rev-parse open-pr)"
branch_with closed-pr c1
add_pr 4 CLOSED closed-pr "$(git rev-parse closed-pr)"
branch_with nopr-unmerged u1
branch_with stack-base sb1 # マージ済みだが、別のオープン PR のベースになっている
add_pr 5 MERGED stack-base "$(git rev-parse stack-base)"
add_pr 6 OPEN stack-top "$(git rev-parse stack-base)" stack-base
git branch fresh # 作ったばかりで未着手(中身は main にある)
branch_with unverifiable v1 # PR の head コミットが手元に無く照合できない
add_pr 7 MERGED unverifiable 0123456789abcdef0123456789abcdef01234567
# entire.io の監査用ブランチ(マージ済み PR があるように見せても保護されること)
git switch -q --orphan entire/checkpoints/v1 && commit checkpoint && git switch -q main
add_pr 8 MERGED entire/checkpoints/v1 "$(git rev-parse entire/checkpoints/v1)"
git branch entire/abc1234-e3b0c4 main
git branch release/1.0 main # HOUSEKEEPING_PROTECT で保護
git branch 'keep-me/x' main # git config で保護
git config --add housekeeping.protect 'keep-me/*'
git push -q origin main

# --- worktree -------------------------------------------------------------
wt() { # name pr-number
  branch_with "$1" "$1-c"
  add_pr "$2" MERGED "$1" "$(git rev-parse "$1")"
  git worktree add -q "$root/wt/$1" "$1"
}
wt wt-merged 10
echo secret >"$root/wt/wt-merged/.env.local"
wt wt-dirty 11
echo change >>"$root/wt/wt-dirty/wt-dirty-c.txt"
wt wt-untracked 12
echo new >"$root/wt/wt-untracked/new.txt"
wt wt-locked 13
git worktree lock "$root/wt/wt-locked"
wt wt-gone 14
rm -rf "$root/wt/wt-gone"
wt wt-locked-gone 17 # ロック中は prune されないので、ディレクトリが無いまま一覧に残る
git worktree lock "$root/wt/wt-locked-gone"
rm -rf "$root/wt/wt-locked-gone"
wt wt-merging 15
: >"$(git -C "$root/wt/wt-merging" rev-parse --absolute-git-dir)/MERGE_HEAD"
wt wt-here 16 # ここから clean.sh を実行する
git worktree add -q --detach "$root/wt/wt-detached" main
# 未追跡ファイルを隠す設定のもとでも、未追跡ファイルのある worktree を消さないこと
git config status.showUntrackedFiles no

export HOUSEKEEPING_PRS="$root/prs.tsv"

# 設定を読めない(キーが無いのとは別の失敗)ときは、何も消さずに止まること
printf '[broken\n' >"$root/bad.gitconfig"
if (cd "$root/wt/wt-here" && GIT_CONFIG_GLOBAL="$root/bad.gitconfig" "$clean" >"$root/out-broken.tsv" 2>/dev/null); then
  fail "clean: 設定を読めないのに止まらない"
else
  git rev-parse -q --verify refs/heads/nopr-ff >/dev/null &&
    pass "clean: 設定を読めなければ何も消さずに止まる" || fail "clean: 設定を読めないのに消した"
fi
# 止まったときは、末尾の end の行を出さないこと(! で実行すると終了コードが見えないので、この行で見分ける)
grep -qx end "$root/out-broken.tsv" && fail "clean: 止まったのに end を出した" || pass "clean: 止まったときは end を出さない"

# --- 実行 -----------------------------------------------------------------
rc=0
(cd "$root/wt/wt-here" && HOUSEKEEPING_PROTECT='release/* sandbox' "$clean") >"$root/out.tsv" || rc=$?
[ "$rc" = 0 ] && pass "clean: 終了コード 0" || fail "clean: 終了コード $rc"
[ "$(tail -n 1 "$root/out.tsv")" = end ] && pass "clean: 最後まで進むと末尾に end を出す" || fail "clean: 末尾に end が無い"
[ -n "${VERBOSE:-}" ] && column -t -s $'\t' "$root/out.tsv"

expect() { # result kind name [detail-substring]
  local got
  got=$(awk -F'\t' -v k="$2" -v n="$3" '$2 == k && $3 == n { print $1 "\t" $5 }' "$root/out.tsv")
  if [ "${got%%$'\t'*}" = "$1" ] && [[ "$got" == *"${4:-}"* ]]; then
    pass "$2 $3 → $1"
  else
    fail "$2 $3 → 期待 $1${4:+ ($4)} / 実際 ${got:-(出力なし)}"
  fi
}
exists() { git rev-parse -q --verify "refs/heads/$1" >/dev/null; }

expect keep branch main "保護対象"
expect done branch nopr-ff
expect done branch nopr-merge
expect done branch squashed "PR #1"
expect done branch fresh
expect keep branch more-after "追加コミット"
expect keep branch open-pr "オープン"
expect keep branch closed-pr "クローズ"
expect keep branch nopr-unmerged "未取り込み"
expect keep branch stack-base "ベースブランチ"
expect keep branch unverifiable "照合できない"
expect keep branch entire/checkpoints/v1 "保護対象"
expect keep branch entire/abc1234-e3b0c4 "保護対象"
expect keep branch release/1.0 "保護対象"
expect keep branch keep-me/x "保護対象"
expect done worktree wt-merged ".env.local"
expect done branch wt-merged
expect error worktree wt-dirty
expect error branch wt-dirty "used by worktree"
expect error worktree wt-untracked
expect error worktree wt-locked
expect done branch wt-gone
expect error worktree wt-locked-gone "ディレクトリに入れない"
expect error branch wt-locked-gone "used by worktree"
expect keep worktree wt-merging "進行中"
expect keep worktree wt-here "実行している場所"
expect done worktree "(detached)"

[ ! -e "$root/wt/wt-merged" ] && pass "worktree wt-merged を消した" || fail "worktree wt-merged が残っている"
[ ! -e "$root/wt/wt-detached" ] && pass "detached worktree を消した" || fail "detached worktree が残っている"
for w in wt-dirty wt-untracked wt-locked wt-merging wt-here; do
  [ -e "$root/wt/$w" ] && pass "worktree $w は残す" || fail "worktree $w が消えた"
done
for b in wt-untracked wt-locked wt-merging wt-here more-after release/1.0; do
  exists "$b" && pass "branch $b は残す" || fail "branch $b が消えた"
done
git worktree list --porcelain | grep -q 'wt-gone$' && fail "wt-gone の管理情報が残っている" || pass "wt-gone を prune した"

# --- git の失敗を差し込む -------------------------------------------------
# 包みの git は、引数が <pattern> を含むときだけ fatal を出して 128 で終わる(git の失敗の標準的な形)
real_git=$(command -v git)
wrap_git() { # <bin-dir> <pattern>
  mkdir -p "$1"
  printf '#!/bin/sh\ncase " $* " in *"%s"*) echo "fatal: injected failure" >&2; exit 128 ;; esac\nexec "%s" "$@"\n' "$2" "$real_git" >"$1/git"
  chmod +x "$1/git"
}
run_with() { # <bin-dir> <out-name>: 包みを使って実行する。終了コードを run_rc に入れる
  run_rc=0
  (cd "$root/repo" && PATH="$1:$PATH" "$clean") >"$root/$2.tsv" 2>"$root/$2.err" || run_rc=$?
}
expect_in() { # <out-name> result kind name [detail-substring]
  local f=$1
  shift
  local got
  got=$(awk -F'\t' -v k="$2" -v n="$3" '$2 == k && $3 == n { print $1 "\t" $5 }' "$root/$f.tsv")
  if [ "${got%%$'\t'*}" = "$1" ] && [[ "$got" == *"${4:-}"* ]]; then
    pass "$f: $2 $3 → $1"
  else
    fail "$f: $2 $3 → 期待 $1${4:+ ($4)} / 実際 ${got:-(出力なし)}"
  fi
}

# ls-files(一緒に消える ignored ファイル)が失敗しても止まらず、その worktree を残してほかを続ける
wt wt-lsfail 20
branch_with after-lsfail x1
git merge -q --ff-only after-lsfail
wrap_git "$root/bin-lsfail" " -C $root/wt/wt-lsfail ls-files "
run_with "$root/bin-lsfail" lsfail
[ "$run_rc" = 0 ] && pass "lsfail: 終了コード 0" || fail "lsfail: 終了コード $run_rc"
expect_in lsfail keep worktree wt-lsfail "ignored ファイルを確かめられない"
expect_in lsfail done branch after-lsfail
[ -e "$root/wt/wt-lsfail" ] && pass "worktree wt-lsfail は残す" || fail "worktree wt-lsfail が消えた"

# 進行中の操作を確かめる rev-parse が失敗したら、その worktree を消さずに残す
wt wt-revfail 21
: >"$(git -C "$root/wt/wt-revfail" rev-parse --absolute-git-dir)/MERGE_HEAD"
wrap_git "$root/bin-revfail" " -C $root/wt/wt-revfail rev-parse "
run_with "$root/bin-revfail" revfail
[ "$run_rc" = 0 ] && pass "revfail: 終了コード 0" || fail "revfail: 終了コード $run_rc"
expect_in revfail keep worktree wt-revfail "確かめられない"
[ -e "$root/wt/wt-revfail" ] && pass "worktree wt-revfail は残す" || fail "worktree wt-revfail が消えた"

# 進行中の操作の印はどれも、worktree ごとの git ディレクトリで見つけて残す
pr=30
for m in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
  n=$(printf %s "$m" | tr 'A-Z_' 'a-z-')
  wt "wt-op-$n" "$pr"
  pr=$((pr + 1))
  gd=$(git -C "$root/wt/wt-op-$n" rev-parse --absolute-git-dir)
  case $m in rebase-*) mkdir "$gd/$m" ;; *) : >"$gd/$m" ;; esac
done
run_with "$root/bin-none" ops
for m in rebase-merge rebase-apply merge-head cherry-pick-head revert-head bisect-log; do
  expect_in ops keep worktree "wt-op-$m" "進行中"
done

echo
if [ "$fails" = 0 ]; then echo "全件成功"; else echo "失敗 $fails 件"; exit 1; fi
