#!/usr/bin/env bash
# Tests for dot_claude/hooks/executable_guard-bash.sh.
# Run: bash tests/guard-bash.test.sh   (or: just test)
set -u

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/dot_claude/hooks/executable_guard-bash.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export GH_STUB_LOG="$tmp/gh.log"

# Fake gh controlled by GH_STUB_MODE: children | none | fail
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$GH_STUB_LOG"
case "$GH_STUB_MODE" in
  fail) echo "gh: boom" >&2; exit 1 ;;
esac
case "$1 $2" in
  "pr view")
    # Like real gh, reject JSON fields that `gh pr view` does not have.
    case "$*" in
      *baseRepository*) echo 'Unknown JSON field: "baseRepository"' >&2; exit 1 ;;
    esac
    echo '{"headRefName":"parent-branch","baseRefName":"main","url":"https://github.com/o/r/pull/11"}' ;;
  "pr list")
    if [ "$GH_STUB_MODE" = children ]; then
      echo '[{"number":12,"url":"https://example.com/o/r/pull/12"},{"number":13,"url":"https://example.com/o/r/pull/13"}]'
    else
      echo '[]'
    fi ;;
esac
STUB
chmod +x "$tmp/bin/gh"

pass=0
fail=0

# check <expected exit> <command string> [gh mode]
check() {
  local want="$1" cmd="$2" mode="${3:-none}" got
  : > "$GH_STUB_LOG"
  jq -n --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}' |
    GH_STUB_MODE="$mode" PATH="$tmp/bin:$PATH" bash "$script" >/dev/null 2>"$tmp/err"
  got=$?
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: want=$want got=$got mode=$mode cmd=[$cmd]"
  fi
}

# raw stdin variant
check_raw() {
  local want="$1" input="$2" got
  printf '%s' "$input" | PATH="$tmp/bin:$PATH" bash "$script" >/dev/null 2>&1
  got=$?
  if [ "$got" = "$want" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); echo "FAIL: want=$want got=$got raw=[$input]"
  fi
}

# --- fail-open ---
check_raw 0 'not json'
check_raw 0 ''
check_raw 0 '{"tool_name":"Bash"}'
check_raw 0 '{"tool_name":"Bash","tool_input":{"command":null}}'

# --- 1. bunx biome ---
check 2 'bunx biome check .'
check 2 'bunx @biomejs/biome check .'
check 2 'bunx --bun biome lint'
check 2 'bunx @biomejs/biome@1.9.4 format'
check 2 'cd app && bunx biome check'
check 0 './node_modules/.bin/biome check .'
check 0 'bunx tsc --noEmit'
check 0 'echo "bunx biome"'
check 0 'git commit -m "bunx biome is stale"'

# --- 2. git push ---
check 2 'git push'
check 2 'git push origin'
check 2 'git push origin main'
check 2 'git push -u origin feature'
check 2 'git push --force-with-lease origin feature'
check 2 'git -C /some/dir push origin feature'
check 2 'git status && git push origin feature'
check 2 'git commit -m x; git push'
check 2 'git commit -m x || git push origin x'
check 0 'git push origin feature:refs/heads/feature'
check 0 'git push -u origin HEAD:refs/heads/feature'
check 0 'git push origin --delete feature'
check 0 'git push origin -d feature'
check 0 'git push origin :feature'
check 0 'git push --tags'
check 0 'git push origin v1.0:refs/tags/v1.0'
check 0 'git push origin refs/tags/v1.0'
check 0 'git push --dry-run origin main'
check 0 'git push -h'
check 0 'git commit -m "git push origin main"'
check 0 'echo "git push" | cat'
check 0 'git pull'

# --- 3. git stash ---
check 2 'git stash'
check 2 'git stash pop'
check 2 'git stash push'
check 2 'git stash push -u'
check 2 'git stash save'
check 2 'git stash -u'
check 2 'git status && git stash'
check 0 'git stash list'
check 0 'git stash show -p'
check 0 'git stash apply abc123'
check 0 'git stash drop stash@{0}'
check 0 'git stash push -u -m wip-tag'
check 0 'git stash push --message wip-tag'
check 0 'git stash push --message=wip-tag'
check 0 'git stash save -m wip'
check 0 'git commit -m "git stash pop"'

# --- 4. gh pr merge --delete-branch ---
check 2 'gh pr merge 5 --delete-branch' children
check 2 'gh pr merge 5 -d' children
check 2 'gh pr merge 5 --squash --delete-branch' children
check 2 'gh pr merge --delete-branch' children
check 2 'gh pr merge 5 -sd' children
check 0 'gh pr merge 5 --delete-branch' none
check 0 'gh pr merge 5 --delete-branch' fail
check 0 'gh pr merge 5 --squash' children
check 0 'gh pr merge 5 --auto' children
check 0 'gh pr view 5' children
check 0 'echo "gh pr merge 5 -d"' children

# --- heredoc bodies are not scanned ---
nl=$'\n'
body="git push origin main${nl}git stash${nl}bunx biome check${nl}gh pr merge 1 -d"
check 0 "cat > f <<EOF${nl}${body}${nl}EOF" children
check 0 "cat > f <<'EOF'${nl}${body}${nl}EOF" children
check 0 "cat > f <<\"EOF\"${nl}${body}${nl}EOF" children
check 0 "cat > f <<-EOF${nl}${body}${nl}	EOF" children
check 0 "gh pr create --body-file - <<EOF${nl}${body}${nl}EOF" children
check 0 "cat <<A > f${nl}git push${nl}A${nl}echo done"
check 2 "cat > f <<EOF${nl}text${nl}EOF${nl}git push origin main"
check 2 "cat > f <<'EOF'${nl}${body}${nl}EOF${nl}bunx biome check"
check 2 "git push origin main <<EOF${nl}text${nl}EOF"
check 2 "cat <<EOF && git stash${nl}body${nl}EOF"
check 0 "git commit -m 'a <<EOF' && echo ok"

check 2 "cat <<< word${nl}git push origin main"
check 0 "cat <<< word && echo ok"

# stub bookkeeping: PR number / --repo / current-branch forms reach gh
check 2 'gh pr merge 5 -d -R o/r' children
grep -q 'pr view 5' "$GH_STUB_LOG" && grep -q -- '-R o/r' "$GH_STUB_LOG" \
  && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: -R not forwarded: $(cat "$GH_STUB_LOG")"; }
check 2 'gh pr merge --delete-branch' children
grep -q '^pr view --json' "$GH_STUB_LOG" \
  && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: no-arg pr view: $(cat "$GH_STUB_LOG")"; }
grep -q 'pr list --base parent-branch' "$GH_STUB_LOG" \
  && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: pr list base: $(cat "$GH_STUB_LOG")"; }

# guidance mentions the child PRs and the fix
: > "$GH_STUB_LOG"
jq -n --arg c 'gh pr merge 5 -d' '{tool_name:"Bash",tool_input:{command:$c}}' |
  GH_STUB_MODE=children PATH="$tmp/bin:$PATH" bash "$script" 2>"$tmp/err" >/dev/null
if grep -q '12' "$tmp/err" && grep -q 'gh pr edit' "$tmp/err" && grep -q 'main' "$tmp/err"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: guidance text: $(cat "$tmp/err")"
fi

# gh failure warns on stderr but passes
jq -n --arg c 'gh pr merge 5 -d' '{tool_name:"Bash",tool_input:{command:$c}}' |
  GH_STUB_MODE=fail PATH="$tmp/bin:$PATH" bash "$script" 2>"$tmp/err" >/dev/null
if [ -s "$tmp/err" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: no warning on gh failure"; fi

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
