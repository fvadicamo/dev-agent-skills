#!/usr/bin/env bash
# PreToolUse hook on Bash: guard destructive commands.
#   Catastrophic patterns      -> exit 2 (hard block, stderr fed back to Claude).
#   Other destructive patterns -> permissionDecision "ask" (force a confirmation).
#
# COMMAND-vs-DATA: pattern matching runs on a normalized view of the command, not
# the raw string, so a command that merely *mentions* a destructive pattern (in a
# heredoc body, a commit message, an echo/grep argument, a comment) is NOT flagged.
# Normalization (see strip_heredocs + transform):
#   - heredoc bodies are removed (data, never executed); a `<<` sitting inside an
#     open quote is NOT treated as a heredoc;
#   - comments are removed (quote-aware, so `#` inside a string is preserved);
#   - quoted strings are NEUTRALIZED, EXCEPT a quoted string that is the argument
#     of an interpreter (ssh / sh -c / bash -c / zsh -c / eval / su / doas /
#     runuser / $VAR -c), whose content is EXPOSED because it is a real command.
# So `git commit -m "...rm -rf..."` is inert, while `ssh host 'rm -rf /data'`,
# `sh -c "rsync --delete ..."` and `su -c 'rm -rf /'` are still caught.
#
# rm / rmdir are SCOPE-AWARE: an operation whose operands ALL resolve strictly
# inside the allowed workspace runs SILENTLY (no prompt). The allowed workspace is
#   - the Claude session project root ($CLAUDE_PROJECT_DIR, else the cwd), unless
#     that root is "/", $HOME, or a shallow top-level dir (too broad to trust),
#   - the temp dirs (/tmp, /private/tmp, /var/tmp, /var/folders),
#   - any colon-separated extra roots in $GUARD_ALLOWED_EXTRA (per-node scratch),
#   - a variable provably assigned from a bare `mktemp`/`mktemp -d` earlier in the
#     SAME command (the "create temp workspace ... rm -rf it" idiom); see
#     collect_temp_vars,
#   - the integer-only special shell vars $$, $!, $PPID, $BASHPID, $RANDOM, which
#     expand to a bare number and so cannot move a path out of its literal parent
#     (e.g. /tmp/suite_$$.log stays under /tmp).
# A generic variable in general stays unresolvable -> prompt.
# Anything OUTSIDE that space, or any operand the hook cannot resolve before
# execution (glob *.o, variable $BUILD, ~ path, backslash escape, {} placeholder),
# is treated as OUTSIDE -> a single confirmation carrying the reflective question.

input=$(cat)
cmd_raw=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')
[[ -z "$cmd_raw" ]] && exit 0

cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
[[ -n "$cwd" && -d "$cwd" ]] && cd "$cwd" 2>/dev/null

# --- Normalization ---------------------------------------------------------

# Drop heredoc bodies. A `<<DELIM` is only a heredoc when it is NOT inside an open
# quote (balanced quotes before it). Here-strings (<<<) and `<<N` are not heredocs.
# `strip_heredocs bodies` prints the opposite: only the body lines it drops.
strip_heredocs() {
  awk -v bodies="${1:+1}" '
  BEGIN{ SQ=sprintf("%c",39); DQ=sprintf("%c",34) }
  {
    line=$0
    if (innh) { t=line; if (dash) sub(/^\t+/,"",t); if (t==delim) innh=0; else if (bodies) print line; next }
    if (match(line, /<<-?[ \t]*[^ \t]+/)) {
      p=substr(line,1,RSTART-1); nd=gsub(DQ,"\\&",p)
      p=substr(line,1,RSTART-1); ns=gsub(SQ,"\\&",p)
      third=substr(line,RSTART+2,1)
      if (third!="<" && nd%2==0 && ns%2==0) {
        dash=(third=="-")?1:0
        d=substr(line,RSTART,RLENGTH); sub(/<<-?[ \t]*/,"",d); gsub(/[^A-Za-z0-9_]/,"",d)
        if (d ~ /^[A-Za-z_][A-Za-z0-9_]*$/) { delim=d; innh=1 }
      }
    }
    if (!bodies) print line
  }'
}

