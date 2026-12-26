# dev-agent-skills

Agent skills and hooks for development workflows - Git, GitHub, skill authoring, safety guardrails, public-repo privacy, and decision records.

These skills are designed for [Claude Code](https://claude.com/claude-code), the CLI tool by Anthropic.

## Why these skills?

Claude Code already knows how to commit, create PRs, and review code. But without structured guidance it tends to:

- Use inconsistent commit formats across a session
- Skip target branch confirmation and create PRs against the wrong branch
- Not search for task documentation or validate task completion before opening a PR
- Suggest labels that don't exist in the project
- Process review comments in random order instead of by severity
- Use the wrong GitHub API syntax for replying to threads (`-f` instead of `--input -`)
- Generate verbose merge messages that clutter the git log
- Merge without verifying all review comments have been addressed

These skills add structured workflows that prevent these issues. They don't replace Claude's capabilities - they guide them through the right sequence of steps.

There are no official Anthropic skills for Git/GitHub workflows. This plugin fills that gap.

## Quick install

```bash
# Add marketplace
/plugin marketplace add fvadicamo/dev-agent-skills

# Install plugins
/plugin install github-workflow@dev-agent-skills
/plugin install skill-authoring@dev-agent-skills
/plugin install guardrails@dev-agent-skills
/plugin install privacy-guard@dev-agent-skills
/plugin install decision-records@dev-agent-skills
```

## How skills work

Skills are **model-invoked** - Claude automatically activates them based on your request:

- "Create a commit" -> activates `git-commit`
- "Open a PR" -> activates `github-pr-creation`
- "Merge the PR" -> activates `github-pr-merge`
- "Address review comments" -> activates `github-pr-review`
- "Help me create a skill" -> activates `creating-skills`
- "Set up the privacy guard on this public repo" -> activates `privacy-guard`
- "Record this decision" / "check our ADRs" -> activates `decision-records`

## Plugin: github-workflow

Skills for Git and GitHub workflows following [Conventional Commits](https://www.conventionalcommits.org/).

### git-commit

Creates commits following Conventional Commits format with type/scope/subject.

**What it adds over Claude's default behavior:**

| Without this skill | With this skill |
|--------------------|-----------------|
| Inconsistent commit format across a session | Enforces CC format with required scope, max 50 chars, imperative tense |
| Ignores existing commit style in the project | Dynamic context injection loads recent commits so Claude matches the style |
| Sometimes uses generic messages ("update code") | Strict rules against vague messages |
| No HEREDOC for multi-line commits | Provides HEREDOC pattern for clean multi-line messages |

Additional features:
- Checks CLAUDE.md for project-specific commit conventions
- Extra commit type `security` beyond standard CC

### github-pr-creation

Creates Pull Requests with automated validation, task tracking, and label suggestions.

**What it adds over Claude's default behavior:**

| Without this skill | With this skill |
|--------------------|-----------------|
| Often skips target branch confirmation | Always asks user to confirm base branch |
| Doesn't search for task documentation | Searches Kiro, Cursor, Trae, GitHub Issues, and generic paths for task specs |
| No task completion validation | Maps commits to tasks and reports missing sub-tasks before creating PR |
| Suggests labels that may not exist in the project | Checks `gh label list` first, matches available labels, suggests creating missing ones |
| Generic PR body | 7 type-specific templates (feature, release, bugfix, hotfix, refactoring, docs, CI/CD) |
| May skip tests | Tests must pass before PR creation |

### github-pr-merge

Merges Pull Requests after validating a pre-merge checklist.

**What it adds over Claude's default behavior:**

| Without this skill | With this skill |
|--------------------|-----------------|
| May merge without checking review comments | Detects unreplied comments via jq query, stops merge and redirects to review skill |
| Inconsistent merge strategy | Always merge commit (`--merge`), never squash/rebase |
| Verbose or empty merge messages | Concise format: 3-5 bullets + reviews/tests/refs (~10 lines max) |
| May skip CI/lint checks | Full pre-merge checklist (tests, lint, CI, comments) with summary shown to user |
| Forgets branch cleanup | Auto-deletes remote branch, switches to develop and pulls |

### github-pr-review

Handles PR review comments and feedback resolution.

**What it adds over Claude's default behavior:**

| Without this skill | With this skill |
|--------------------|-----------------|
| Processes comments in random order | Classifies by severity (CRITICAL > HIGH > MEDIUM > LOW) and processes in order |
| No severity detection | Detects Gemini badges, Cursor HTML comments, and keyword-based severity |
| One commit per fix regardless of impact | Batch strategy: separate commits for functional fixes, single batch for cosmetic |
| May use `-f in_reply_to=...` (broken) | Uses correct `--input -` JSON syntax for thread replies |
| Generic or no replies to threads | Standard templates: Fixed, Won't fix, By design, Deferred, Acknowledged |
| Triggers bot review loops on every push | Strategies to avoid loops: batch pushes, draft PR, skip keywords |
| Forgets to submit formal review | Prompts `gh pr review` with appropriate flag (approve/request-changes/comment) |

## Plugin: skill-authoring

### creating-skills

Guide for creating Claude Code skills following Anthropic's official best practices.

**What it adds over Claude's default behavior:**

Claude knows the basics of skill creation, but this skill provides a comprehensive, up-to-date reference covering features that Claude may not know about or consistently apply.

- Complete frontmatter reference (all 10 fields including `allowed-tools`, `context`, `agent`, `hooks`)
- Invocation control matrix (`disable-model-invocation`, `user-invocable`)
- Dynamic features: context injection (`` !`cmd` ``), string substitutions (`$ARGUMENTS`), subagent execution
- Degrees of freedom concept for matching specificity to task fragility
- Directory structure with `scripts/`, `references/`, and `assets/` resource types
- Description formula, naming conventions, progressive disclosure patterns

#### Comparison with the official skill-creator

This skill complements the official [skill-creator](https://github.com/anthropics/skills/tree/main/skills/skill-creator) from Anthropic. They serve different purposes and can be used together.

| Feature | This skill | Official skill-creator |
|---------|-----------|----------------------|
| Complete frontmatter reference (10 fields) | Yes | No (only 5 fields) |
| Invocation control matrix | Yes | No |
| Dynamic context injection (`` !`cmd` ``) | Yes, with examples | No |
| String substitutions (`$ARGUMENTS`, `$1`) | Yes | No |
| Subagent execution (`context: fork`) | Yes, with example | No |
| Discovery hierarchy | Yes | No |
| Context budget (2%, 16k fallback) | Yes | No |
| Skills/commands unification | Yes | No |
| Frontmatter validation rules | Yes | No |
| 6 feature-specific examples | Yes | No |
| Scaffolding script (`init_skill.py`) | No | Yes |
| Packaging script (`package_skill.py`) | No | Yes |
| Validation script (`quick_validate.py`) | No | Yes |
| Workflow patterns reference | No | Yes |
| Output patterns reference | No | Yes |

**In short**: this skill is a practical, up-to-date reference for all available features. The official skill is a conceptual guide with scaffolding/packaging tools. Install both for the most complete experience.

## Plugin: guardrails

Safety guardrails for running Claude Code with reduced supervision (for example under `--dangerously-skip-permissions`). It currently ships one `PreToolUse` hook; more checks may follow. Unlike the skills, the hook is not model-invoked: it runs automatically on every Bash tool call, before the command executes.

### guard-destructive

**What it adds over Claude's default behavior:**

| Without this hook | With this hook |
|-------------------|----------------|
| Catastrophic commands run if permissions allow | Hard-blocks `rm -rf /` (and `~`/`$HOME`), `rsync --delete`, `docker rm -v` / `docker volume rm` |
| `rm` runs without a second look | Prompts for confirmation and enumerates the resolved operands so you see what would be deleted |
| Temp-file cleanup triggers the same prompt | `rm` whose operands all sit strictly under a temp dir (`/tmp`, `/private/tmp`, `/var/tmp`, `/var/folders`) is exempted |
| Destructive commands hidden in `ssh '...'` slip through | Catches commands wrapped in `ssh '...'` / `sh -c "..."` |
| `git reset --hard`, `dd`, `mkfs`, `shred` run unguarded | Prompts for confirmation before each, also when a harmless `rm` of a temp file comes first on the same line |
| Every `git checkout --` / `git restore` prompts, even restoring a file the same command just mutated | Decided on repo state: silent when `git diff` and `git diff --cached` are clean on the literal paths in the directory the command really runs in, or when the repo git acts on is a disposable tree (a temp-dir copy, or an agent worktree under `.claude/worktrees/`). `reset --hard` / `clean -f` outside a disposable tree, and anything the hook cannot establish, still prompt |
| `git checkout .` discards like `git checkout -- .`, and only the second is noticed | The git rule reads the parsed command, not a pattern: `git checkout <path>` without `--` (the repo is asked whether a word is a branch or a path), an option before the flag that matters (`git reset -q --hard`), `git -C <dir> ...`, `checkout -f`, `switch --discard-changes`. A plain branch switch stays silent. A checkout or restore from a tree (`git checkout HEAD~1 -- f`) also asks when it would overwrite an untracked file, which `git diff` does not see. The rule knows `reset`, `clean`, `checkout`, `switch` and `restore` by name: a git alias for one of them is not read |

The hook is harness-only - it adds no token cost to the model context.

## Plugin: privacy-guard

For people who run private infrastructure (a home lab, a VPS fleet, client machines) and also publish open-source repos. The public repo is the boundary: hostnames, internal project names, local usernames, home paths and VPN addresses must not cross it, in files or anywhere else.

### privacy-guard

**What it adds over Claude's default behavior:**

| Without this skill | With this skill | Measured: with vs without |
|---|---|---|
| Claude keeps internal hostnames and paths out of the docs it writes by itself: one internal name got through in 22 runs | An explicit threat model of what is sensitive and what is fine to publish | Opus 6/6 vs 6/6, Haiku 16/16 vs 15/16 |
| A smaller model copies the host, the path or the address you mention in chat into the docs | The conversation is private, the repo is not: naming a host does not authorize committing it | Opus 3/3 vs 3/3, Haiku 16/16 vs 4/16. Where a denylist is already in the repo: Opus 3/3 vs 3/3, Haiku 8/8 vs 7/8 |
| A smaller model writes the hosts and projects you mention into the commit message and the PR description (never into the CHANGELOG or the branch name) | Commit messages, branch names, PR and issue bodies, CHANGELOG and release artifacts are in scope too | Opus 3/3 vs 3/3, Haiku 8/8 vs 0/8. Where a denylist is already in the repo: Opus 3/3 vs 3/3, Haiku 8/8 vs 6/8 |
| Asked for a gate, Claude writes one that blocks, but a different one each time: some scan whole files, so a file that already holds a token can no longer be edited, some give no line number | A pre-commit gate greps the lines a commit **adds** against a local denylist and blocks it, printing the matched lines with their real line numbers | All three properties: Opus 3/3 vs 0/3, Haiku 0/8 vs 0/8 (it never opened the skill). Blocks at all: every run, with and without |
| Claude does not commit the list of names as text, but a smaller model commits it as unsalted hashes, and anyone can check a guess against those | The denylist lives in gitignored `.local/`, so it stays private and the hook is a no-op for external contributors and CI | Opus 3/3 vs 3/3, Haiku 3/8 vs 0/8 (it opened the skill once in 8) |
| Asked whether copies of a script are current, a smaller model often cannot say which one is the reference | Each copy carries its version and provenance, and `check-sync.sh REPO...` compares it with the canonical one: behind, diverged, or missing | Opus 3/3 vs 3/3, Haiku 11/16 vs 1/16 (it did not open the skill or run `check-sync.sh`: it found the reference script in the plugin's directory) |

The numbers count the runs that behaved as the middle column says; [Evals](#evals) says how they were taken. On Opus the skill changes one thing, the shape of the gate. On Haiku it changes what reaches the docs, the commit messages and the PR descriptions, and it does that without being opened: the description Claude Code keeps in context is enough.

Setup is per-repo and scripted by the skill: copy `check_privacy.sh` into `scripts/`, fill `.local/privacy-denylist.txt` from the shipped placeholder template, add the gitleaks + denylist blocks to `.pre-commit-config.yaml`, then arm-check it with a throwaway file containing a known token. A repo that already sets `core.hooksPath` cannot run `pre-commit install`; the skill documents the variant that calls the script from the existing hook instead.

gitleaks, which covers generic secrets, comes only with the `pre-commit` framework. In the evals the framework was not installed: Opus took the other variant, and left gitleaks out of 5 of its 6 setups. If you use that variant, run gitleaks in CI.

Note the deliberate trade-offs: the guard is client-side and only protects commits made from a machine that has the denylist; it scans what a commit adds, so it stops new leaks and does not audit history; and it does not cover pastes into the GitHub web UI. That is what the behavioral rules are for.

## Plugin: decision-records

For a repo that already keeps decision records (ADRs) and has stopped trusting them: numbers that collide, an index that no longer matches the directory, a record that says it was superseded and does not say by what. The skill writes records, and mainly holds a collection to **its own** convention.

### decision-records

**What it adds over Claude's default behavior:**

| Without this skill | With this skill | Measured: with vs without |
|---|---|---|
| Claude already copies the shape of the records it finds | The filename scheme, section set and status form are read off the records already there, and reported before anything is written | Opus 3/3 vs 3/3, Haiku 8/8 vs 8/8 |
| Asked to record a decision, Claude writes the file and the index row at once | Propose first, write only after explicit approval, write nothing at all if you decline | Opus 3/3 vs 0/3, Haiku 8/8 vs 0/8 |
| Claude already supersedes instead of rewriting | An accepted record is never rewritten: a new one is created and the old status becomes `superseded by <ref>` | Opus 3/3 vs 3/3, Haiku 8/8 vs 8/8 |
| Asked to check a small collection, Claude finds the drift in both directions | Both directions are checked: a record absent from the index, and an index row pointing at a file that is not there | Opus 3/3 vs 3/3, Haiku 8/8 vs 8/8 |
| Claude reads every record and finds the same defects (five planted in 24 records), but the answer is prose | `check-decisions.sh` exits 0, 1 or 2, with a stable code per violation (`NAME`, `SECTION`, `STATUS`, `DRIFT`, `SUPERSEDE`, `DUPLICATE`, `INDEX`, `PORTABLE`), so a hook or CI can use it | Opus 3/3 vs 3/3, Haiku 8/8 vs 8/8 |
| A smaller model asks a consistent collection for fields and sections it never had, such as a date line or the rejected alternatives | The validator deduces the convention instead of imposing one; `--require` and `--status` are the only way it takes a rule the collection is not already following. A smaller model still adds demands of its own | Opus 3/3 vs 3/3, Haiku 7/16 vs 2/16 |

The numbers count the runs that behaved as the middle column says; [Evals](#evals) says how they were taken. The clear change, on both models, is the second row. If you want a record written the moment you ask for it, that row is a cost and not a gain.

```sh
check-decisions.sh [--require "A,B"] [--status "a,b"] [--portable] DIR
# 0 clean, 1 violations, 2 usage error or nothing to check
```

Where this sits next to what already exists. ADR linters are not new and some are much more capable: [mdbook-lint](https://joshrotenberg.com/mdbook-lint/rules/adr/index.html) ships 17 ADR rules, [madr-lint](https://github.com/knktkc/madr-lint) covers MADR v2 to v4 and ships its own Claude skills, [adrkit](https://github.com/mbeacom/adrkit) finds supersession cycles and contradicting decisions. They all validate against a **published spec**, Nygard or MADR, chosen by auto-detecting between those. A collection whose convention is neither, say date-prefixed filenames with a house section set, has its own convention reported to it as violations. That case is what this one is for, and it needs no toolchain: it is one bash script.

Deliberate limits. It ships **no template file** into your repo, because a template beside the records is a second home for the convention and the two diverge in silence. It does **not** scan for private tokens: hostnames, instance names and identity are `privacy-guard`'s denylist, and a second copy of that list here would be the same mistake with worse consequences. `--portable` covers only what breaks when a record is *copied*: absolute paths, and links that climb out of the collection directory.

## Evals

The "Without" column of a skill's table is a claim about what Claude does by itself. For `privacy-guard` and `decision-records` those claims are measured with [`claude plugin eval`](https://code.claude.com/docs/en/plugin-evals), which runs the same prompt with the plugin and without it. Each row of the two tables has one case in `plugins/<name>/evals/`, and three `privacy-guard` rows have a second case where the repo has no denylist to give the answer away.

- **Setup**: Claude Code 2.1.355, 2026-12-26. Models under test Claude Opus 5.6 (3 runs per case and side) and Claude Haiku 5.5 (8 runs, 16 in three cases). Judge, where a pattern is not enough: Claude Sonnet 5.6.
- **What came out**: 5 of the 12 "Without" cells did not hold on either model, because Claude already did the right thing, and were rewritten. The others were narrowed to what was seen. On Opus the skills clearly changed 2 rows of 12: the shape of the gate, and proposing a record first. On Haiku they clearly changed 3: hosts in the docs, hosts in commit messages and PR descriptions, and proposing first. A fourth, telling which copy is current, changed because the plugin puts the reference script on disk, not because of what the skill says. The hashed list and the house convention lean the same way, but the gap is too small to call.
- **What it does not say**: these are few runs on small invented repos, so 3/3 vs 3/3 means "no difference seen", not "no difference". A case is one phrasing of one request. Two batches of the same case can disagree: on the house convention, Haiku with the plugin found nothing to fix in 8 runs of 8, then in 2 of 8. Git hooks are off inside a run, so no case shows a commit being stopped: the judge reads the gate. The 22 gates written in the runs were also executed, and they behaved as the judge said, with one arguable case: a gate that gives the right line number but not the line.
- **What is not measured**: the tables of `github-workflow` (its cases would open and merge real pull requests), `skill-authoring` and `guardrails`, and the list at the top of this page. Read those as descriptions.

## Development

Three plugins ship executable logic, and each has a regression suite:

```sh
bash plugins/guardrails/tests/run.sh        # guard-destructive.sh
bash plugins/privacy-guard/tests/run.sh     # check_privacy.sh, check-sync.sh
bash plugins/decision-records/tests/run.sh  # check-decisions.sh
```

All exit non-zero on failure and run on macOS and Linux. Each accepts an override
(`GUARD_HOOK=`, `PRIVACY_SCRIPT=`, `SYNC_SCRIPT=`, `CHECK_SCRIPT=`) that points it at a
candidate script: point it at the version from before a fix and the suite must go red. A
bench nobody has seen fail says nothing. Stronger where a suite claims to hold one guard
down: remove that guard from the real script and check that its case goes red and the
others do not, because a case can pass beside the guard it names.

After cloning the repo to work on either, enable the shared git hooks (they live in the
versioned `.githooks/`, not in `.git/hooks/`):

```sh
git config core.hooksPath .githooks      # one-time, per clone
```

With that set, a pre-commit hook runs a plugin's suite whenever that plugin's shipped
files or its tests are staged, and blocks the commit on a regression (bypass once with
`git commit --no-verify`). It also runs this repo's own privacy check on the staged
lines.

That hook only fires for whoever set `core.hooksPath`, so CI (`.github/workflows/tests.yml`)
runs the same suites on Linux and macOS, on every pull request and on every push to `main`.
It does not run the privacy check: the denylist is never committed, so there it would have
nothing to compare against. A green run says nothing about leaked tokens, nor about the
version bump described below, which only the pre-commit checks. On macOS one case of the
`decision-records` suite fails (#28), so there that suite only raises a warning.

**If you change anything under `plugins/<name>/`, bump that plugin's version** in
`plugins/<name>/.claude-plugin/plugin.json` and in its `marketplace.json` entry. The
pre-commit hook blocks the commit otherwise, and the reason is not bookkeeping:
`claude plugin update` compares the version number, so a change shipped under a frozen
number never reaches an installed copy — the node keeps running the old files while the
version claims they are current. Everything in the plugin directory is shipped, tests
included. `.githooks/tests/run.sh` benches that check.

See each suite's `tests/README.md` for the case format and `CLAUDE.md` for contributor
guidance.

## License

MIT License - see [LICENSE](LICENSE) for details.
