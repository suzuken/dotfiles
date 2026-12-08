#!/usr/bin/env bash
# Claude Code PreToolUse hook for the Bash tool.
# Blocks (exit 2, guidance on stderr) a few commands that have caused trouble:
#   1. bunx biome            (stale cached version -> false-positive checks)
#   2. git push without an explicit :refs/heads/ refspec
#   3. bare git stash / stash pop / stash push without -m (stash is shared)
#   4. gh pr merge --delete-branch while open PRs are stacked on the branch
# Anything unexpected (unreadable JSON, gh failure) fails open (exit 0).
# Needs only bash (3.2 ok) and jq; gh for rule 4.
# Limitation: tokenizing is naive (quotes, && ; || | & newline, subshell
# parens). Heredoc bodies (<<WORD, <<-WORD, quoted or not) are skipped.

input="$(cat)"
command -v jq >/dev/null 2>&1 || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)" || exit 0
[ -n "$cmd" ] || exit 0

block() {
  printf 'guard-bash: blocked. %s\n' "$1" >&2
  exit 2
}

# --- rules (operate on the SEG array: one simple command, quotes removed) ---

has_flag() { # has_flag <exact> ... ; true if any token in SEG equals one of the args
  local t f
  for t in "${SEG[@]}"; do
    for f in "$@"; do [ "$t" = "$f" ] && return 0; done
  done
  return 1
}

check_bunx() {
  local i=1 t
  [ "${SEG[0]}" = bun ] && { [ "${SEG[1]:-}" = x ] || return 0; i=2; }
  while [ "$i" -lt "${#SEG[@]}" ]; do
    t="${SEG[$i]}"
    case "$t" in
      -*) i=$((i + 1)) ;;
      biome | biome@* | @biomejs/biome | @biomejs/biome@*)
        block "bunx may run a stale cached biome and give false results. Use ./node_modules/.bin/biome instead." ;;
      *) return 0 ;;
    esac
  done
}

