# scan.sh と apply.sh の共通部分。source して使う。
#
# 環境変数:
#   HOUSEKEEPING_REMOTE   対象リモート(既定 origin)
#   HOUSEKEEPING_PROTECT  追加の保護パターン(空白区切りの glob。例 "release/* sandbox")
# git config:
#   housekeeping.protect  追加の保護パターン(複数指定可。git config --add で足す)
#
# 削除の可否を決める判定(lib.sh、scan.sh と apply.sh の判定の経路)は、ヒアドキュメントとヒアストリングを使わない。
# bash はこれらを一時ファイルで渡すことがあり、作れないと入力が空になって「保護対象でない」「使用中でない」と
# 判定してしまう。skill-dev/housekeeping/test.sh(リポジトリ側)が書き方を確かめている。プロセス置換(< <(...))は /dev/fd を使うので対象にしない。
# 判定の結果が空になったときは、残す側に倒す(hk_parse_action)。

set -f # 保護パターンの glob をファイル名に展開させない

hk_remote=${HOUSEKEEPING_REMOTE:-origin}

# hk_mktemp_dir: 一時ディレクトリを作り、そのパスを返す。作れなければ理由を stderr に出して失敗を返す。
# $(...) の中では exit しても呼び出し元は止まらないので、呼び出し側は必ず `|| exit 1` で止まる。
# macOS の mktemp はテンプレートを付けないと TMPDIR を見ずに /var/folders/... を使う。
# サンドボックスではそこに書けないことがあるので、場所をテンプレートで明示する。
hk_mktemp_dir() {
  local base=${TMPDIR:-/tmp} d
  if d=$(mktemp -d "${base%/}/housekeeping.XXXXXX") && [ -n "$d" ] && [ -d "$d" ]; then
    printf '%s\n' "$d"
    return 0
  fi
  echo "error: 一時ディレクトリを作れない($base)。TMPDIR=<書き込める場所> で実行し直すか、サンドボックスの外で実行する" >&2
  return 1
}

hk_default_branch() {
  local b
  b=$(git symbolic-ref --quiet --short "refs/remotes/$hk_remote/HEAD" 2>/dev/null)
  b=${b#"$hk_remote/"}
  if [ -z "$b" ]; then
    b=$(gh repo view --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)
  fi
  printf '%s\n' "$b"
}

# 監査用ブランチ(entire.io の entire/checkpoints/v1 と、セッション中の shadow ブランチ entire/<commit>-<worktree>)は
# 名前空間ごと保護する。shadow ブランチの後始末は Entire 自身(entire clean)に任せる。
hk_protect_patterns() {
  local p IFS=$' \t\n'
  set -f # 呼び出し元の設定に頼らず、HOUSEKEEPING_PROTECT の glob を展開させない($(...) の中で呼ぶので外には漏れない)
  local cfg rc
  printf '%s\n' 'entire/*' main master develop gh-pages "$1"
  # 終了コード 1 はキーが無いだけ。それ以外の失敗は、設定による保護が落ちないよう失敗として返す
  cfg=$(git config --get-all housekeeping.protect 2>/dev/null)
  rc=$?
  [ "$rc" -le 1 ] || return 1
  [ -z "$cfg" ] || printf '%s\n' "$cfg"
  for p in ${HOUSEKEEPING_PROTECT:-}; do printf '%s\n' "$p"; done
}

# hk_is_protected <branch> <default-branch>
# パターンは1行ずつ切り出して case で照合する。単語分割を使わないので、glob がファイル名に展開されることもない。
hk_is_protected() {
  local p rest
  # 一覧を取れなければ(失敗した、または組み込みのパターンすら出ない)保護対象とみなす
  rest=$(hk_protect_patterns "$2") && [ -n "$rest" ] || return 0
  while [ -n "$rest" ]; do
    p=${rest%%$'\n'*}
    case $rest in *$'\n'*) rest=${rest#*$'\n'} ;; *) rest='' ;; esac
    [ -n "$p" ] || continue
    case "$1" in $p) return 0 ;; esac
  done
  return 1
}

