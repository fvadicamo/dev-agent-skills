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
# And the user's own git config would decide the fixtures: commit.gpgsign with
# no usable key, a global hooksPath, merge.ff=only, a global excludes file each
# turn cases red for a reason that is not the hook.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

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
  # (a here-string, not `printf ... | grep -q`: under pipefail, grep leaving at
  # the first match can make printf die of SIGPIPE, and a right ASK reads as ERR)
  elif grep -qE '"permissionDecision":[[:space:]]*"ask"' <<<"$out"; then got=ASK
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

# ============ 1.9.0: the rule reads the parsed commands, not a text pattern ============
# Up to 1.8.0 it fired only on `git <verb>` with `checkout --`, `reset --hard`,
# `clean -f` right after it. Most of the forms from here on were silent; five
# cases go the other way, forms that asked without need (c60l, c60s6, c66,
# c69a, c69c2); the rest pin, on the new code, verdicts 1.8.0 already gave.

# 51-52. `git checkout <path>` without `--` discards like the form with it.
r=$work/c51; mkrepo "$r"
check c51a SILENT "$r" "git checkout ."
check c51b SILENT "$r" "git checkout src/pkg/ct/compare.py"
dirty "$r" README.md
check c51c ASK    "$r" "git checkout ."
check c51d ASK    "$r" "git checkout README.md"
#     a clean path next to a dirty one is still clean
check c51e SILENT "$r" "sed -i '' 's/a/b/' src/pkg/ct/compare.py && pytest -q; git checkout src/pkg/ct/compare.py"
#     a tracked file deleted and not committed exists only in the index: restoring
#     it discards the deletion
r=$work/c52; mkrepo "$r"; rm "$r/src/pkg/ct/compare.py"
check c52 ASK "$r" "git checkout src/pkg/ct/compare.py"

# 53. a branch switch is not a restore, whatever the tree looks like: git keeps
#     the local changes or refuses. c51's repo has a dirty README.
r=$work/c51; g -C "$r" branch feat
check c53a SILENT "$r" "git checkout feat"
check c53b SILENT "$r" "git checkout -q main 2>/dev/null"
check c53c SILENT "$r" "git checkout -b topic"
check c53d SILENT "$r" "git checkout -qb topic origin/main"
check c53e SILENT "$r" "git checkout -"
check c53f SILENT "$r" "git checkout --detach HEAD"
check c53g SILENT "$r" "git fetch -q origin && git checkout main && git pull -q"
check c53h SILENT "$r" "git checkout no-such-branch-or-path"
#     the word after -b is the name of the new branch, not a path: src has a dirty file
dirty "$r" src/pkg/server/app.py
check c53j SILENT "$r" "git checkout -b src"
check c53k SILENT "$r" "git checkout -qb src"
check c53l SILENT "$r" "git checkout -bsrc"
#     with a new branch or --detach the word left is a start point, never a
#     path, so a variable there does not ask (the tree is dirty; the same word
#     alone does, c56a)
check c53m SILENT "$r" "git checkout -b x \"\$BASE\""
check c53n SILENT "$r" "git checkout --detach \"\$SHA\""
check c53o SILENT "$r" "git checkout -qd \"\$SHA\""
check c53p SILENT "$r" "git checkout --orphan new \"\$BASE\""
#     a commit message that mentions a reset, next to a branch switch, is a mention
check c53i SILENT "$r" "git checkout feat && git commit -qm 'why git reset --hard asked'"
# 54. one word that is BOTH a branch and a dirty directory: git switches branch.
r=$work/c54; mkrepo "$r"; g -C "$r" branch src; dirty "$r" src/pkg/ct/compare.py
check c54 SILENT "$r" "git checkout src"
# 55. two words: the first is the tree, the rest are paths.
check c55a ASK    "$r" "git checkout HEAD src/pkg/ct/compare.py"
check c55b SILENT "$r" "git checkout HEAD src/pkg/server/app.py"
# 56. a word the hook cannot read may be a path: it asks only while the tree
#     has something uncommitted (c54's has, c56's has not).
check c56a ASK    "$r" "git checkout \$TARGET"
r=$work/c56; mkrepo "$r"
check c56b SILENT "$r" "git checkout \$TARGET"
# 57. a directory the hook cannot name. A word that can only be a path asks; so
#     does one that is a path in the last directory the hook followed (here the
#     session cwd), and so do two words, which are never a branch switch. A
#     branch name stays silent.
check c57a ASK    "$r" "cd \"\$SOMEWHERE\" && git checkout ."
check c57a2 ASK   "$r" "cd \"\$SOMEWHERE\" && git checkout ./elsewhere.txt"
check c57a3 ASK   "$r" "cd \"\$SOMEWHERE\" && git checkout ../elsewhere.txt"
check c57a4 ASK   "$r" "cd \"\$SOMEWHERE\" && git checkout /srv/elsewhere.txt"
check c57b SILENT "$r" "cd \"\$SOMEWHERE\" && git checkout main"
check c57c ASK    "$work/c54" "cd \"\$SOMEWHERE\" && git checkout src/pkg/ct/compare.py"
check c57e ASK    "$work/c54" "true && cd src && git checkout pkg/ct/compare.py"
check c57f ASK    "$r" "cd \"\$SOMEWHERE\" && git checkout HEAD README.md"
#     a GIT_* word makes the repo unknown, not the command harmless
check c57g ASK    "$work/c54" "GIT_PAGER=cat git checkout src/pkg/ct/compare.py"
#     RESIDUAL, pinned on purpose: a word that is a path only where the shell
#     really went, and nothing the hook can see says so (see the hook header).
check c57d SILENT "$work/c54" "cd \"\$SOMEWHERE\" && git checkout docs/guide.md"