# mode=clean -> strip comments, keep quoted CONTENT (so rm operands survive).
# mode=scan  -> strip comments, NEUTRALIZE non-interpreter quotes, EXPOSE
#               interpreter-quoted content. Used for all pattern detection.
transform() {
  awk -v mode="$1" '
  BEGIN{ SQ=sprintf("%c",39); DQ=sprintf("%c",34); H=sprintf("%c",1) }
  { buf=buf $0 "\n" }
  END{
    n=length(buf); out=""; word=""; prev=""; pending=0; state=0; q=""; pc=""; esc=0; pesc=0; pb=0; inbb=0
    for(i=1;i<=n;i++){
      c=substr(buf,i,1)
      if(state==3){ if(c=="\n"){state=0; out=out c; pc="\n"} continue }
      if(state==0){
        # e: an unescaped backslash escapes this character. pe: one escaped the
        # previous character (pc), which then belongs to a word: `a\ #` is one
        # word, and bash runs whatever follows it.
        e=esc; esc=0; pe=pesc; pesc=e
        if(c=="\\" && !e){
          if(substr(buf,i+1,1)=="\n"){
            # Line continuation: bash removes the pair and the word goes on, so
            # pc stays what it was (`a\<NL>#` is the word `a#`). The text is
            # kept as it was: the rules match line by line.
            word=word c; flush(); out=out "\n"; pending=0; prev=""; pesc=pe; i++; continue
          }
          esc=1
        }
        if(c==SQ){ flush(); state=1; q=""; continue }
        if(c==DQ){ flush(); state=2; q=""; continue }
        # A comment opens only where a word starts. `{` is not in the list: it
        # is a word of its own only when a space follows, and in `a{#` or
        # `${#x}` the # is inside a word. Nor does one open inside ${ ... }
        # (`${l%% #*}`) or inside [[ ... ]] (`=~ ^(#|$)`), wherever the # sits.
        if(c=="#" && !pe && pb==0 && !inbb && (pc==""||pc==" "||pc=="\t"||pc=="\n"||pc==";"||pc=="|"||pc=="&"||pc=="(")){ flush(); state=3; continue }
        if(c==";"||c=="|"||c=="&"||c=="\n"||c=="("||c==")"||c=="{"||c=="}"||c=="`"){
          if(c=="{" && pc=="$") pb++; else if(c=="}" && pb>0) pb--
          flush(); out=out c; pending=0; prev=""; pc=c; continue
        }
        if(c==" "||c=="\t"){ flush(); out=out c; pc=c; continue }
        # A # that is not a comment leaves as H: the next pass of the fixpoint
        # reads this text again with its quotes gone, and `"a"#b` would have
        # become ` #b`, a comment. renorm puts the # back at the end.
        word=word (c=="#" ? H : c); pc=c; continue
      }
      if(state==1){ if(c==SQ){ closeq(); state=0; pc=SQ } else q=q c; continue }
      if(state==2){ if(c==DQ){ closeq(); state=0; pc=DQ } else q=q c; continue }
    }
    flush()
    printf "%s", out
  }
  function flush(){
    if(word!=""){
      out=out word
      if(word=="[[") inbb=1; else if(word=="]]") inbb=0
      if(word=="ssh"||word=="eval"||word=="su"||word=="doas"||word=="runuser") pending=1
      else if(word ~ /^-[A-Za-z]*c$/ && (prev ~ /(^|\/)[a-z]*sh$/ || prev ~ /^\$/)) pending=1
      prev=word; word=""
    }
  }
  function closeq(){
    # Quoted DATA keeps its # as H, for the same reason: `rm '#x' /etc/y`
    # must not turn into `rm #x /etc/y`. The argument of an interpreter is a
    # command line, and there a # may well open a comment.
    if(mode=="clean"){ if(!pending) gsub(/#/,H,q); out=out q }
    else { if(pending) out=out q; else out=out " " }
    pending=0; prev=""
  }'
}

# Normalize to a FIXPOINT. A single pass exposes only the OUTERMOST interpreter
# argument (e.g. the quoted command in `ssh host '...'`), leaving a nested
# `bash -lc "rm ..."` quoted VERBATIM, so the inner command (even `rm -rf /`) was
# never seen by the pattern matchers. Re-applying the normalization until it
# stabilizes peels one interpreter layer per pass: the inner command is exposed
# when its wrapper is an interpreter and neutralized when it is data (e.g. an
# `echo "..."`). Bounded to a few passes for pathological deep nesting.
renorm() {
  local mode=$1 cur prev base i
  # strip_heredocs ONCE on the raw command (re-running it on transformed text
  # would re-read a surviving `<<DELIM` marker as a new, unterminated heredoc).
  base=$(printf '%s' "$cmd_raw" | strip_heredocs)
  # Start from the un-transformed text so an already-stable command (the common
  # case: no nested interpreters) costs a SINGLE transform, not two.
  cur=$base
  for i in 1 2 3 4 5 6 7; do
    prev=$cur
    cur=$(printf '%s' "$prev" | transform "$mode")
    [[ "$cur" == "$prev" ]] && break
  done
  local h=$'\001' hash='#'
  printf '%s' "${cur//$h/$hash}"
}
cmd_clean=$(renorm clean)
scan=$(renorm scan)
# Fail safe: if normalization yields nothing, fall back to the raw command.
[[ -z "${scan//[[:space:]]/}" ]] && scan="$cmd_raw"
[[ -z "${cmd_clean//[[:space:]]/}" ]] && cmd_clean="$cmd_raw"

# Variables provably assigned from a bare mktemp in this same command. Their value
# is a fresh path under $TMPDIR, so `rm` of "$VAR" is a safe temp cleanup. Only
# bare `mktemp`/`mktemp -d` (flags -d/-q/-u, no positional template, no -p) and
# only single-assignment names (no reassignment) qualify. Result: ":NAME:NAME2:".
collect_temp_vars() {
  local caps cap name args cnt out=":"
  caps=$(printf '%s' "$cmd_clean" | grep -oE '[A-Za-z_][A-Za-z0-9_]*=("?)(\$\(|`)mktemp[^)`]*' 2>/dev/null)
  [[ -z "$caps" ]] && { printf '%s' "$out"; return; }
  while IFS= read -r cap; do
    [[ -z "$cap" ]] && continue
    name=${cap%%=*}
    args=${cap##*mktemp}
    [[ "$args" =~ ^[[:space:]]*(-[dqu]+[[:space:]]*)*$ ]] || continue
    cnt=$(printf '%s' "$cmd_clean" | grep -oE "(^|[^A-Za-z0-9_])${name}=" | wc -l | tr -d ' ')
    [[ "$cnt" == "1" ]] || continue
    # Rebound elsewhere (for/read/select/mapfile reference the var as a bareword,
    # not $VAR or NAME=) -> its value at rm-time is unknown; don't trust it.
    printf '%s' "$cmd_clean" | grep -qE "(^|[^A-Za-z0-9_\$\{])${name}([^A-Za-z0-9_=]|\$)" && continue
    case "$out" in *":$name:"*) : ;; *) out="${out}${name}:" ;; esac
  done <<< "$caps"
  printf '%s' "$out"
}
TEMP_VARS=$(collect_temp_vars)

# A variable assigned a STATIC LITERAL path in this same command (e.g. ROOT=/tmp/x).
# Its value is known exactly, so resolving "$ROOT" and running the normal scope check
# is as safe as if the literal had been written inline. Conservative, like the mktemp
# path: only a single assignment, a pure-literal RHS (no $, command substitution, glob,
# ~, ..) and a name never rebound as a bareword qualifies. Echoes the literal, or
# nothing when it does not qualify.
resolve_static_var() {
  local name=$1 cnt cap val
  cnt=$(printf '%s' "$cmd_clean" | grep -oE "(^|[^A-Za-z0-9_])${name}=" | wc -l | tr -d ' ')
  [[ "$cnt" == "1" ]] || return 0
  # Rebound elsewhere as a bareword (for/read/...) -> value at rm-time unknown.
  printf '%s' "$cmd_clean" | grep -qE "(^|[^A-Za-z0-9_\$\{])${name}([^A-Za-z0-9_=]|\$)" && return 0
  cap=$(printf '%s' "$cmd_clean" | grep -oE "(^|[^A-Za-z0-9_])${name}=[^[:space:];&|()<>]*" | head -1)
  val=${cap#*=}
  val=${val%\"}; val=${val#\"}; val=${val%\'}; val=${val#\'}
  case "$val" in
    ''|*'$'*|*'`'*|*'*'*|*'?'*|*'['*|*'~'*|*'\'*|*..*) return 0 ;;
  esac
  printf '%s' "$val"
}

pre="(^|[;&|(]|[[:space:]])"

block() {
  echo "BLOCKED by guard-destructive: $1" >&2
  echo "Ask the user for confirmation before proceeding." >&2
  exit 2
}

ask() {
  printf '%s' "$1" | jq -R -s \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:.}}'
  exit 0
}

# --- Catastrophic: hard block ---
echo "$scan" | grep -qE 'rsync([[:space:]]|$)([^|;&]*--delete)' && \
  block "rsync with --delete*: risk of unintended remote deletions."

echo "$scan" | grep -qE '(docker[[:space:]]+(container[[:space:]]+)?rm[^|;&]*-[^[:space:]]*v|docker[[:space:]]+volume[[:space:]]+rm)' && \
  block "docker rm with -v or docker volume rm: risk of losing persistent volumes."

echo "$scan" | grep -qE 'rm[[:space:]]+-[a-zA-Z]*[rR][a-zA-Z]*[[:space:]]+\\?(/|~|\$HOME)([[:space:]]|$)' && \
  block "recursive rm on the root / or the home directory."

# --- Allowed-workspace resolution (used by rm / rmdir) ---

project_root="${CLAUDE_PROJECT_DIR:-$cwd}"
# Drop a trailing slash up front, BEFORE the trust checks below: a root like /srv/
# would otherwise pass the shallow-dir check (it has two slashes) and then, once
# stripped to /srv, be trusted -- a shallow dir must stay untrusted. It also lets
# "$project_root"/... patterns match cleanly instead of building /srv/x//... .
# Extra roots ($GUARD_ALLOWED_EXTRA) are normalized the same way at each use below.
project_root=${project_root%/}
case "$project_root" in
  ""|"/"|"$HOME") project_root="__none__" ;;
