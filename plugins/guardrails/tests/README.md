# guard-destructive tests

Behavior tests for `../hooks/guard-destructive.sh`. Run them after **any** change
to the hook to confirm no regressions.

```sh
bash tests/run.sh                       # all suites
bash tests/run.sh cases/03-mktemp.txt   # one suite
```

The runner exits non-zero if any case fails (usable in pre-commit / CI). It works
on both macOS (bash 3.2 / BSD awk) and Linux (bash 4+ / mawk|gawk).

## What it does

For each case the runner builds the JSON a `PreToolUse` hook receives
(`{tool_input:{command}, cwd}`), pipes it to the hook, and classifies the result:

| Verdict | How the hook signalled it |
|---------|---------------------------|
| `BLOCK`  | exit code 2 (catastrophic hard block) |
| `ASK`    | `permissionDecision: "ask"` on stdout (confirmation) |
| `SILENT` | exit 0 with no output (allowed, no prompt) |

`cwd` defaults to this `tests/` directory: a deep, non-temp path, so the
project-root scope logic is exercised for real (relative operands resolve under
it). Temp paths (`/tmp/...`) and `$GUARD_ALLOWED_EXTRA` roots are tested via the
per-case EXTRA column. The `cases/*.txt` suites create and delete nothing: for
those rules the hook only analyses the command string. `git-state.sh` is the
exception, it builds real repositories (see below) and removes them on exit.

## Case format

One case per line in `cases/*.txt`:

```
EXPECTED ::: EXTRA ::: COMMAND
```

- `EXPECTED` — `SILENT` | `ASK` | `BLOCK`
- `EXTRA` — value for `$GUARD_ALLOWED_EXTRA`, or `-` for none
- `COMMAND` — the Bash command; use `<NL>` for an embedded newline (heredocs, multi-line)

Lines starting with `#` and blank lines are ignored.

## Suites