# 58-59. options before the `--`, and a tree before it.
r=$work/c58; mkrepo "$r"; dirty "$r" README.md
check c58a ASK    "$r" "git checkout -q -- README.md"
check c58b SILENT "$r" "git checkout -q -- src/pkg/ct/compare.py"
check c58c ASK    "$r" "git checkout HEAD -- README.md"
check c58d SILENT "$r" "git checkout HEAD -- src/pkg/ct/compare.py"
check c58e SILENT "$r" "git checkout \$SHA -- src/pkg/ct/compare.py"
#     nothing after the `--`: nothing to restore
check c58f SILENT "$r" "git checkout --"
check c58g SILENT "$r" "git checkout main --"
#     an option the rule does not analyse
check c58h ASK    "$r" "git checkout -p"
check c58i ASK    "$r" "git checkout -m main"
check c58j ASK    "$r" "git restore -p src/pkg/ct/compare.py"
check c58k ASK    "$r" "git checkout --recurse-submodules -- src/pkg/ct/compare.py"
# 59. with a tree, git overwrites an UNTRACKED file too, and git diff does not
#     know about untracked files. old.txt, a file d and a file p/q were
#     committed, then removed in a second commit; now an untracked old.txt sits
#     there, an untracked DIRECTORY d (where HEAD~1 has a file) and an untracked
#     FILE p (where HEAD~1 has a directory).
r=$work/c59; mkrepo "$r"; mkdir -p "$r/p/s"; printf 'v1\n' > "$r/old.txt"; printf 'v1\n' > "$r/d"; printf 'v1\n' > "$r/p/q"; printf 'v1\n' > "$r/p/s/t"
g -C "$r" add old.txt d p; g -C "$r" commit -qm add
g -C "$r" rm -qr old.txt d p; g -C "$r" commit -qm drop
printf 'PRECIOUS\n' > "$r/old.txt"; mkdir "$r/d"; printf 'PRECIOUS\n' > "$r/d/work.txt"; printf 'PRECIOUS\n' > "$r/p"
check c59a ASK    "$r" "git checkout HEAD~1 -- old.txt"
check c59b ASK    "$r" "git restore -s HEAD~1 old.txt"
check c59c ASK    "$r" "git restore --source=HEAD~1 -- ."
check c59d ASK    "$r" "git checkout HEAD~1 old.txt"
#     HEAD does not have old.txt: nothing of it is overwritten
check c59e SILENT "$r" "git checkout HEAD -- ."
#     a tree the hook cannot read, and an untracked file under the paths
check c59f ASK    "$r" "git checkout \$SHA -- ."
check c59f2 ASK   "$r" "git checkout - -- old.txt"
check c59f3 ASK   "$r" "git checkout HEAD~1...HEAD~1 -- old.txt"
#     after a tree every word is a pathspec, also one that matches nothing tracked
check c59g ASK    "$r" "git checkout HEAD~1 'ol*.txt'"
check c59g2 ASK   "$r" "git checkout HEAD~1 \"\$F\""
check c59g3 ASK   "$r" "git checkout - old.txt"
check c59g4 ASK   "$r" "git checkout \$SHA old.txt"
#     the tree has a FILE where an untracked directory sits: git removes the directory
check c59h ASK    "$r" "git checkout HEAD~1 -- d"
#     the tree has a DIRECTORY where an untracked file sits: git removes the file
check c59i ASK    "$r" "git checkout HEAD~1 -- p/q"
#     the same two levels up, with an absolute path, and with the file itself
#     as the path
check c59i2 ASK   "$r" "git checkout HEAD~1 -- p/s/t"
check c59i3 ASK   "$r" "git checkout HEAD~1 -- $r/p/q"
check c59k ASK    "$r" "git checkout HEAD~1 -- p"
#     none of this for a path the tree has and nothing untracked is at
check c59j SILENT "$r" "git checkout HEAD~1 -- src/pkg/ct/compare.py"