# hk_parse_action <"action<TAB>reason">: 判定の結果をグローバル変数 action と reason に分ける。
# 1行の「既知の action<TAB>理由」でなければ(空、タブが無い、複数行、未知の action)、残す側に倒す
hk_parse_action() {
  case $1 in
    *$'\n'* | '') action='' ;;
    *$'\t'*) action=${1%%$'\t'*} reason=${1#*$'\t'} ;;
    *) action='' ;;
  esac
  case $action in
    delete | ask | keep | prune) ;;
    *) action=keep reason="判定できなかった" ;;
  esac
}

# 実行中プロセスのカレントディレクトリ一覧("pid<TAB>command<TAB>cwd")。
# lsof が無い、またはほかのプロセスを見られないときは、空を返す。
# 空は「確かめられない」の意味で、hk_path_in_use が使用中として扱う。
hk_process_cwds() {
  local out
  command -v lsof >/dev/null 2>&1 || return 0
  out=$(lsof -w -a -d cwd -FpRcn 2>/dev/null | awk '
    /^p/ { pid = substr($0, 2) }
    /^R/ { ppid = substr($0, 2) }
    /^c/ { cmd = substr($0, 2) }
    /^n/ { printf "%s\t%s\t%s\t%s\n", pid, ppid, cmd, substr($0, 2) }')
  hk_sees_other_processes "$out" "$$" || return 0
  printf '%s\n' "$out" | cut -f1,3-
}

# hk_sees_other_processes <"pid<TAB>ppid<TAB>command<TAB>cwd" の一覧> <self-pid>:
# 一覧がほかのプロセスまで見えているかを返す。macOS のサンドボックスの中では、自分を含む木
# (サンドボックスの中で起動したプロセス)しか出ず、自分が出るだけでは見えているとは言えない。
# 見えているとみなすのは、自分が一覧にあり、かつ次のどちらかに当たるとき。
#   - 自分の木の外のプロセスが出ている(見えるプロセスの親をたどった根が、自分の根とも pid 1 以下とも違う)
#   - 自分から親をたどると、pid 1 以下(launchd / init)まで届く
# 根が pid 1 以下の別の木は、根拠に数えない。サンドボックスの中でも、親が死んで launchd に
# 引き取られたプロセス(git fetch が切り離した gc など)は、根が pid 1 になって一覧に出る。
hk_sees_other_processes() {
  printf '%s\n' "$1" | awk -F'\t' -v self="$2" '
    $1 != "" { parent[$1] = $2 }
    function root(p) { while (p in parent && !(p in seen)) { seen[p] = 1; p = parent[p] }; return p }
    END {
      if (!(self in parent)) exit 1
      r = root(self); delete seen
      if (r + 0 <= 1) exit 0
      for (p in parent) { q = root(p); delete seen; if (q != r && q + 0 > 1) exit 0 }
      exit 1
    }'
}

# hk_path_in_use <path> <process-cwds>: path 以下をカレントにしているプロセスを1つ、"pid <pid> <command>" の形で返す。
# プロセス一覧が空(確かめられない)なら、残す側に倒すため、そのことを返す。
hk_path_in_use() {
  if [ -z "$2" ]; then
    printf '%s\n' "lsof でプロセスを確かめられない"
    return
  fi
  # 入力を最後まで読む(途中で exit するとパイプの書き手が SIGPIPE で失敗し、pipefail で結果ごと失われる)
  printf '%s\n' "$2" | awk -F'\t' -v p="$1" -v self="$$" '
    !found && $1 != self && ($3 == p || index($3, p "/") == 1) { print "pid " $1 " " $2; found = 1 }'
}

# hk_in_progress_op <worktree-path>: 進行中の rebase / merge / cherry-pick / revert / bisect を返す。
# 調べる場所を git から得られなければ、「進行中の操作なし」と区別するため失敗を返す(呼び出し側が残す側に倒す)
hk_in_progress_op() {
  local f p
  for f in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
    p=$(git -C "$1" rev-parse --path-format=absolute --git-path "$f" 2>/dev/null) && [ -n "$p" ] || return 1
    if [ -e "$p" ]; then
      printf '%s\n' "$f"
      return
    fi
  done
}
