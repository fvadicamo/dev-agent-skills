#!/usr/bin/env bash
# Regression cases for the git working-tree rule, decided on REAL repo state.
# Unlike cases/*.txt (string-only), every case here builds a git repo in a known
# state and runs the hook with cwd inside it.
#
#   bash tests/git-state.sh            # usually run through tests/run.sh
#   GUARD_HOOK=/path/to/hook.sh bash tests/git-state.sh
#
# The "main clone" fixtures live under this tests/ dir, deliberately NOT under a
# temp dir: a temp dir is a disposable tree for the rule, so a main clone there
# would make every ASK case pass silently for the wrong reason. The run refuses
# to start if the tests dir itself sits in a disposable location.
# Output: one line per failing case ("FAIL <id> ..."), then a summary line
# "git-state.sh PASS=n FAIL=m". Exit 1 on any failure, 2 on environment.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOK="${GUARD_HOOK:-$here/../hooks/guard-destructive.sh}"
[[ -f "$HOOK" ]] || { echo "hook not found: $HOOK" >&2; exit 2; }
command -v jq >/dev/null && command -v git >/dev/null || { echo "jq and git are required" >&2; exit 2; }
case "$here/" in
  /tmp/*|/private/tmp/*|/var/tmp/*|/var/folders/*|/private/var/folders/*|*/.claude/worktrees/?*/*)
    echo "tests dir $here is a disposable location for the rule: main-clone cases would be meaningless" >&2; exit 2 ;;
esac

work=$(mktemp -d "$here/.git-state.XXXXXX") || exit 2
tmpw=$(mktemp -d /tmp/guard-git-state.XXXXXX) || exit 2
tmpw=$(cd "$tmpw" && pwd -P)
trap 'rm -rf "$work" "$tmpw"' EXIT

# Run from a git hook (the pre-commit), GIT_DIR / GIT_INDEX_FILE & co. are
# exported for the OUTER repo and would leak into every fixture repo.
unset $(git rev-parse --local-env-vars)

g() { git -c user.email=t@example.invalid -c user.name=t -c init.defaultBranch=main "$@"; }

# A small Python-like repo, all files committed and clean.
mkrepo() {
  local r=$1 f
  g init -q "$r"
  for f in src/pkg/cli/aggregate_cmd.py src/pkg/aggregate/builtin.py src/pkg/service/opening.py \
           src/pkg/ct/compare.py src/pkg/server/app.py src/pkg/mcp/server.py "src/pkg/a b.py" README.md; do
    mkdir -p "$r/$(dirname "$f")"; printf 'x = 1\n' > "$r/$f"
  done
  g -C "$r" add -A && g -C "$r" commit -qm init
}
dirty()  { printf 'y = 2\n' >> "$1/$2"; }
staged() { printf 'y = 2\n' >> "$1/$2"; g -C "$1" add -- "$2"; }

p=0; f=0; NL=$'\n'
check() {  # id expected cwd command [GUARD_ALLOWED_EXTRA]
  local id=$1 exp=$2 dir=$3 cmd=$4 extra=${5-} out rc got
  out=$(jq -nc --arg c "$cmd" --arg w "$dir" '{tool_input:{command:$c},cwd:$w}' \
        | GUARD_ALLOWED_EXTRA="$extra" bash "$HOOK" 2>&1); rc=$?
  if   [[ $rc -eq 2 ]]; then got=BLOCK
  elif printf '%s' "$out" | grep -qE '"permissionDecision":[[:space:]]*"ask"'; then got=ASK
  elif [[ $rc -eq 0 && -z "$out" ]]; then got=SILENT
  else got="ERR(rc=$rc)"; fi
  if [[ "$got" == "$exp" ]]; then p=$((p+1)); else f=$((f+1)); echo "FAIL $id exp=$exp got=$got | $cmd"; fi
}

SED1="sed -i '' 's/^    conn = open_existing_db(state(ctx))\$/    conn = open_db(state(ctx))/' src/pkg/cli/aggregate_cmd.py"

# ---------------------------------------------------------------- must be SILENT
# 1. main clone, file clean before the command; the command mutates then restores it.
r=$work/c1; mkrepo "$r"
check c1 SILENT "$r" "$SED1 && uv run pytest -q tests/unit/test_x.py; git checkout -- src/pkg/cli/aggregate_cmd.py && git status --short"

# 2. agent worktree under <repo>/.claude/worktrees/agent-<id>, detached HEAD, file
#    ALREADY dirty (a previous mutation): only the disposable-tree rule clears it.
r=$work/c2; mkrepo "$r"; g -C "$r" worktree add -q --detach "$r/.claude/worktrees/agent-a1b2c3"
wt=$r/.claude/worktrees/agent-a1b2c3; dirty "$wt" src/pkg/aggregate/builtin.py
check c2 SILENT "$wt" "git checkout -- src/pkg/aggregate/builtin.py"

# 3. throwaway copy under a temp dir, file already dirty.
r=$work/c3; mkrepo "$r"; tree=$tmpw/sess/scratchpad/r2/tree
mkdir -p "$(dirname "$tree")"; g -C "$r" worktree add -q --detach "$tree"; dirty "$tree" src/pkg/service/opening.py
check c3  SILENT "$tree" "git checkout -- src/pkg/service/opening.py; sed -i '' 's/a/b/' src/pkg/ct/compare.py && pytest -q; git checkout -- src/pkg/ct/compare.py"
#    same, reached with a cd from a main clone whose copy of the file is ALSO dirty:
#    silent only if the cd is followed.
dirty "$r" src/pkg/service/opening.py
check c3b SILENT "$r" "cd $tree && git checkout -- src/pkg/service/opening.py"

# 4. several files mutated in a row, all clean before; a directory pathspec.
r=$work/c4; mkrepo "$r"
check c4 SILENT "$r" "sed -i '' 's/a/b/' src/pkg/server/app.py && sed -i '' 's/a/b/' src/pkg/mcp/server.py && pytest -q; git checkout -- src && git status --short"

# ---------------------------------------------------------------- must ASK
# 5. the file has uncommitted changes before the command.
r=$work/c5; mkrepo "$r"; dirty "$r" src/pkg/cli/aggregate_cmd.py
check c5 ASK "$r" "git checkout -- src/pkg/cli/aggregate_cmd.py"

# 6. broad pathspec in the main clone with any modified file.
r=$work/c6; mkrepo "$r"; dirty "$r" README.md
check c6a ASK "$r" "git checkout -- ."
check c6b ASK "$r" "git restore ."

# 7. reset --hard / clean -fd in the main clone, whatever the state: CLEAN here, so
#    only the verb rule can make them ask.
r=$work/c7; mkrepo "$r"
check c7a ASK "$r" "git reset --hard"
check c7b ASK "$r" "git clean -fd"

# 8. a change only in the index, then restore of index and worktree.
r=$work/c8; mkrepo "$r"; staged "$r" src/pkg/ct/compare.py
check c8 ASK "$r" "git restore --staged --worktree src/pkg/ct/compare.py"

# ---------------------------------------------- where the state cannot be trusted
# 9. assume-unchanged: git diff reports clean, checkout still overwrites the edit.
r=$work/c9; mkrepo "$r"; g -C "$r" update-index --assume-unchanged src/pkg/ct/compare.py; dirty "$r" src/pkg/ct/compare.py
check c9 ASK "$r" "git checkout -- src/pkg/ct/compare.py"
# 10. clean at hook time, but an earlier git command brings stashed work in.
r=$work/c10; mkrepo "$r"
check c10 ASK "$r" "git stash pop && git checkout -- src/pkg/ct/compare.py"
# 11. a quoted path with a space is ONE path: dirty -> ask, clean -> silent.
r=$work/c11; mkrepo "$r"
check c11a SILENT "$r" "git checkout -- \"src/pkg/a b.py\""
dirty "$r" "src/pkg/a b.py"
check c11b ASK    "$r" "git checkout -- \"src/pkg/a b.py\""
# 12. cd inside a subshell does not move the outer git command; the main clone's
#     file is dirty, and a naive cd simulation would land in the temp tree.
r=$work/c12; mkrepo "$r"; dirty "$r" src/pkg/service/opening.py
check c12 ASK "$r" "(cd $tree && true); git checkout -- src/pkg/service/opening.py"
#     same, with the cd in a clean position INSIDE the subshell: only the subshell
#     rule can see that it does not reach the outer command.
check c12b ASK "$r" "(true; cd $tree; true); git checkout -- src/pkg/service/opening.py"
# 13. a second destructive command hidden inside an interpreter.
r=$work/c13; mkrepo "$r"; dirty "$r" src/pkg/server/app.py
check c13 ASK "$r" "git checkout -- src/pkg/ct/compare.py; bash -c 'git checkout -- src/pkg/server/app.py'"
# 14. a cd to a missing dir: with ';' the rest runs where we already are.
check c14 ASK "$r" "cd $tmpw/missing; git checkout -- src/pkg/server/app.py"
# 15. a non-literal path cannot be checked.
check c15 ASK "$r" "git checkout -- \$F"
# 16. command substitution: the parser does not follow it.
check c16 ASK "$r" "git checkout -- \$(git ls-files -m)"

# 17-22. a cd that may not move the git command. The main clone (c12) has a dirty
#     file; each line would be silent if the cd were taken as certain, because
#     its target is the temp tree.
r=$work/c12
check c17 ASK "$r" "cd $tree | cat; git checkout -- src/pkg/service/opening.py"
check c18 ASK "$r" "false && cd $tree; git checkout -- src/pkg/service/opening.py"
check c19 ASK "$r" "if false; then cd $tree; fi; git checkout -- src/pkg/service/opening.py"
check c20 ASK "$r" "cd $tree || git checkout -- src/pkg/service/opening.py"
#     the reverse: start in the temp tree and leave it in a way the parser does
#     not follow (builtin cd, zsh AUTO_CD on a bare directory name).
check c21 ASK "$tree" "builtin cd $r; git checkout -- src/pkg/service/opening.py"
check c22 ASK "$tree" "$r; git checkout -- src/pkg/service/opening.py"
# 23. a sourced file runs in this shell and can cd: here it moves to a repo
#     whose copy of the path is dirty, while the start repo is clean.
r=$work/c23; mkrepo "$r"; o=$work/c23-other; mkrepo "$o"; dirty "$o" src/pkg/ct/compare.py
printf 'cd %s\n' "$o" > "$r/env.sh"
check c23  ASK "$r" ". ./env.sh && git checkout -- src/pkg/ct/compare.py"
check c23b ASK "$r" "source ./env.sh && git checkout -- src/pkg/ct/compare.py"

# 24. backticks: the words the parser sees are not the paths git will get.
r=$work/c24; mkrepo "$r"; dirty "$r" src/pkg/ct/compare.py
check c24 ASK "$r" "git checkout -- \`echo src/pkg/ct/compare.py\`"

# 25. a quoted subcommand is still run by bash; it must not balance the count
#     against a destructive command hidden behind `env`.
r=$work/c25; mkrepo "$r"; dirty "$r" src/pkg/server/app.py
check c25 ASK "$r" "git \"checkout\" -- src/pkg/ct/compare.py; env git checkout -- src/pkg/server/app.py"
# 26. a heredoc body fed to bash is executed; the clean checkout beside it is not
#     the only one.
check c26 ASK "$r" "git checkout -- src/pkg/ct/compare.py${NL}bash <<'EOF'${NL}git checkout -- src/pkg/server/app.py${NL}EOF"
# 27. a plain directory named like an agent worktree inside a dirty clone: git
#     acts on the clone, which is not disposable.
r=$work/c27; mkrepo "$r"; dirty "$r" README.md; mkdir -p "$r/.claude/worktrees/agent-old"
check c27 ASK "$r" "cd .claude/worktrees/agent-old && git reset --hard"
# 28. $GUARD_ALLOWED_EXTRA lets rm delete there; it does not make clones there
#     disposable.
check c28 ASK "$r" "git reset --hard" "$work"
# 29-30. a symlink plus `..`: logical and physical cd disagree.
r=$work/c29; mkrepo "$r"; o=$work/c29-other; mkrepo "$o"; mkdir -p "$o/inner"; ln -s "$o/inner" "$r/link"
dirty "$r" README.md
check c29 ASK "$r" "cd link; cd ..; git checkout -- README.md"
git -C "$r" checkout -q -- README.md; dirty "$o" README.md
check c30 ASK "$r" "cd -P link/.. && git checkout -- README.md"
# 31-32. variables that redirect cd or git.
r=$work/c31; mkrepo "$r"; mkdir -p "$r/sub"; o=$work/c31-cdp; mkrepo "$o/sub"; dirty "$o/sub" README.md
check c31 ASK "$r" "CDPATH=$o; cd sub && git checkout -- :/README.md"
check c32 ASK "$r" "export GIT_DIR=$o/sub/.git GIT_WORK_TREE=$o/sub; git checkout -- README.md"
# 33. a clean filter hides the edit from git diff; checkout still rewrites it.
r=$work/c33; mkrepo "$r"; printf '*.py filter=strip\n' > "$r/.gitattributes"
g -C "$r" config filter.strip.clean "sed '/PRECIOUS/d'"; g -C "$r" add .gitattributes; g -C "$r" commit -qm attrs
printf 'PRECIOUS\n' >> "$r/src/pkg/ct/compare.py"
check c33 ASK "$r" "git checkout -- src/pkg/ct/compare.py"
# 34-35. from a temp tree, a directory change the parser cannot follow, then a
#     reset that would hit a real clone (c27's, dirty).
check c34 ASK "$tree" "eval cd $work/c27; git reset --hard"
#     and from a clean clone into one whose copy of the path is dirty (c23's).
mkrepo "$work/c34b"
check c34b ASK "$work/c34b" "eval cd $work/c23-other; git checkout -- src/pkg/ct/compare.py"
check c35 ASK "$tree" "zz_shell_function_or_alias $work/c27 && git reset --hard"
#     RESIDUAL, pinned on purpose: in a main clone the state check still runs
#     in the simulated directory after an unknown command (see the hook header).
r=$work/c36; mkrepo "$r"
check c36 SILENT "$r" "zz_shell_function_or_alias x; git checkout -- src/pkg/ct/compare.py"
# 37. read-only git commands agents use after a restore.
check c37 SILENT "$r" "sed -i '' 's/a/b/' src/pkg/ct/compare.py; git checkout -- src/pkg/ct/compare.py && git --no-pager diff --stat && git stash list && git branch --show-current"

# 38-41. the condition of if/while/until is a command: a cd or a shell function
#     there moves the shell. From a temp tree into a dirty clone (c27's), and
#     from a clean clone into one whose copy of the path is dirty (c23's).
check c38 ASK "$tree" "if cd $work/c27; then git reset --hard; fi"
check c39 ASK "$work/c34b" "if cd $work/c23-other; then git checkout -- src/pkg/ct/compare.py; fi"
check c40 ASK "$tree" "while cd $work/c27; do git reset --hard; break; done"
check c41 ASK "$tree" "if zz_shell_function_or_alias $work/c27; then git reset --hard; fi"
# 42. zsh precommand modifiers run the next word, functions included.
check c42  ASK "$tree" "nocorrect zz_shell_function_or_alias $work/c27; git reset --hard"
#     and one that hides a cd: from a clean clone into a dirty one.
check c42b ASK "$work/c34b" "noglob cd $work/c23-other; git checkout -- src/pkg/ct/compare.py"
# 43-44. forms the parser counts and a naive raw count would not, used to balance
#     a hidden destructive command: a continued line, a quoted subcommand.
r=$work/c43; mkrepo "$r"; dirty "$r" src/pkg/server/app.py
check c43 ASK "$r" "git checkout \\${NL}  -- src/pkg/ct/compare.py${NL}bash -c \"cd \$PWD && git checkout -- src/pkg/server/app.py\""
check c44 ASK "$r" "git checkout -- src/pkg/ct/compare.py; git \"checkout\" -- src/pkg/ct/compare.py${NL}bash <<'EOF'${NL}git checkout -- src/pkg/server/app.py${NL}EOF"
# 45. GIT_DIR set without a NAME=value word.
check c45 ASK "$work/c34b" "read -r GIT_DIR GIT_WORK_TREE <<< '$work/c23-other/.git $work/c23-other'; export GIT_DIR GIT_WORK_TREE; git checkout -- src/pkg/ct/compare.py"
# 46. activating a virtualenv first is not a directory change.
r=$work/c46; mkrepo "$r"; mkdir -p "$r/.venv/bin"; printf ':\n' > "$r/.venv/bin/activate"
check c46 SILENT "$r" "source .venv/bin/activate && sed -i '' 's/a/b/' src/pkg/ct/compare.py && uv run pytest -q; git checkout -- src/pkg/ct/compare.py"
# 47. export/set before a restore in a temp tree keep the exemption (the tree's
#     opening.py is dirty, so only the exemption clears it).
check c47 SILENT "$tree" "export PYTHONPATH=src; set -e; git checkout -- src/pkg/service/opening.py"

# 48. a backslash-newline inside a word is removed by the shell, not turned
#     into a space: it must not balance the count against a hidden command.
r=$work/c48; mkrepo "$r"; dirty "$r" src/pkg/server/app.py
check c48 ASK "$r" "git chec\\${NL}kout -- src/pkg/ct/compare.py; env git checkout -- src/pkg/server/app.py"
# 49. zsh's cdpath array redirects a relative cd like CDPATH.
check c49 ASK "$work/c31" "cdpath+=$work/c31-cdp; cd sub && git checkout -- :/README.md"
# 50. an activate script is followed for the directory but not trusted for the
#     disposable exemption: from a temp tree, a reset after sourcing one asks.
mkdir -p "$tree/env/bin"; printf 'cd %s\n' "$work/c27" > "$tree/env/bin/activate"
check c50 ASK "$tree" "source env/bin/activate; git reset --hard"

echo "git-state.sh                 PASS=$p FAIL=$f"
[[ $f -eq 0 ]]