# 60. the verbs that always ask, with the option anywhere. Clean repos: only the
#     verb rule can make them ask.
r=$work/c60; mkrepo "$r"; g -C "$r" branch feat
check c60a ASK "$r" "git reset -q --hard"
check c60b ASK "$r" "git clean --force"
check c60c ASK "$r" "git clean -q -fd"
check c60d ASK "$r" "git checkout -f feat"
check c60e ASK "$r" "git checkout -qf"
check c60d2 ASK "$r" "git checkout --force feat"
check c60g2 ASK "$r" "git switch --force feat"
check c60f ASK "$r" "git switch --discard-changes feat"
check c60g ASK "$r" "git switch -f feat"
#     and the ones that discard nothing
check c60h SILENT "$r" "git switch feat"
check c60i SILENT "$r" "git switch -c fix-f"
check c60j SILENT "$r" "git reset -q --soft HEAD"
check c60k SILENT "$r" "git clean -n -d"
check c60l SILENT "$r" "git clean -nd"
#     quotes and a line continuation do not hide the verb from the parser
check c60m ASK "$r" "git \"reset\" --hard"
check c60n ASK "$r" "git reset \\${NL}  --hard"
check c60o ASK "$r" "git \\${NL}  reset --hard"
#     options the way git reads them: a prefix of a long one, and in a cluster
#     the letters up to the one that takes a value
check c60p ASK "$r" "git reset --har"
check c60p2 ASK "$r" "git reset --keep HEAD"
check c60p3 ASK "$r" "git reset --merge"
check c60p4 ASK "$r" "git reset --h"
check c60q ASK "$r" "git clean --forc"
check c60r ASK "$r" "git switch --disc feat"
check c60s ASK "$r" "git clean -fdx -enode_modules"
check c60s2 ASK "$r" "git clean -f -e -n"
check c60s3 ASK "$r" "git clean -fd --exclude -n"
check c60s4 ASK "$r" "git clean -nfd --no-dry-run"
check c60s5 ASK "$r" "git clean -fd -- -n"
check c60s6 SILENT "$r" "git clean -fd -e node_modules -n"
check c60s7 SILENT "$r" "git clean --dry-run -fd"
check c60s8 ASK "$r" "git clean --exclude=x -fd"
check c60t SILENT "$r" "git switch -cfix"
#     an option word the hook cannot read may be the one that matters
check c60u ASK "$r" "git clean -fd\$X"
check c60u2 ASK "$r" "git reset --hard\$X"
check c60u3 SILENT "$r" "git reset -q --soft \$BASE"
#     and a command with such a word counts as a git command the hook has not read
check c60u4 ASK "$r" "git clean \$X; git checkout -- README.md"