esac
# A trustworthy project root is not a shallow top-level dir (/Users, /mnt, /opt...).
case "$project_root" in
  __none__) : ;;
  */*/*) : ;;
  *) project_root="__none__" ;;
esac

abspath() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *)  printf '%s/%s' "$PWD" "$1" ;;
  esac
}

is_allowed_operand() {
  local vn
  case "$1" in *..*) return 1 ;; esac                             # traversal (even on a temp var)
  # Operand rooted at a variable provably holding a fresh mktemp path -> temp.
  case "$1" in
    '$'*)
      vn=${1#\$}; vn=${vn#\{}; vn=${vn%%/*}; vn=${vn%\}}
      # Resolve only a bare identifier. $A.B / $A* are $VAR plus extra characters,
      # not a variable named "A.B": don't feed them (unescaped) to the name
      # matchers; leave them to the glob/var reject below so they prompt.
      case "$vn" in
        ''|*[!A-Za-z0-9_]*) : ;;
        *)
          case "$TEMP_VARS" in *":$vn:"*) return 0 ;; esac
          # Same name assigned a static literal path here -> resolve and re-check
          # the concrete path (any suffix preserved); the literal runs the normal
          # rules.
          local sv raw suffix
          sv=$(resolve_static_var "$vn")
          if [[ -n "$sv" ]]; then
            raw=${1#\$}
            if   [[ "$raw" == '{'* ]]; then suffix=${raw#*\}}
            elif [[ "$raw" == */*  ]]; then suffix=/${raw#*/}
            else suffix=""; fi
            is_allowed_operand "$sv$suffix"; return $?
          fi
          ;;
      esac
      ;;
  esac
  # Integer-only special shell vars ($$, $!, $PPID, $BASHPID, $RANDOM) expand to a
  # bare number: they cannot hold a "/" or "..", so they never change which
  # directory the path resolves under. Substitute them with a digit so an
  # otherwise-static path (e.g. rm /tmp/suite_$$.log, common in test harnesses) is
  # range-checked normally instead of being rejected as an unresolved variable.
  # Any other $VAR can expand to anything and stays unresolved -> prompt.
  local op
  # Named vars resolved FIRST (they need the following boundary char, which they
  # restore via \2), then braced forms, then $$/$! last. This ordering resolves an
  # adjacency like $PPID$$ ($PPID consumes nothing of $$, then $$ -> 0). \b is not
  # used: BSD/macOS sed does not support it. (Two ADJACENT named vars, e.g.
  # $PPID$RANDOM, still leave the second unresolved -> a prompt; harmless edge.)
  op=$(printf '%s' "$1" | sed -E 's/\$(PPID|BASHPID|RANDOM)([^A-Za-z0-9_]|$)/0\2/g; s/\$\{(PPID|BASHPID|RANDOM)\}/0/g; s/\$\$|\$!/0/g')
  # Unresolvable and NOT a plain glob: variable, home, command-sub, escape, brace.
  case "$op" in
    *'$'*|*'`'*|*'~'*|*'\'*|*'{}'*) return 1 ;;
  esac
  # A DIRECTORY-ANCHORED glob (e.g. /tmp/probe*.py) cannot escape its literal
  # directory prefix: a glob metachar never matches "/" and ".." was rejected
  # above, so every match stays under that prefix. Allow it iff the prefix resolves
  # inside an allowed root (this is also deterministic, unlike relying on whether
  # the glob happens to match files on THIS host). A bare glob with no directory
  # part (*.o) has no anchor and still prompts.
  case "$op" in
    *'*'*|*'?'*|*'['*)
      local gpfx gap r
      gpfx=${op%%[*?[]*}
      case "$gpfx" in
        */*) gpfx=${gpfx%/*}/ ;;
        *)   return 1 ;;
      esac
      gap=$(abspath "$gpfx")
      case "$gap" in /tmp/*|/private/tmp/*|/var/tmp/*|/var/folders/*) return 0 ;; esac
      [[ "$project_root" != "__none__" ]] && case "$gap" in "$project_root"/*) return 0 ;; esac
      local IFS=:
      for r in $GUARD_ALLOWED_EXTRA; do
        [[ -n "$r" ]] && case "$gap" in "${r%/}"/*) return 0 ;; esac
      done
      return 1 ;;
  esac
  local ap; ap=$(abspath "$op")
  case "$ap" in
    /tmp/?*|/private/tmp/?*|/var/tmp/?*|/var/folders/?*) return 0 ;;
  esac
  [[ "$project_root" != "__none__" ]] && case "$ap" in "$project_root"/?*) return 0 ;; esac
  local IFS=: root
  for root in $GUARD_ALLOWED_EXTRA; do
    [[ -n "$root" ]] && case "$ap" in "${root%/}"/?*) return 0 ;; esac
  done
  return 1
}

# Detection runs on $scan; operands are enumerated from $cmd_clean (real paths).
scoped_check() {
  local verb=$1 seg segs listing="" operands=0 outside=0 tok p n skip_next="" toks
  local re_rbare='^[0-9]*[<>]+$' re_ratt='^[0-9]*[<>]'
  # Enumerate EVERY occurrence of the verb as a WORD (line start or after a
  # separator/space): a flag like docker's --rm is not read as `rm`, and a chained
  # `rm a && rm /etc` has ALL targets checked, not just the first.
  segs=$(printf '%s' "$cmd_clean" | grep -oE "(^|[[:space:];&|(])${verb}[[:space:]][^;&|]*")
  while IFS= read -r seg; do
    [[ -z "$seg" ]] && continue
    seg=${seg#[[:space:];&|(]}
    skip_next=""
    # Split operands by whitespace WITHOUT pathname expansion: `read -ra` does no
    # globbing. (Plain `for tok in $seg` would expand a glob operand against the
    # LOCAL filesystem -- non-deterministic, and a hazard: `rm -rf /*` would expand
    # to the whole tree and find-count it.) Globs are judged by their literal
    # prefix in is_allowed_operand instead.
    read -ra toks <<< "${seg#${verb}}"   # strip just the verb; read -ra drops the leading space/tab
    for tok in "${toks[@]}"; do
      [[ -n "$skip_next" ]] && { skip_next=""; continue; }   # target of a bare redirection operator
      [[ "$tok" == -* ]] && continue
      # Shell redirections are not rm operands. A redirection token is an optional
      # fd number followed by > or < (`>`, `>>`, `2>`, `<`, `<>`, `2>/dev/null`).
      # Match ONLY that ANCHORED form, never a token that merely CONTAINS > -- an
      # operand glued to a redirect (`/etc/passwd>/dev/null`, which bash still
      # deletes) must fall through and be range-checked, not skipped. A bare
      # operator takes the next token as its target; one with the target attached
      # is self-contained. (`&>` / `>&` contain `&` and are already cut from the
      # segment by the [^;&|]* match, so they never reach here.)
      if   [[ "$tok" =~ $re_rbare ]]; then skip_next=1; continue
      elif [[ "$tok" =~ $re_ratt  ]]; then continue
      fi
      p=${tok%\"}; p=${p#\"}; p=${p%\'}; p=${p#\'}
      operands=$((operands + 1))
      if is_allowed_operand "$p"; then
        if [[ -d "$p" ]]; then
          n=$(find "$p" -type f 2>/dev/null | wc -l | tr -d ' ')
          listing+=$'\n'"  [in-scope DIR]  $p  ($n files inside)"
        else
          listing+=$'\n'"  [in-scope]      $p"
        fi
      else
        outside=$((outside + 1))
        if [[ -d "$p" ]]; then
          n=$(find "$p" -type f 2>/dev/null | wc -l | tr -d ' ')
          listing+=$'\n'"  [OUTSIDE DIR]   $p  ($n files inside)"
        elif [[ -e "$p" ]]; then
          listing+=$'\n'"  [OUTSIDE]       $p"
        else
          listing+=$'\n'"  [UNRESOLVED]    $tok  (glob/var/escape/missing: treated as outside)"
        fi
      fi
    done
  done <<< "$segs"
  # return, not exit: the rules below (git, shred, dd...) must still see the line.
  # An exit here let `rm -f /tmp/x; dd of=/dev/sdz` through on the strength of the rm.
  [[ "$operands" -gt 0 && "$outside" -eq 0 ]] && return 0
  local msg="'$verb' touches paths OUTSIDE the allowed workspace. Before you confirm, re-check: is this deletion part of the process you were following and expected? Could it destroy pre-existing user data, or anything outside the work area? Re-verify the targets and parameters."
  [[ -n "$listing" ]] && msg+=$'\n'"Targets resolved now:$listing"
  ask "$msg"
}

echo "$scan" | grep -qE "${pre}rm([[:space:]]|\$)"    && scoped_check rm
echo "$scan" | grep -qE "${pre}rmdir([[:space:]]|\$)" && scoped_check rmdir

# --- git commands that discard working-tree changes: decided on repo STATE ---
#
# The text alone cannot say whether `git checkout -- f` loses anything: it does
# only when f carries uncommitted changes at that moment. So the rule asks git.
#
# WHICH commands: the rule reads the simple commands of the line (lex_commands),
# not a pattern, so the place of an option does not matter. A git command in
# command position, after its global options (-C <dir> is followed, --no-pager
# and the like are skipped), is destructive when it is
#   - reset --hard/--keep/--merge, clean with -f/-d/-x/--force and no dry run
#     (-n/--dry-run), checkout -f, switch -f/--discard-changes: these ALWAYS
#     ask outside a disposable tree. Options are read the way git reads them:
#     a long one by any prefix that names it, a cluster letter by letter;
#   - checkout [<tree>] -- <paths>, restore [-S|-W|-s <tree>] <paths>: decided
#     on the state of the paths;
#   - checkout <words> without `--`: git itself decides there whether a word is
#     a branch or a path, so the rule asks the repo the same question. One word
#     that names a commit is a branch switch (git takes it so even when a path
#     has the same name); one word that matches tracked files is a path; one
#     that matches neither restores nothing. Two words or more are never a
#     branch switch: the first is the tree when it names one, or when it is no
#     path of the repo (`-`, A...B, a variable), and the rest are paths.
# A destructive git command runs SILENTLY only when every occurrence on the line
# is provably harmless:
#   - it runs in a DISPOSABLE tree: the repo git will act on (its top level) is
#     under a temp dir or is a Claude Code agent worktree under
#     */.claude/worktrees/<name>/, and no earlier command on the line could have
#     moved the shell unseen; any verb; or
#   - its paths are literal, and `git diff` + `git diff --cached` are both clean
#     on them in the directory the command will actually run in; and, when the
#     content comes from a tree (checkout <tree> -- p, restore -s <tree> p), no
#     untracked file sits where that tree has a file, or under a directory it
#     would replace with a file, or is a file it would replace with a
#     directory: git overwrites those too. With a tree the hook cannot read (a
#     variable, `-`, A...B), any untracked file under the paths asks.
# $GUARD_ALLOWED_EXTRA does not make a tree disposable: it says where rm may
# delete, and a scratch area can hold long-lived clones with real work.
# Anything the hook cannot establish falls back to the confirmation: command or
# process substitution, backticks, an unterminated quote; a destructive git run
# by another program (ssh, bash -c, env, xargs), in the forms that discard by
# their text alone (GIT_WT_RE below), or with a global option that points it
# elsewhere (-c, --git-dir, --work-tree); a `cd` it cannot follow (variable or
# missing target, conditional position, subshell, compound or pipe, a symlink
# where logical and physical cd disagree, CDPATH, eval/source/repeat,
# `builtin cd`, noglob/nocorrect cd, zsh AUTO_CD, also in an if/while/until
# condition); a -C it cannot follow (a missing directory, a variable that is
# not a literal assigned once, earlier, on its own); any word naming GIT_* or
# CDPATH, from there to the end of the line; an env assignment before git; a
# non-literal path; an option word it cannot read (`git clean -fd$X`); a
# checkout option it does not analyse (-p, -m, --pathspec-from-file,
# --recurse-submodules); a path flagged assume-unchanged/skip-worktree or under
# a clean filter (git diff reports those clean while checkout still overwrites
# them); and a git command EARLIER on the line that is outside a closed list of
# read-only ones (`git stash pop && git checkout -- f` is clean at hook time
# and still loses the stash). A fetch, a push and a branch switch count only
# for a restore from a tree: they move what the name of the tree points at
# (origin/main, HEAD~1), so after one of them any untracked file under the
# paths asks. Where the line has a pipe, a `&` or a compound (if, for, while,
# case, { }) anywhere, the order on the line is not taken for the order of
# execution, and a later git command counts too.
# Limits, by construction: the state is read BEFORE the command runs, so a
# non-git program earlier on the line that moves pre-existing content into those
# paths (mv of an untracked file), or another session editing them meanwhile, is
# not seen; a manual confirmation at hook time has the same blind spot. And a
# shell function or alias (zoxide's `z`) can change directory unseen: after an
# unknown command the disposable exemption is withdrawn, but the state check
# still runs in the directory the hook believes, so a restore of a path that is
# clean there and dirty where the function landed would pass.
# Limits of what is read:
#   - a heredoc body is searched only when the line carries, outside it, a form
#     that discards by its text alone. `bash <<EOF` with a `git reset --hard`
#     inside, alone on the line, is silent: for every rule of this hook a
#     heredoc body is data;
#   - `git checkout <word>` without `--` in a directory the hook cannot name:
#     the word is looked up in the last directory the hook followed. It asks
#     when the word can only be a path (`.`, `./x`, `/x`, `:/`), or is a tracked
#     path there and not a commit; two words always ask. A word that is a path
#     only where the shell really went is taken for a branch switch: there is
#     no repo to ask, and asking on every `cd "$d" && git checkout main` would
#     bury the confirmations that matter;
#   - one word it cannot read (`git checkout $B`) asks only while the tree it
#     knows has uncommitted changes to tracked files, and is silent in a
#     directory it cannot name;
#   - `git checkout <path>` without `--` run by another program
#     (`xargs git checkout`, `bash -c 'git checkout f'`) is not one of the text
#     forms, and is silent; so is an abbreviated long option there
#     (`env git reset --har`): the text forms spell the options out;
#   - text the parser did not analyse is searched as text: on a line that
#     carries one of the text forms, the mention of another in a string (a
#     commit message, an echo, a grep pattern) asks;
#   - an option word it cannot read asks only when the part it can read
#     already names the option (`git clean -fd$X`): `git clean $OPTS` and
#     `git reset $MODE` are silent. And `git clean` with none of -f/-d/-x is
#     not taken as destructive: git refuses it, unless clean.requireForce is
#     false;
#   - the rule knows reset, clean, checkout, switch and restore by name. A git
#     alias (`git co -- f`) and the other subcommands that discard work
#     (stash drop, rm -f, checkout-index -f, read-tree --reset) are not read;
#   - `-C $NAME` is resolved, `-C ${NAME}` and a variable called C are not:
#     they ask;
#   - files inside an untracked nested repository are not listed by git as
#     untracked files, and a restore from a tree over one of them is silent.

DYN=$'\002'   # sentinel for a word whose value is only known at run time
US=$'\037'
XS=$'\036'    # between the words of a simple command and its text
XN=$'\035'    # a newline inside that text

# Split a command into simple commands, quote-aware. One output line per
# simple command: "<separator before it>\037word\037word...\036<its text>".
# Quotes are removed; a word whose value depends on expansion (unquoted or
# double-quoted $, backslash, glob, brace, leading ~) is replaced by DYN, with
# one exception: a word that is exactly $NAME plus a literal suffix comes out
# as DYN NAME:suffix, so that `git -C $NAME` can be resolved when NAME was
# assigned a literal on the same line. Redirections and their targets are
# dropped from the words. A lone `{`/`}` counts as a separator.
# The text after \036 is the command as written (newlines as \035): the words
# say what a command is, the text is what gets searched when the words could
# not say. Text that belongs to no command (a comment line) comes out as
# "ORPHAN\036<text>". Emits SUBSHELL when `(` or `)` appears and UNSAFE for
# $( ... ), backticks, <( >( or an unterminated quote.
lex_commands() {
  awk '
  BEGIN{ SQ=sprintf("%c",39); DQ=sprintf("%c",34); US=sprintf("%c",31); DYN=sprintf("%c",2); XS=sprintf("%c",30); XN=sprintf("%c",29) }
  { buf=buf $0 "\n" }
  # e: where the text of the command ends; nx: where the next one starts.
  function emit(s,e,nx,   sp){
    sp=substr(buf,cs,e-cs); cs=nx; gsub(/\n/,XN,sp)
    if(nw>0) print cur XS sp
    else if(sp ~ /[^ \t]/) print "ORPHAN" XS sp
    cur=s; nw=0
  }
  function endword(){
    if(!inword) return
    if(!quoted){ if(word=="[[") lbb=1; else if(word=="]]") lbb=0 }
    if(redir) redir=0
    else if(!quoted && (word=="{"||word=="}")) emit(word,i-1,i)
    else { cur=cur US (dyn ? ((hard || vname=="") ? DYN : DYN vname ":" word) : word); nw++ }
    word=""; inword=0; dyn=0; quoted=0; hard=0; vname=""
  }
  # $NAME opening a word, with nothing dynamic before it: keep the name.
  function varname(   t){
    if(word!="" || vname!="" || hard) return 0
    t=substr(buf,i+1,80)
    if(!match(t,/^[A-Za-z_][A-Za-z0-9_]*/)) return 0
    vname=substr(t,1,RLENGTH); dyn=1; inword=1; i+=1+RLENGTH
    return 1
  }
  END{
    n=length(buf); cur="START"; nw=0; word=""; inword=0; dyn=0; quoted=0; redir=0; st=0; hard=0; vname=""; cs=1
    i=1
    while(i<=n){
      c=substr(buf,i,1); c2=substr(buf,i,2)
      if(st==1){ if(c==SQ) st=0; else { if(c=="\n"){ dyn=1; hard=1 } word=word c } i++; continue }
      if(st==2){
        if(c==DQ){ st=0; i++; continue }
        if(c2=="$(" || c=="`") unsafe=1
        if(c=="$" && c2!="$(" && varname()) continue
        if(c=="$"||c=="\\"||c=="\n"||c=="`"){ dyn=1; hard=1 }
        word=word c; i++; continue
      }
      if(c==SQ){ st=1; inword=1; quoted=1; i++; continue }
      if(c==DQ){ st=2; inword=1; quoted=1; i++; continue }
      if(c=="\\"){
        if(substr(buf,i+1,1)=="\n"){ i+=2; continue }
        dyn=1; hard=1; inword=1; word=word substr(buf,i+1,1); i+=2; continue
      }
      # Not inside ${ ... } nor inside [[ ... ]], as in transform: `${l%% #*}`
      # and `=~ ^(#|$)` are words, and bash runs what follows them.
      if(c=="#" && !inword && lpb==0 && !lbb){ while(i<=n && substr(buf,i,1)!="\n") i++; continue }
      if(c==" "||c=="\t"){ endword(); i++; continue }
      if(c=="<"||c==">"||c2=="&>"){
        if(c2=="<("||c2==">(") unsafe=1
        if(inword && !quoted && !dyn && word ~ /^[0-9]+$/){ word=""; inword=0 } else endword()
        while(i<=n && index("<>&|",substr(buf,i,1))>0) i++
        redir=1; continue
      }
      if(c==";"||c=="&"||c=="|"||c=="\n"||c=="("||c==")"){
        endword(); e0=i
        if(c2=="&&"||c2=="||"||c2==";;"||c2=="|&"){ s=c2; i+=2 } else { s=c; i++ }
        if(s=="(" || s==")") sub_seen=1
        if(s=="\n") s="NL"
        emit(s,e0,i); continue
      }
      if(c=="`") unsafe=1
      if(c=="$"){
        if(c2=="$(") unsafe=1
        else if(varname()) continue
        if(c2=="${") lpb++
        dyn=1; hard=1
      }
      if(c=="}" && lpb>0) lpb--
      if(c=="*"||c=="?"||c=="["||c=="{"||c=="}"){ dyn=1; hard=1 }
      if(c=="~" && !inword){ dyn=1; hard=1 }
      word=word c; inword=1; i++
    }
    endword(); emit("",n+1,n+1)
    if(st!=0) unsafe=1
    if(sub_seen) print "SUBSHELL"
    if(unsafe) print "UNSAFE"
  }'
}

# A tree whose uncommitted state is throwaway by construction: under a temp dir,
# or a Claude Code agent worktree. Decided on the repo git will act on (its top
# level), not on the directory: a plain dir named .claude/worktrees/x inside a
# clone resolves to the clone, and a clone reached through a temp-dir symlink
# resolves to where it really is. $GUARD_ALLOWED_EXTRA is deliberately NOT a
# root here: it says where `rm` may delete, and a node's scratch area can hold
# long-lived clones with real uncommitted work.
is_disposable_dir() {
  local top
  top=$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-parse --show-toplevel 2>/dev/null) || top=$1
  top=$(cd "$top" 2>/dev/null && pwd -P) || return 1
  case "$top/" in
    /tmp/?*|/private/tmp/?*|/var/tmp/?*|/var/folders/?*|/private/var/folders/?*) return 0 ;;
    */.claude/worktrees/?*/) return 0 ;;
  esac
  return 1
}