| File | Covers |
|------|--------|
| `01-scope.txt` | scope-aware rm/rmdir (in-workspace silent, outside prompts), catastrophic hard-blocks, the always-prompt set (git/dd/shred) |
| `02-command-vs-data.txt` | the normalized command view: a destructive pattern merely *mentioned* (heredoc, commit message, echo/grep arg, comment) stays inert, while interpreter-wrapped commands (ssh / sh -c / su / eval) are still caught |
| `03-mktemp.txt` | a variable assigned from a bare `mktemp` in the same command counts as temp (the create-workspace / clean-up idiom), with the conservative guards |
| `04-mktemp-adversarial.txt` | attacks on the temp-var path: loop/read rebinding, `..` traversal out of a temp dir, lookalikes — must not pass silently |
| `05-static-vars.txt` | a variable assigned a static literal path in the same command resolves to that path and runs the normal scope check |
| `06-docker-rm-flag.txt` | `docker run --rm` is the container flag, not the `rm` command: the operand scan anchors on a real `rm`/`rmdir` word |
| `07-chained-rm.txt` | every `rm`/`rmdir` on the line is checked, not just the first: a chained command whose *later* deletion leaves the workspace still prompts |
| `08-special-vars.txt` | integer-only special vars (`$$`, `$!`, `$PPID`, `$BASHPID`, `$RANDOM`) expand to a bare number, so they cannot move an in-scope path out of scope |
| `09-nested-interpreters.txt` | fixpoint normalization: a destructive command inside an inner interpreter quote wrapped by an outer one (`ssh '... bash -lc "rm ..."'`) is still detected |
| `10-glob-and-redir.txt` | a glob whose literal directory prefix sits under an allowed root is confined there; redirections are not mistaken for `rm` operands |
| `11-rm-then-more.txt` | an `rm` inside the workspace clears the rm rule only: `dd`, `shred`, `git reset --hard`, an `rmdir` outside the workspace after it on the same line still prompt |
| `12-comment-word.txt` | a `#` opens a comment only where a word starts: after `{` (`a{#`, `${#x}`), after an escaped space or separator, after a line continuation inside a word, right after a closing quote (`"$flake"#pkg`), inside `${ }` and inside `[[ ]]`, the rest of the line is still a command; a quoted `#` is data; real comments stay comments |
| `git-state.sh` | the git working-tree rule, decided on **real repo state**: builds git repos in a known state (clean, dirty, staged-only, assume-unchanged, agent worktree, temp copy, a branch named like a dirty directory, an untracked file the source tree has) and runs the hook inside them. From `c51` on: the forms the rule reads since 1.9.0 (`git checkout <path>` without `--`, options before the verb's flag, `git -C <dir>`, `-C $VAR`, `switch --discard-changes`), and the residue check. Run by `run.sh` with the full suite, not when you name a cases file |

Keep this table complete when adding a case file. It went six suites out of date once,
which is how a reader concludes the hook covers less than it does.

## The git working-tree rule: fixtures and mutations

`git checkout -- <paths>` and `git restore` are silent only when the hook can
show that nothing uncommitted is lost, so their cases need a repo, not a string.
`git-state.sh` creates its main-clone fixtures under this `tests/` dir (in a
`.git-state.*` dir removed on exit, gitignored) and **not** under `/tmp`: a temp
dir is a disposable tree for the rule, and a main clone there would turn every
`ASK` case into a silent pass for the wrong reason. The run refuses to start if
`tests/` itself sits in such a location. The fixtures do not read the git
configuration of whoever runs them (`GIT_CONFIG_GLOBAL=/dev/null`,
`GIT_CONFIG_NOSYSTEM=1`): a global `commit.gpgsign`, `merge.ff=only` or
excludes file would decide the cases instead of the hook.

`mutations.sh` proves the cases can say no. Each mutation removes one guard from
a copy of the hook and asserts that **exactly** the cases written for it go red
and every other case still passes; a mutation whose target is not found exactly
once is reported as a failure, not as a survivor, and so is a mutant that
crashes (a case that comes back `ERR` has not been turned red by the missing
guard). It has two kinds of mutation:
`mutate`, against `git-state.sh`, for the git rule, and since 1.9.0
`mutate_cases`, against `cases/*.txt`, for two of the rules that read the
command alone: the rm rule that used to end the hook, and where a comment
opens. The other text rules (rsync, docker, shred/dd/mkfs, the scope logic of
rm) have cases and no mutations yet. It is slow, so it is not run by the
pre-commit: run it after touching the hook, and before a release. CI runs it
every time.

```sh
bash tests/mutations.sh                   # four mutants at a time
MUTATION_JOBS=8 bash tests/mutations.sh   # or as many as the machine has cores
```

Each mutant is one full run of a suite, and the runs are independent (each
builds its own fixtures), so they go in parallel; the verdicts are printed at
the end, in the order they are written. How long it takes is the output of
`time bash tests/mutations.sh` on the machine at hand, not a number kept here:
the last one written in this file was "about half a minute", and it was three
times that before anyone compared.

A mutation that comes back with an unexpected survivor is information about the
hook as often as about the cases. Writing the 1.9.0 mutations found lines of
the hook that no case could reach (a check already implied by another one), and
cases that passed beside the guard they were written for; the lines went, the
cases were rewritten.

The hook must parse under bash 3.2, the stock macOS shell: a syntax error there
exits 2, which Claude Code reads as a block on **every** Bash command. Where
Docker is available, both benches run in the official image:

```sh
docker run --rm -v "$PWD":/w bash:3.2 sh -c \
  'apk add -q git jq && cd /w && bash tests/run.sh && bash tests/mutations.sh'
```

## Overrides (development)

- `GUARD_HOOK=/path/to/hook.sh` — test a candidate hook instead of the shipped one
- `GUARD_TEST_CWD=/deep/dir` — use a different session cwd / project root

## Adding cases

When you change the hook, add cases that pin the new behavior **and** its failure
modes. For a guardrail the dangerous direction is a false *negative* (something
destructive that runs silently), so favour adversarial cases that should be
`ASK`/`BLOCK` and assert they are.