# 61-63. global options. -C is followed: the state is read where git will run.
r=$work/c61; mkrepo "$r"; o=$work/c61-other; mkrepo "$o"; dirty "$o" README.md
check c61a ASK    "$r" "git -C $o checkout -- ."
check c61b ASK    "$r" "git -C ../c61-other checkout README.md"
check c61c SILENT "$o" "git -C $r checkout -- ."
check c61d SILENT "$o" "git -C ../c61 checkout -q -- README.md"
check c61e ASK    "$o" "git --no-pager checkout -- ."
check c61e2 SILENT "$r" "git --no-pager checkout -- README.md"
check c61f ASK    "$r" "git -C $tmpw/missing checkout -- README.md"
check c61f2 ASK   "$r" "cd \"\$SOMEWHERE\"; git -C ../c61 checkout -- README.md"
#     -C into a temp tree is disposable, out of one is not
check c61g SILENT "$r" "git -C $tree reset -q --hard"
check c61h ASK    "$tree" "git -C $o reset -q --hard"
#     an absolute -C does not depend on a cd the parser lost
check c61i SILENT "$o" "(cd /; true); git -C $r checkout -- README.md"
# 62. a global option the hook does not follow: the command asks. (-c can change
#     how git reads anything; --git-dir and --work-tree point it at another repo.)
check c62a ASK "$r" "git -c core.quotepath=off checkout -- README.md"
check c62b ASK "$r" "git --git-dir=$o/.git --work-tree=$o checkout -- README.md"
check c62a2 ASK "$r" "git -c core.quotepath=off \"checkout\" -- README.md"
check c62b2 ASK "$r" "git -c advice.detachedHead=false checkout HEAD README.md"
check c62b3 SILENT "$r" "git -c advice.detachedHead=false checkout main"
#     GIT_DIR stays set after an absolute cd, and before an absolute -C
check c62c ASK "$r" "export GIT_DIR=$o/.git GIT_WORK_TREE=$o; cd $r; git checkout -- README.md"
check c62d ASK "$r" "export GIT_DIR=$o/.git GIT_WORK_TREE=$o; git -C $r checkout -- README.md"
#     and it also redirects a checkout of words: README.md is clean here, dirty there
check c62c2 ASK "$r" "export GIT_DIR=$o/.git GIT_WORK_TREE=$o; git checkout README.md"
# 63. -C with a variable assigned a literal on the same line, before, on its own.
check c63a SILENT "$o" "B=$r; git -C \$B checkout -- README.md && git -C \"\$B\" status --short"
check c63b ASK    "$r" "B=$o; git -C \"\$B\" checkout -- README.md"
check c63c SILENT "$o" "B=$work; git -C \$B/c61 checkout -- README.md"
#     not when the assignment is a prefix of the command, conditional, repeated,
#     in a subshell or a compound, or missing
#     (as a prefix it does not apply to the expansion of $B on the same command:
#     git gets -C "" and runs here, in a dirty clone, not in the temp tree)
check c63d ASK "$o" "B=$tree git -C \"\$B\" reset -q --hard"
check c63e ASK "$o" "false && B=$r; git -C \$B checkout -- README.md"
check c63f ASK "$o" "B=$r; read -r B <<< $o; git -C \$B checkout -- README.md"
check c63g ASK "$o" "(true; B=$r); git -C \$B checkout -- README.md"
check c63h ASK "$o" "B=$r; if true; then git -C \$B checkout -- README.md; fi"
check c63i ASK "$r" "git -C \$B checkout -- README.md"
#     nor when the word is more than the variable and a path under it
check c63j ASK "$o" "B=$work/c6; git -C \$B\"1\" checkout -- README.md"

# 64-66. the residue: what the parser did not analyse as a git command.
#     a redirection inside the analysed command must not make room for a hidden one
r=$work/c64; mkrepo "$r"; dirty "$r" src/pkg/server/app.py
check c64a ASK "$r" "git checkout >/dev/null -- src/pkg/ct/compare.py; bash -c 'git checkout -- src/pkg/server/app.py'"
check c64b ASK "$r" "git checkout 2>&1 -- src/pkg/ct/compare.py; bash -c 'git checkout -- src/pkg/server/app.py'"
#     the hidden command written with quotes, or across a line continuation
check c65a ASK "$r" "git checkout -- src/pkg/ct/compare.py; env git \"checkout\" -- src/pkg/server/app.py"
check c65b ASK "$r" "git checkout -- src/pkg/ct/compare.py; env git checkout \\${NL}  -- src/pkg/server/app.py"
#     the wider forms are searched there too
check c65c ASK "$r" "git checkout -- src/pkg/ct/compare.py; bash -c 'git checkout .'"
check c65d ASK "$r" "git checkout -- src/pkg/ct/compare.py; bash -c 'git -C $r reset -q --hard'"
check c65e ASK "$r" "git checkout -- src/pkg/ct/compare.py; xargs git switch --discard-changes < branches"
#     each form of the text pattern, alone in the argument of an interpreter
check c65f ASK "$r" "bash -c 'git restore README.md'"
check c65g ASK "$r" "ssh host 'git clean -fd'"
check c65h ASK "$r" "bash -c 'git reset --keep HEAD~1'"
check c65h2 ASK "$r" "bash -c 'git reset --merge'"
check c65i ASK "$r" "bash -c 'git checkout -f'"
check c65j ASK "$r" "bash -c 'git switch -f main'"
check c65k ASK "$r" "bash -c 'git clean -q -fd'"
check c65l ASK "$r" "bash -c 'git checkout -q -- .'"
check c65m ASK "$r" "bash -c 'git switch -q -f main'"
check c65n ASK "$r" "bash -c 'git -C \${D} reset --hard'"
#     a terminator glued to the last word of the form
check c65o ASK "$r" "bash -c 'git checkout .; true'"
check c65p ASK "$r" "ssh host 'git switch -f; ls'"
# 66. a comment at the end of an analysed command is part of nothing that runs
#     (c67: an assignment in front of git still asks, whatever the state)
check c66 SILENT "$r" "git checkout -- src/pkg/ct/compare.py # instead of git reset --hard"
#     on a line of its own it is text no command owns, and a mention there asks
check c66b ASK   "$r" "git checkout -- src/pkg/ct/compare.py${NL}# instead of git reset --hard"
check c67 ASK    "$r" "PAGER=cat git checkout -- src/pkg/ct/compare.py"