# git, read-only and quiet: for the questions the rule asks the repo.
gq() { GIT_OPTIONAL_LOCKS=0 git "$@" 2>/dev/null; }

# True when none of the given pathspecs carries a change that checkout/restore
# would discard, in the repo at $1. $2 is the tree the content comes from, when
# the command names one (`checkout <tree> -- p`, `restore -s <tree> p`), else
# empty: with a tree, git also overwrites an UNTRACKED file at a path the tree
# has, and git diff knows nothing about untracked files.
paths_clean() {
  local dir=$1 tree=$2 p names; shift 2
  [[ $# -gt 0 ]] || { GIT_WT_WHY="no explicit path to restore"; return 1; }
  for p in "$@"; do
    [[ -z "$p" || "$p" == *"$DYN"* ]] && { GIT_WT_WHY="a path is not a literal (variable, glob, escape)"; return 1; }
  done
  [[ $(GIT_OPTIONAL_LOCKS=0 git -C "$dir" rev-parse --is-inside-work-tree 2>/dev/null) == true ]] || \
    { GIT_WT_WHY="$dir is not inside a git working tree"; return 1; }
  GIT_OPTIONAL_LOCKS=0 git -C "$dir" ls-files -v -- "$@" 2>/dev/null | grep -q '^[a-zS]' && \
    { GIT_WT_WHY="a path is flagged assume-unchanged/skip-worktree, so git diff cannot see its changes"; return 1; }
  # A clean filter (nbstripout, git-lfs, a custom filter=) rewrites content
  # before git compares it: git diff can say clean while checkout overwrites.
  GIT_OPTIONAL_LOCKS=0 git -C "$dir" ls-files -z -- "$@" 2>/dev/null \
    | GIT_OPTIONAL_LOCKS=0 git -C "$dir" check-attr -z --stdin filter 2>/dev/null \
    | tr '\0' '\n' | awk 'NR%3==0 && $0!="unspecified"{f=1} END{exit !f}' && \
    { GIT_WT_WHY="a path goes through a clean filter, so git diff may not show its changes"; return 1; }
  if ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet --no-ext-diff --no-textconv -- "$@" 2>/dev/null; then
    names=$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --name-only --no-ext-diff -- "$@" 2>/dev/null | head -5 | tr '\n' ' ')
    GIT_WT_WHY="uncommitted changes in: ${names:-(git diff failed)}"; return 1
  fi
  if ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --cached --quiet --no-ext-diff --no-textconv -- "$@" 2>/dev/null; then
    names=$(GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --cached --name-only --no-ext-diff -- "$@" 2>/dev/null | head -5 | tr '\n' ' ')
    GIT_WT_WHY="staged changes in: ${names:-(git diff --cached failed)}"; return 1
  fi
  if [[ -n "$tree" ]]; then
    # From a tree, git also replaces what is untracked (ignored included), and
    # git diff knows nothing of it. Two ways. A path whose parent is a plain
    # file on disk: git removes the file to make the directory.
    local a top
    for p in "$@"; do
      a=$p
      while [[ "$a" == */* ]]; do
        a=${a%/*}
        case "$a" in /*) top=$a ;; *) top=$dir/$a ;; esac
        [[ -n "$a" && -e "$top" && ! -d "$top" ]] && { GIT_WT_WHY="$a is a file on disk, and git would replace it with a directory"; return 1; }
      done
    done
    # And untracked files under the paths: with a tree the hook can read, only
    # the ones that tree has a file at, or at one of their parent directories,
    # are lost; with one it cannot read (a variable, `-`, A...B), any may be.
    if [[ -n "$(gq -C "$dir" ls-files --others -- "$@" | head -1)" ]]; then
      if ! gq -C "$dir" rev-parse --verify --quiet --end-of-options "$tree^{tree}" >/dev/null; then
        GIT_WT_WHY="untracked files under the paths, and the hook cannot say what the tree they would be overwritten from holds (a variable, or a git command before this one can move it)"; return 1
      fi
      # The untracked files (f) and their parent directories (d), from the top
      # of the repo; then what the tree holds at each of those exact paths. (git
      # ls-tree would answer for a directory with everything under it.) Lost: a
      # file or a directory where the tree has a file, and a file where the
      # tree has a directory.
      local cands
      cands=$(gq -C "$dir" ls-files --others --full-name -z -- "$@" | tr '\0' '\n' \
        | awk '{ print "f " $0; p=$0; while (match(p, /\/[^\/]*$/)) { p=substr(p,1,RSTART-1); if (p=="") break; print "d " p } }' \
        | LC_ALL=C sort -u)
      names=$(printf '%s\n' "$cands" | awk -v t="$tree" '{ print t ":" substr($0,3) }' \
        | gq -C "$dir" cat-file --batch-check='%(objecttype)' | paste -d' ' - <(printf '%s\n' "$cands") \
        | awk '$1=="blob" || $1=="commit" || ($1=="tree" && $2=="f") { $1=""; $2=""; print }' | head -5 | tr '\n' ' ')
      [[ -n "$names" ]] && { GIT_WT_WHY="untracked files would be overwritten by the version in $tree: $names"; return 1; }
    fi
  fi
  return 0
}

# Lexical normalization of an absolute path: what a logical `cd` computes.
# (No array slice and no local IFS: bash 3.2 joins a slice with spaces when IFS
# is not the default, which turned /a/b/.. into "/a b".)
lexnorm() {
  local part parts out=() n
  IFS=/ read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    case "$part" in
      ''|.) ;;
      ..) n=${#out[@]}; [[ $n -gt 0 ]] && unset "out[$((n-1))]" ;;
      *) out+=("$part") ;;
    esac
  done
  printf '/%s' "${out[@]}"
}

# `git -C $NAME` or `git -C $NAME/sub`, where NAME was assigned a literal on
# this line, earlier, as a command of its own (`B=/srv/clone; git -C $B ...`):
# the value is known exactly. The lexer hands such a word over as DYN NAME:suffix
# and `assigned` holds the NAME=value words it has met so far. resolve_static_var
# is the gate (one assignment, never rebound, a plain literal); the two values
# must agree, so a value the gate reads differently (a space in it) is refused.
# Echoes the directory, or nothing.
var_dir() {
  local v=${1#"$DYN"} name suf val sv
  [[ "$1" == "$DYN"* && "$v" == *:* && "$v" != *"$DYN"* ]] || return 0
  name=${v%%:*}; suf=${v#*:}
  case "$suf" in ''|/*) ;; *) return 0 ;; esac
  val=${assigned##*"$US$name="}; val=${val%%"$US"*}
  sv=$(resolve_static_var "$name")
  [[ -n "$sv" && "$sv" == "$val" ]] && printf '%s' "$val$suf"
}

# The global options of the git command in w[]: follow -C <dir>, skip the ones
# that leave the repo alone, flag the rest. Sets, for the caller: gi (index of
# the subcommand), gdir/gknown (where git will run), gabs (an absolute -C set
# it, so a cd the parser lost does not matter), gvia (it came from a variable),
# gunk (an option this parser does not follow: -c, --git-dir, --work-tree...).
git_globals() {
  local a t nd
  gi=1; gdir=$dirP; gknown=$known; gabs=0; gvia=0; gunk=0
  while [[ $gi -lt ${#w[@]} ]]; do
    a=${w[gi]}
    case "$a" in
      -C)
        t=${w[gi+1]-}; gi=$((gi+2))
        if [[ "$t" == *"$DYN"* ]]; then
          t=$(var_dir "$t"); gvia=1
          [[ -n "$t" ]] || { gknown=0; gabs=0; continue; }
        fi
        [[ -z "$t" ]] && continue                 # git -C "" changes nothing
        nd=""
        if [[ "$t" == /* ]]; then nd=$(CDPATH= cd -P "$t" 2>/dev/null && pwd -P); [[ -n "$nd" ]] && gabs=1
        elif [[ $gknown == 1 ]]; then nd=$(cd "$gdir" 2>/dev/null && CDPATH= cd -P "$t" 2>/dev/null && pwd -P); fi
        # A directory that does not exist now may be created earlier on the line.
        if [[ -n "$nd" ]]; then gdir=$nd; gknown=1; else gknown=0; gabs=0; fi
        ;;
      --no-pager|-P|-p|--paginate|--no-optional-locks) gi=$((gi+1)) ;;
      -c|--git-dir|--work-tree|--namespace|--config-env|--attr-source|--super-prefix) gunk=1; gi=$((gi+2)) ;;
      -*) gunk=1; gi=$((gi+1)) ;;
      *) break ;;
    esac
  done
}

# What the git command in w[] (subcommand at w[gi]) does to uncommitted work.
# Sets kind, cargs and ctree for the caller. kind is empty when nothing is
# discarded (a branch switch, a dry run, reset --soft), else:
#   reset | clean | force   always ask outside a disposable tree (force: switch)
#   coopt                   a checkout option the state check cannot answer
#                           for: -f, -m, -p, --pathspec-from-file, any unknown
#   restore                 cargs = its arguments, parsed at decision time
#   checkout                cargs = the paths after `--`, ctree = the tree before it
#   maybe                   `git checkout <words>` without `--`: cargs = the
#                           words, and only the repo can say which are paths
# Options are read the way git reads them: a long option by any prefix that is
# enough to name it (`--har`), a cluster of short ones letter by letter, up to
# the letter that takes a value (`-enode_modules`, `-cfix`, `-bfix/x`).
git_kind() {
  local a i k n ch dd=0 dry=0 del=0 nb=0 opt="" pos=()
  local args=("${w[@]:gi+1}")
  kind=""; cargs=(); ctree=""
  n=${#args[@]}; i=0
  case "${w[gi]-}" in
    reset)
      for a in "${args[@]}"; do
        case "$a" in --) break ;; --h*|--k*|--me*) kind=reset ;; esac   # --hard, --keep, --merge
      done ;;
    clean)
      while [[ $i -lt $n ]]; do
        a=${args[i]}; i=$((i+1))
        case "$a" in
          --) break ;;
          --no-d*) dry=0 ;;                       # --no-dry-run
          --d*) dry=1 ;;                          # --dry-run
          --f*) del=1 ;;                          # --force
          --e*=*) ;;                              # --exclude=<pattern>
          --e*) i=$((i+1)) ;;                     # --exclude <pattern>
          --*) ;;
          -*)
            for ((k=1; k<${#a}; k++)); do
              ch=${a:k:1}
              case "$ch" in
                n) dry=1 ;;
                f|d|x) del=1 ;;
                # the rest of the word is the pattern, or the next word is
                e) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)); break ;;
              esac
            done ;;
        esac
      done
      [[ $del == 1 && $dry == 0 ]] && kind=clean ;;
    switch)
      while [[ $i -lt $n ]]; do
        a=${args[i]}; i=$((i+1))
        case "$a" in
          --) break ;;
          --di*|--f|--fo|--for|--forc|--force) kind=force ;;   # --discard-changes, --force
          --*) ;;
          -*)
            for ((k=1; k<${#a}; k++)); do
              ch=${a:k:1}
              case "$ch" in
                f) kind=force ;;
                # the rest of the word is the new branch name, or the next word is
                c|C) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)); break ;;
              esac
            done ;;
        esac
      done ;;
    restore) kind=restore; cargs=("${args[@]}") ;;
    checkout)
      while [[ $i -lt $n ]]; do
        a=${args[i]}; i=$((i+1))
        if [[ $dd == 1 ]]; then cargs+=("$a"); continue; fi
        case "$a" in
          --) dd=1 ;;
          -) pos+=("$a") ;;                       # the previous branch
          --detach|--orphan) nb=1 ;;
          --quiet|--progress|--no-progress|--ours|--theirs|--track|--track=*|--no-track|--guess|--no-guess) ;;
          --*) [[ -z "$opt" ]] && opt=$a ;;       # --force too
          -*)
            for ((k=1; k<${#a}; k++)); do
              ch=${a:k:1}
              case "$ch" in
                q|t|l) ;;
                d) nb=1 ;;
                # the rest of the word is the new branch name, or the next word is
                b|B) nb=1; break ;;
                *) [[ -z "$opt" ]] && opt=$a; break ;;   # -f too
              esac
            done ;;
          *) pos+=("$a") ;;
        esac
      done
      if   [[ -n "$opt" ]]; then kind=coopt; cargs=("$opt")
      elif [[ $dd == 1 ]]; then
        # `git checkout --` and `git checkout main --` restore nothing.
        if [[ ${#cargs[@]} -gt 0 ]]; then kind=checkout; ctree=${pos[0]-}; fi
      # With a new branch or --detach the words left are its name and a start
      # point, never a path.
      elif [[ ${#pos[@]} -gt 0 && $nb == 0 ]]; then kind=maybe; cargs=("${pos[@]}")
      fi ;;
  esac
}

# A word of `git checkout <word>` names something checkout would overwrite: it
# matches tracked files (one deleted from disk included). A file git does not
# track is not in the index, and there is nothing to restore it from.
pathlike() {
  [[ -n "$(gq -C "$1" ls-files -- "$2" | head -1)" ]]
}

# Quotes and backslash-newline removed, as the shell does (removed, not turned
# into a space: `chec\<NL>kout` is `checkout`). Byte by byte: in a UTF-8 locale
# bash goes over the string again at every match, and a 100 KB heredoc of JSON
# took seconds.
unquote() {
  local LC_ALL=C s=$1
  s=${s//$'\\\n'/}
  s=${s//\"/}; s=${s//\'/}
  printf '%s' "$s"
}

# 0 = every destructive git command on the line is provably harmless.
# $1 = 1 when the normalized view matched GIT_WT_RE, a form that discards by
# its text alone: then nothing of the kind may be left outside the commands
# parsed here. With 0 only the parsed commands count, so a mention in a commit
# message next to a branch switch does not ask.
# The directory is tracked twice: KNOWN (we can say where git runs) and SURE (no
# command before it could have moved the shell in a way we cannot see, such as
# a shell function or alias). The disposable-tree exemption needs both; the
# state check needs KNOWN only, see the header for the residual.
git_wt_ok() {
  local strict=$1 line span sep dirL dirP known=0 sure=1 a t L A B kind rec p n
  local cd_seen=0 sub_seen=0 compound=0 cond_cd=0 prev_cd=0 other_git=0 assign unsafe=0 envbad=0
  local gi gdir gknown gabs gvia gunk cargs ctree assigned="" resid="" first anydyn tree
  local unordered=0 gunk_bad=0 dynopt og refs_git=0 rg
  local f w args paths asg recs=() nrecs=()
  GIT_WT_WHY=""
  # Where the command starts: the session cwd the hook was given, or unknown.
  if [[ -n "$cwd" && -d "$cwd" ]]; then dirL=$(lexnorm "$cwd"); dirP=$(pwd -P); known=1; fi
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    case "$line" in
      UNSAFE) unsafe=1; continue ;;
      SUBSHELL) sub_seen=1; continue ;;
    esac
    # The text of this command goes to the residue, the part of the line no
    # rule below has analysed. A git command that IS analysed takes it back.
    span=${line#*"$XS"}; span=${span//"$XN"/$'\n'}; line=${line%%"$XS"*}
    resid+=$'\n'"$span"
    [[ "$line" == ORPHAN ]] && continue
    IFS=$US read -ra f <<< "$line"
    sep=${f[0]}; w=("${f[@]:1}")
    # A cd is followed only when it is UNCONDITIONAL and in the current shell:
    # nothing but `;`, newline or `&&` after it (`cd x || git ...`, `cd x | ...`,
    # `cd x & ...` all leave git in the old directory)...
    if [[ $prev_cd == 1 ]]; then
      case "$sep" in ';'|NL|'&&') ;; *) cond_cd=1 ;; esac
    fi
    prev_cd=0
    case "$sep" in '{'|'}') compound=1 ;; esac
    # In a pipe or after `&` two commands run at the same time: "before" and
    # "after" on the line say nothing about which touches the tree first.
    case "$sep" in '|'|'|&'|'&') unordered=1 ;; esac
    while [[ ${#w[@]} -gt 0 ]]; do
      case "${w[0]}" in
        do|then|else|elif|'!'|time) w=("${w[@]:1}") ;;
        # The condition of if/while/until is a command: keep parsing it (a cd
        # or a shell function there moves the shell like anywhere else).
        if|while|until) compound=1; w=("${w[@]:1}") ;;
        case|for|select|function) compound=1; break ;;
        # zsh precommand modifiers: they run the next word, functions included.
        noglob|nocorrect) w=("${w[@]:1}") ;;
        *) break ;;
      esac
    done
    # Variables that redirect git or cd, set anywhere (inline, bare, export):
    # from here to the end of the line the repo or the directory is not the one
    # the hook sees, whatever cd or -C comes later. (zsh mirrors CDPATH in the
    # array cdpath.) Any word naming one, not only NAME=value: `read GIT_DIR`,
    # `export GIT_DIR`, `for GIT_DIR in`, `printf -v GIT_DIR` set it too.
    for a in "${w[@]}"; do
      case "$a" in GIT_[A-Za-z_]*|CDPATH*|cdpath*) envbad=1 ;; esac
    done
    assign=0; asg=()
    while [[ ${#w[@]} -gt 0 && "${w[0]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do asg+=("${w[0]}"); w=("${w[@]:1}"); assign=1; done
    # NAME=literal as a command of its own, unconditional: var_dir may use it.
    # Not as a prefix (`B=/x git -C "$B"`): the shell expands $B before that
    # assignment applies.
    if [[ ${#w[@]} -eq 0 ]]; then
      case "$sep" in START|';'|NL) for a in "${asg[@]}"; do assigned+="$US$a"; done ;; esac
      continue
    fi
    # Directory changes this parser does not follow: eval/source/repeat,
    # `builtin cd`, `command cd`, zsh `chdir`, a bare directory name run as a
    # command (zsh AUTO_CD).
    case "${w[0]}" in
      source|.)
        # A virtualenv activation script only sets variables and PATH, so the
        # directory is still followed; but it is code the hook has not read, so
        # it is not SURE enough for the disposable exemption.
        case "${w[1]-}" in */bin/activate|bin/activate) [[ ${#w[@]} -eq 2 ]] && { sure=0; continue; } ;; esac
        cd_seen=1; known=0; continue ;;
      eval|repeat) cd_seen=1; known=0; continue ;;
      builtin|command|exec)
        case "${w[1]-}" in cd|pushd|popd|chdir) cd_seen=1; known=0; continue ;; esac ;;
      chdir) cd_seen=1; known=0; continue ;;
      git|cd|pushd|popd) ;;
      *)
        if [[ "${w[0]}" != *"$DYN"* ]] && { [[ "${w[0]}" == /* && -d "${w[0]}" ]] || [[ $known == 1 && -d "$dirP/${w[0]}" ]]; }; then
          cd_seen=1; known=0; continue
        fi
        # Not a builtin we know and not an executable on PATH: it may be a shell
        # function or alias, and those can change directory (zoxide's `z`).
        case "${w[0]}" in
          */*|true|false|:|echo|printf|test|'['|'[['|']]'|sleep|wait|export|unset|set) ;;
          # quoted: bash 3.2 rejects a bare reserved word like esac as a pattern
          'if'|'then'|'else'|'elif'|'fi'|'do'|'done'|'case'|'esac'|'for'|'while'|'until'|'select'|'function'|'{'|'}'|'!') ;;
          *) type -P "${w[0]}" >/dev/null 2>&1 || sure=0 ;;
        esac ;;
    esac
    case "${w[0]}" in
      cd|pushd|popd)
        cd_seen=1; prev_cd=1
        # ...and nothing but the start of the line, `;` or newline before it
        # (`false && cd x; git ...` runs git without the cd).
        case "$sep" in START|';'|NL) ;; *) cond_cd=1 ;; esac
        [[ "${w[0]}" == cd ]] || { known=0; continue; }
        args=()
        for a in "${w[@]:1}"; do case "$a" in -P|-L|-e|-@) ;; *) args+=("$a") ;; esac; done
        t=${args[0]-}
        if [[ ${#args[@]} -ne 1 || -z "$t" || "$t" == - || "$t" == *"$DYN"* ]]; then known=0; continue; fi
        if [[ "$t" != /* ]]; then
          # Relative: needs a known start, and no CDPATH that could redirect it.
          [[ $known == 1 && -z "${CDPATH:-}" ]] || { known=0; continue; }
          L=$(lexnorm "$dirL/$t")
        else
          L=$(lexnorm "$t")
        fi
        # Follow it both ways, logical (bash/zsh default: `..` is lexical) and
        # physical (cd -P, zsh CHASE_LINKS): through a symlink plus `..` they
        # land in different places, and then the directory is unknown. Both
        # also require the target to exist NOW (a failed cd followed by `;`
        # runs the rest in the previous directory).
        A=$(cd "$L" 2>/dev/null && pwd -P)
        if [[ "$t" == /* ]]; then B=$(CDPATH= cd -P "$t" 2>/dev/null && pwd -P)
        else B=$(cd "$dirP" 2>/dev/null && CDPATH= cd -P "$t" 2>/dev/null && pwd -P); fi
        if [[ -n "$A" && "$A" == "$B" ]]; then dirL=$L; dirP=$A; known=1; else known=0; fi
        ;;
      git)
        git_globals
        case "${w[gi]-}" in
          reset|clean|checkout|switch|restore)
            git_kind
            # With an option that points git elsewhere (-c, --git-dir...) the
            # command is not analysed: a destructive one asks, and a checkout
            # of words is kept with its directory unknown.
            if [[ $gunk == 1 ]]; then
              [[ -n "$kind" && $kind != maybe ]] && gunk_bad=1
              # Whatever it is, it is a git command the hook has not read, for
              # the ones after it; a checkout of words answers for itself.
              [[ $kind == maybe ]] || { other_git=1; continue; }
              gknown=0; gabs=0
            else
              # A word the lexer could not read (`git clean -fd$X`) may be the
              # option that matters: then the text stays in the residue.
              dynopt=0
              if [[ -z "$kind" ]]; then
                case "${w[gi]}" in reset|clean|switch)
                  for a in "${w[@]:gi+1}"; do [[ "$a" == *"$DYN"* ]] && dynopt=1; done ;;
                esac
              fi
              [[ $dynopt == 1 ]] || resid=${resid%"$span"}
              if [[ -z "$kind" ]]; then
                # A branch switch creates nothing uncommitted: local changes
                # are carried as they are, or git refuses. A dry run reads. A
                # reset --soft or --mixed turns commits into uncommitted work.
                case "${w[gi]}" in reset) other_git=1 ;; checkout|switch) refs_git=1 ;; esac
                [[ $dynopt == 1 ]] && other_git=1
                continue
              fi
            fi
            [[ $envbad == 1 ]] && { gknown=0; gabs=0; }
            rec="$kind$US$gknown$US$sure$US$gdir$US$gabs$US$gvia$US$assign$US$ctree$US$other_git$US$refs_git"
            for a in "${cargs[@]}"; do rec+="$US$a"; done
            recs+=("$rec")
            # A checkout of words may turn out to be a branch switch.
            [[ $kind == maybe ]] && refs_git=1 ;;
          # Commands that leave the index and the working tree as they are.
          status|diff|log|show|rev-parse|ls-files|blame|grep|ls-tree|ls-remote|merge-base|describe|rev-list|cat-file|for-each-ref) ;;
          # These too, but they move what a name points at (origin/main,
          # FETCH_HEAD; a branch switch moves HEAD): a restore after one of
          # them takes its content from a tree the hook cannot read now.
          fetch|push|remote) refs_git=1 ;;
          stash)  case "${w[gi+1]-}" in list|show) ;; *) other_git=1 ;; esac ;;
          branch) case "${w[gi+1]-}" in --show-current|--list|-a|-r|-v|-vv|--all|--remotes|'') ;; *) other_git=1 ;; esac ;;
          *) other_git=1 ;;
        esac
        ;;
    esac
  done <<< "$(printf '%s' "$cmd_raw" | strip_heredocs | lex_commands)"

  if [[ $gunk_bad == 1 ]]; then
    GIT_WT_WHY="a destructive git command carries a global option the hook does not follow (-c, --git-dir, --work-tree...)"; return 1
  fi
  if [[ $strict == 1 ]]; then
    # Strict: a substitution can run a command inside a word of a command
    # parsed here, where neither the words nor the residue show it.
    if [[ $unsafe == 1 ]]; then
      GIT_WT_WHY="the command uses command/process substitution or an unterminated quote"; return 1
    fi
    # No form that discards by its text alone may be left in the residue: what
    # the parser did not analyse as a git command in command position. That is
    # the arguments of ssh / bash -c / env / xargs, a comment on a line of its
    # own (a mention there just asks), and the heredoc bodies, which may be fed
    # to an interpreter.
    resid=$(unquote "$resid"$'\n'"$(printf '%s' "$cmd_raw" | strip_heredocs bodies)")
    if grep -qE "$GIT_WT_RE" <<< "$resid"; then
      GIT_WT_WHY="a destructive git form stands outside the git commands the hook analysed: run through another program (ssh, sh -c, a heredoc, xargs, env...) or mentioned in a string"; return 1
    fi
  fi
  # A cd inside a subshell, a compound (if/for/while/case/{ }) or a conditional
  # position may or may not move the git command: the directory is unknown.
  local cd_lost=0
  [[ $cd_seen == 1 && ( $sub_seen == 1 || $compound == 1 || $cond_cd == 1 ) ]] && cd_lost=1

  # One pass over the records before deciding. It settles whether the directory
  # of each is known, and it resolves `git checkout <words>` without `--`: only
  # the repo can say whether a word is a branch or a path. Such a record becomes
  # a plain checkout of the words that are paths, or drops out as a branch switch.
  for rec in "${recs[@]}"; do
    IFS=$US read -ra f <<< "$rec"
    kind=${f[0]}; known=${f[1]}; tree=${f[7]-}; args=("${f[@]:10}")
    # A cd the parser lost does not matter to an absolute -C.
    [[ $cd_lost == 1 && ${f[4]} != 1 ]] && known=0
    # A directory taken from a variable holds only if the assignment certainly ran.
    [[ ${f[5]} == 1 && ( $sub_seen == 1 || $compound == 1 ) ]] && known=0
    if [[ $kind == maybe ]]; then
      kind=checkout; n=${#args[@]}; paths=(); tree=""; first=0; anydyn=0
      for p in "${args[@]}"; do [[ "$p" == *"$DYN"* ]] && anydyn=1; done
      p=${args[0]}
      # The directory to ask: the one git runs in, or, when that is not known
      # for sure, the last one the parser followed. Only if it is a repo.
      local repo=0
      [[ -n "${f[3]}" && $(gq -C "${f[3]}" rev-parse --is-inside-work-tree) == true ]] && repo=1
      if [[ $n -ge 2 ]]; then
        # Two words or more are never a branch switch: paths, after a tree when
        # the first word names one (as git reads it) or is no path of the repo
        # (`-`, A...B, a variable: paths_clean will find it cannot read it).
        if gq -C "${f[3]}" rev-parse --verify --quiet --end-of-options "$p^{tree}" >/dev/null \
           || ! pathlike "${f[3]}" "$p"; then tree=$p; first=1; fi
        paths=("${args[@]:first}")
      elif [[ $anydyn == 1 ]]; then
        # One word the hook cannot read (`git checkout $B`): nearly always a
        # branch. It asks only while the tree it knows has uncommitted changes.
        [[ $known == 1 && -n "$(gq -C "${f[3]}" status --porcelain --untracked-files=no | head -1)" ]] && kind=dynarg
      elif [[ $known != 1 ]] && case "$p" in .|..|./*|../*|/*|:*) true ;; *) false ;; esac; then
        # No directory known for sure, and a word that can only be a path.
        paths=("$p")
      elif [[ $repo == 1 ]]; then
        # One word that names a commit is a branch switch: git itself takes it
        # so even when a path has the same name. Otherwise a path of the repo
        # is a path; with the directory not known for sure it keeps the record,
        # and the unknown directory asks below.
        if [[ "$p" != - ]] && ! gq -C "${f[3]}" rev-parse --verify --quiet --end-of-options "$p^{commit}" >/dev/null \
           && pathlike "${f[3]}" "$p"; then paths=("$p"); fi
      fi
      [[ $kind == checkout && ${#paths[@]} -eq 0 ]] && continue
      args=("${paths[@]}")
    fi
    rec="$kind$US$known$US${f[2]}$US${f[3]}$US${f[4]}$US${f[5]}$US${f[6]}$US$tree$US${f[8]}$US${f[9]}"
    for a in "${args[@]}"; do rec+="$US$a"; done
    nrecs+=("$rec")
  done
  [[ ${#nrecs[@]} -eq 0 ]] && return 0
  # Late: the same, for a line that matched no text form (`git checkout f` with
  # a backtick word).
  if [[ $unsafe == 1 ]]; then
    GIT_WT_WHY="the command uses command/process substitution or an unterminated quote"; return 1
  fi

  for rec in "${nrecs[@]}"; do
    IFS=$US read -ra f <<< "$rec"
    kind=${f[0]}; known=${f[1]}; sure=${f[2]}; dirP=${f[3]}; tree=${f[7]-}; og=${f[8]-}; rg=${f[9]-}; args=("${f[@]:10}")
    [[ $known == 1 ]] || { GIT_WT_WHY="cannot tell which directory the git command runs in"; return 1; }
    if [[ $sure == 1 ]] && is_disposable_dir "$dirP"; then continue; fi
    case "$kind" in
      reset|clean)  GIT_WT_WHY="git $kind outside a disposable tree always asks"; return 1 ;;
      force)        GIT_WT_WHY="git switch -f / --discard-changes outside a disposable tree always asks"; return 1 ;;
      coopt)        GIT_WT_WHY="git checkout ${args[0]-} is not decided on the state of the paths"; return 1 ;;
      dynarg)       GIT_WT_WHY="an argument of git checkout is not a literal and may be a path, and the tree has uncommitted changes"; return 1 ;;
    esac
    [[ ${f[6]} == 1 ]] && { GIT_WT_WHY="an environment assignment precedes git"; return 1; }
    # Only a git command BEFORE this one can change what it would discard;
    # where the order on the line is not the order of execution (a loop, a
    # pipe, `&`), any of them counts.
    [[ $unordered == 1 || $compound == 1 ]] && og=$other_git
    [[ $unordered == 1 || $compound == 1 ]] && rg=$refs_git
    [[ $og == 1 ]] && \
      { GIT_WT_WHY="another git command on the line can change the working tree before this one runs (one before it; or any, when the line has a pipe, & or a compound)"; return 1; }
    paths=()
    if [[ "$kind" == checkout ]]; then
      paths=("${args[@]}")
    else
      local opts_done=0 want_src=0
      for a in "${args[@]}"; do
        if [[ $want_src == 1 ]]; then want_src=0; tree=$a; continue; fi
        if [[ $opts_done == 1 ]]; then paths+=("$a"); continue; fi
        case "$a" in
          --) opts_done=1 ;;
          -s|--source) want_src=1 ;;
          --source=?*) tree=${a#--source=} ;;
          -s?*) tree=${a#-s} ;;
          --staged|--worktree|--quiet) ;;
          -*) [[ "$a" =~ ^-[SWq]+$ ]] || { GIT_WT_WHY="git restore option $a is not analysed"; return 1; } ;;
          *) paths+=("$a") ;;
        esac
      done
    fi
    # After a fetch or a branch switch the tree is not the one the hook reads.
    [[ -n "$tree" && $rg == 1 ]] && tree=$DYN
    paths_clean "$dirP" "$tree" "${paths[@]}" || return 1
  done
  return 0
}

# --- Destructive on non-file state / rare: still force a confirmation ---

# The forms that discard uncommitted work by their text alone, for the text the
# parser does not analyse. gw: a character of a word; gopt: git's global
# options, each with at most one argument word; gap: any words before the one
# that matters. None of them crosses `;`, `&`, `|` or a parenthesis.
gw='[^[:space:];&|()]'
gopt="(-${gw}+[[:space:]]+([^-[:space:];&|()]${gw}*[[:space:]]+)?)*"
gap='([^;&|()]*[[:space:]])?'
gend='([[:space:];&|)]|$)'   # after the last word of a form: `git checkout .; ls`
GIT_WT_RE="git[[:space:]]+${gopt}(reset[[:space:]]+${gap}--(hard|keep|merge)|clean[[:space:]]+${gap}(-[a-zA-Z]*[fdx]|--force)|checkout[[:space:]]+${gap}(--|\\.|--force|-[a-zA-Z]*f[a-zA-Z]*)${gend}|switch[[:space:]]+${gap}(--force|--discard-changes|-[a-zA-Z]*f[a-zA-Z]*)${gend}|restore([[:space:]]|\$))"
# The rule itself reads the parsed commands, not a pattern. This is only the
# cheap test for "is there anything to parse": git and one of the five
# subcommands on a line of the command as bash will read it, with quotes and
# backslash-newline removed (`git "reset" --hard` and `git \<NL> reset --hard`
# are plain resets). A mention in a string gets parsed too, and yields no
# command; whether it asks is the residue's business, see the limits above.
if [[ "$cmd_raw" == *git* ]] && grep -qE 'git[[:space:]]+(.*[[:space:]])?(reset|clean|checkout|switch|restore)([[:space:]]|$)' <<< "$(unquote "$cmd_raw")"; then
  git_strict=0
  echo "$scan" | grep -qE "$GIT_WT_RE" && git_strict=1
  git_wt_ok "$git_strict" || \
    ask "Destructive git command for the working tree (reset --hard / clean -f / checkout of paths or -f / switch --discard-changes / restore): uncommitted changes would be lost. Confirm before proceeding."$'\n'"Not cleared by the state check: $GIT_WT_WHY"
fi

echo "$scan" | grep -qE "${pre}(shred|truncate|mkfs[.a-zA-Z]*)([[:space:]]|\$)" && \
  ask "Destructive command (shred/truncate/mkfs) detected. Confirm before proceeding."

echo "$scan" | grep -qE "${pre}dd[[:space:]]" && \
  ask "'dd' command detected. Check of= and parameters before proceeding."

exit 0