# Sets GIT_SUB and GIT_ARGS (tokens after the subcommand) from SEG.
git_parse() {
  local i=1 t n=${#SEG[@]}
  GIT_SUB=""
  GIT_ARGS=()
  while [ "$i" -lt "$n" ]; do
    t="${SEG[$i]}"
    case "$t" in
      -C | -c | --git-dir | --work-tree | --namespace) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *) break ;;
    esac
  done
  [ "$i" -lt "$n" ] || return 1
  GIT_SUB="${SEG[$i]}"
  i=$((i + 1))
  while [ "$i" -lt "$n" ]; do GIT_ARGS[${#GIT_ARGS[@]}]="${SEG[$i]}"; i=$((i + 1)); done
  return 0
}

check_git_push() {
  local a
  for a in "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"; do
    case "$a" in
      --delete | -d | --tags | --dry-run | -h | --help) return 0 ;;
      *refs/tags/*) return 0 ;;
      *:refs/heads/*) return 0 ;;
      :?*) return 0 ;; # ":branch" deletes the remote branch
    esac
  done
  block "git push without an explicit refspec can push to the wrong branch (upstream may point elsewhere). Use: git push origin <branch>:refs/heads/<branch>"
}

check_git_stash() {
  local sub="${GIT_ARGS[0]:-}" a
  case "$sub" in
    list | show | apply | drop | branch | clear | create | store) return 0 ;;
  esac
  local msg="stash is shared across worktrees and concurrent sessions, so a bare stash or pop can take someone else's changes. Make a WIP commit, or: git stash push -u -m <tag>, then git stash apply <sha>."
  case "$sub" in
    "" | pop) block "$msg" ;;
  esac
  # push / save / -options: require -m or --message
  for a in "${GIT_ARGS[@]}"; do
    case "$a" in
      -m | -m?* | --message | --message=*) return 0 ;;
      -[a-zA-Z]*m*) [ "${a#--}" = "$a" ] && return 0 ;; # combined short flags like -um
    esac
  done
  block "$msg"
}

check_gh_merge() {
  has_flag --delete-branch || {
    local t found=1
    for t in "${SEG[@]}"; do
      case "$t" in -*d*) [ "${t#--}" = "$t" ] && found=0 ;; esac
    done
    [ "$found" = 0 ] || return 0
  }
  command -v gh >/dev/null 2>&1 || return 0

  local i=3 n=${#SEG[@]} t pr="" repo=""
  while [ "$i" -lt "$n" ]; do
    t="${SEG[$i]}"
    case "$t" in
      -R | --repo) repo="${SEG[$((i + 1))]:-}"; i=$((i + 2)) ;;
      --repo=*) repo="${t#--repo=}"; i=$((i + 1)) ;;
      -R?*) repo="${t#-R}"; i=$((i + 1)) ;;
      -b | --body | -t | --subject | -A | --author-email | -F | --body-file | --match-head-commit) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *) [ -n "$pr" ] || pr="$t"; i=$((i + 1)) ;;
    esac
  done

  local rarg=()
  [ -n "$repo" ] && rarg=(-R "$repo")
  local view head base
  view="$(gh pr view ${pr:+"$pr"} --json headRefName,baseRefName,url "${rarg[@]+"${rarg[@]}"}" 2>/dev/null)" || {
    echo "guard-bash: warning: could not look up the PR with gh; skipping the stacked-PR check." >&2
    return 0
  }
  head="$(printf '%s' "$view" | jq -r '.headRefName // empty' 2>/dev/null)"
  base="$(printf '%s' "$view" | jq -r '.baseRefName // empty' 2>/dev/null)"
  if [ -z "$repo" ]; then
    # url is https://<host>[/prefix]/<owner>/<repo>/pull/<n>; gh pr view has no base-repo field
    repo="$(printf '%s' "$view" | jq -r '.url // empty | sub("/pull/[0-9]+$"; "") | split("/") | if length >= 5 then "\(.[-2])/\(.[-1])" else empty end' 2>/dev/null)"
    [ -n "$repo" ] && rarg=(-R "$repo")
  fi
  [ -n "$head" ] || { echo "guard-bash: warning: could not read the PR head branch; skipping the stacked-PR check." >&2; return 0; }

  local children count
  children="$(gh pr list --base "$head" --state open --json number,url "${rarg[@]+"${rarg[@]}"}" 2>/dev/null)" || {
    echo "guard-bash: warning: could not list child PRs with gh; skipping the stacked-PR check." >&2
    return 0
  }
  count="$(printf '%s' "$children" | jq 'length' 2>/dev/null)" || return 0
  [ "${count:-0}" -ge 1 ] 2>/dev/null || return 0

  local list
  list="$(printf '%s' "$children" | jq -r '.[] | "  #\(.number) \(.url)"')"
  block "Open PRs are stacked on '$head'; deleting it auto-closes them and they cannot be reopened.
$list
Retarget first: gh pr edit <child> --base ${base:-<base of this PR>}   (then merge)"
}

dispatch() {
  [ "${#SEG[@]}" -gt 0 ] || return 0
  # skip leading VAR=value assignments and the `command`/`exec` wrappers
  while [ "${#SEG[@]}" -gt 0 ]; do
    case "${SEG[0]}" in
      [A-Za-z_]*=* | command | exec | env) SEG=("${SEG[@]:1}") ;;
      *) break ;;
    esac
  done
  [ "${#SEG[@]}" -gt 0 ] || return 0
  case "${SEG[0]}" in
    bunx | bun) check_bunx ;;
    git)
      git_parse || return 0
      case "$GIT_SUB" in
        push) check_git_push ;;
        stash) check_git_stash ;;
      esac ;;
    gh)
      [ "${SEG[1]:-}" = pr ] && [ "${SEG[2]:-}" = merge ] && check_gh_merge ;;
  esac
  return 0
}

# --- tokenizer: split into simple commands, honoring quotes ---

SEG=()
tok=""
have_tok=0
flush_tok() {
  if [ "$have_tok" = 1 ]; then SEG[${#SEG[@]}]="$tok"; fi
  tok=""
  have_tok=0
}
end_seg() {
  flush_tok
  dispatch
  SEG=()
}

# Heredocs: delimiters seen on the current line; bodies are skipped at the newline.
HD_WORDS=()
HD_DASH=()

# Parse the delimiter after "<<" (i points at the second "<"); advances i.
read_heredoc_word() {
  local dash=0 w="" q="" ch
  i=$((i + 1))
  if [ "${cmd:$((i + 1)):1}" = "-" ]; then dash=1; i=$((i + 1)); fi
  i=$((i + 1))
  while [ "${cmd:$i:1}" = " " ] || [ "${cmd:$i:1}" = $'\t' ]; do i=$((i + 1)); done
  while [ "$i" -lt "$len" ]; do
    ch="${cmd:$i:1}"
    if [ -n "$q" ]; then
      if [ "$ch" = "$q" ]; then q=""; else w="$w$ch"; fi
    else
      case "$ch" in
        "'" | '"') q="$ch" ;;
        ' ' | $'\t' | $'\n' | ';' | '&' | '|' | '(' | ')' | '<' | '>') break ;;
        "\\") ;;
        *) w="$w$ch" ;;
      esac
    fi
    i=$((i + 1))
  done
  i=$((i - 1))
  HD_WORDS[${#HD_WORDS[@]}]="$w"
  HD_DASH[${#HD_DASH[@]}]="$dash"
}

# i points at a newline; advance i to the end of each pending heredoc body.
skip_heredoc_bodies() {
  local n=${#HD_WORDS[@]} k=0 line
  while [ "$k" -lt "$n" ]; do
    while [ "$i" -lt "$len" ]; do
      rest="${cmd:$((i + 1))}"
      line="${rest%%$'\n'*}"
      i=$((i + 1 + ${#line}))
      [ "${HD_DASH[$k]}" = 1 ] && while [ "${line#$'\t'}" != "$line" ]; do line="${line#$'\t'}"; done
      [ "$line" = "${HD_WORDS[$k]}" ] && break
    done
    k=$((k + 1))
  done
  HD_WORDS=()
  HD_DASH=()
}

len=${#cmd}
i=0
quote=""
while [ "$i" -lt "$len" ]; do
  c="${cmd:$i:1}"
  if [ "$quote" = "'" ]; then
    if [ "$c" = "'" ]; then quote=""; else tok="$tok$c"; fi
  elif [ "$quote" = '"' ]; then
    if [ "$c" = '"' ]; then
      quote=""
    elif [ "$c" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
      i=$((i + 1)); tok="$tok${cmd:$i:1}"
    else
      tok="$tok$c"
    fi
  else
    case "$c" in
      "'") quote="'"; have_tok=1 ;;
      '"') quote='"'; have_tok=1 ;;
      "\\") i=$((i + 1)); tok="$tok${cmd:$i:1}"; have_tok=1 ;;
      ' ' | $'\t') flush_tok ;;
      '<')
        if [ "${cmd:$((i + 1)):1}" = "<" ] && [ "${cmd:$((i + 2)):1}" != "<" ] &&
           { [ "$i" = 0 ] || [ "${cmd:$((i - 1)):1}" != "<" ]; }; then
          flush_tok; read_heredoc_word
        else
          tok="$tok$c"; have_tok=1
        fi ;;
      $'\n')
        end_seg
        [ "${#HD_WORDS[@]}" -gt 0 ] && skip_heredoc_bodies ;;
      ';' | '&' | '|' | '(' | ')' | '`') end_seg ;;
      *) tok="$tok$c"; have_tok=1 ;;
    esac
  fi
  i=$((i + 1))
done
end_seg
exit 0