# 68. a backtick word is not one the parser can read, with or without a text form
#     on the line. (c64's README is clean, its app.py dirty.)
check c68a ASK "$r" "git checkout README.md \`echo src/pkg/server/app.py\`"
check c68b ASK "$r" "git switch \`git checkout -- src/pkg/server/app.py; echo main\`"

# 69. another git command on the line matters only when it runs BEFORE and is
#     outside the closed list of read-only ones (c69f: `git branch -f` changes
#     no file and still counts). All on a clean path of c64.
c=src/pkg/ct/compare.py
check c69a SILENT "$r" "git checkout -- $c && git pull -q && git commit -qm x"
check c69b SILENT "$r" "git fetch -q origin && git checkout HEAD -- $c"
check c69c SILENT "$r" "git switch -q -c topic && git checkout HEAD -- $c"
check c69c2 SILENT "$r" "git checkout -q main && git checkout -- $c"
check c69d ASK    "$r" "git reset -q --soft HEAD~1 && git checkout -- $c"
check c69e ASK    "$r" "git -c a.b=c reset -q --soft HEAD~1; git checkout -- $c"
check c69f ASK    "$r" "git branch -f x; git checkout -- $c"
#     in a pipe, after `&` and in a loop, the order on the line is not the order of execution
check c69g ASK    "$r" "git checkout -- $c | git stash pop"
check c69h ASK    "$r" "git checkout -- $c & git stash pop"
check c69i ASK    "$r" "for i in 1 2; do git checkout -- $c; git stash pop; done"

# 70. PINNED COST: during a merge conflict the file is unmerged, git diff reports
#     it, and `checkout --theirs` asks. A hand-made partial resolution would be
#     lost with it; the untouched conflict markers would not, and the hook does
#     not tell the two apart.
r=$work/c70; mkrepo "$r"; g -C "$r" checkout -q -b other; printf 'theirs\n' > "$r/README.md"; g -C "$r" commit -qam theirs
g -C "$r" checkout -q main; printf 'ours\n' > "$r/README.md"; g -C "$r" commit -qam ours; g -C "$r" merge -q other >/dev/null 2>&1
check c70 ASK "$r" "git checkout --theirs README.md && git add README.md"

# 71. a fetch or a branch switch earlier on the line moves what the name of the
#     tree points at. In c59 an untracked old.txt sits where HEAD has nothing
#     (c59e is silent): after one of those commands the hook cannot say so.
r=$work/c59
check c71a ASK "$r" "git fetch -q origin && git checkout HEAD -- ."
check c71b ASK "$r" "git switch -q -c topic && git restore -s HEAD old.txt"
check c71c ASK "$r" "git checkout -q main && git checkout HEAD -- old.txt"
check c71d ASK "$r" "for i in 1 2; do git checkout HEAD -- .; git fetch -q; done"
# 72. the parser opens a comment where transform does: not inside \${ } nor
#     inside [[ ]]. c58's README is dirty, and the checkout after the # runs.
r=$work/c58
check c72a ASK "$r" "b=\${l%% #*}; git checkout README.md"
check c72b ASK "$r" "[[ \$l =~ ^(#|\$) ]] && git checkout README.md"

echo "git-state.sh                 PASS=$p FAIL=$f"
[[ $f -eq 0 ]]
