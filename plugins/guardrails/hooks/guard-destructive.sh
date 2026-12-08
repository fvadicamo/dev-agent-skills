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
strip_heredocs() {
  awk '
  BEGIN{ SQ=sprintf("%c",39); DQ=sprintf("%c",34) }
  {
    line=$0
    if (innh) { t=line; if (dash) sub(/^\t+/,"",t); if (t==delim) innh=0; next }
    if (match(line, /<<-?[ \t]*[^ \t]+/)) {
      p=substr(line,1,RSTART-1); nd=gsub(DQ,"\\&",p)
      p=substr(line,1,RSTART-1); ns=gsub(SQ,"\\&",p)
      third=substr(line,RSTART+2,1)
      if (third!="<" && nd%2==0 && ns%2==0) {
        dash=(third=="-")?1:0
        d=substr(line,RSTART,RLENGTH); sub(/<<-?[ \t]*/,"",d); gsub(/[^A-Za-z0-9_]/,"",d)
        if (d ~ /^[A-Za-z_][A-Za-z0-9_]*$/) { delim=d; innh=1 }
      }
      print line; next
    }
    print line
  }'
}

# mode=clean -> strip comments, keep quoted CONTENT (so rm operands survive).
# mode=scan  -> strip comments, NEUTRALIZE non-interpreter quotes, EXPOSE
#               interpreter-quoted content. Used for all pattern detection.
transform() {
  awk -v mode="$1" '
  BEGIN{ SQ=sprintf("%c",39); DQ=sprintf("%c",34) }
  { buf=buf $0 "\n" }
  END{
    n=length(buf); out=""; word=""; prev=""; pending=0; state=0; q=""; pc=""
    for(i=1;i<=n;i++){
      c=substr(buf,i,1)
      if(state==3){ if(c=="\n"){state=0; out=out c; pc="\n"} continue }
      if(state==0){
        if(c==SQ){ flush(); state=1; q=""; continue }
        if(c==DQ){ flush(); state=2; q=""; continue }
        if(c=="#" && (pc==""||pc==" "||pc=="\t"||pc=="\n"||pc==";"||pc=="|"||pc=="&"||pc=="("||pc=="{")){ flush(); state=3; continue }
        if(c==";"||c=="|"||c=="&"||c=="\n"||c=="("||c==")"||c=="{"||c=="}"||c=="`"){ flush(); out=out c; pending=0; prev=""; pc=c; continue }
        if(c==" "||c=="\t"){ flush(); out=out c; pc=c; continue }
        word=word c; pc=c; continue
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
      if(word=="ssh"||word=="eval"||word=="su"||word=="doas"||word=="runuser") pending=1
      else if(word ~ /^-[A-Za-z]*c$/ && (prev ~ /(^|\/)[a-z]*sh$/ || prev ~ /^\$/)) pending=1
      prev=word; word=""
    }
  }
  function closeq(){
    if(mode=="clean") out=out q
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
  printf '%s' "$cur"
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
  [[ "$operands" -gt 0 && "$outside" -eq 0 ]] && exit 0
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
# A destructive git command runs SILENTLY only when every occurrence on the line
# is provably harmless:
#   - it runs in a DISPOSABLE tree: the repo git will act on (its top level) is
#     under a temp dir or is a Claude Code agent worktree under
#     */.claude/worktrees/<name>/, and no earlier command on the line could have
#     moved the shell unseen; any verb; or
#   - it is `checkout -- <paths>` / `restore [-S|-W|-s <src>] <paths>` with
#     literal paths, and `git diff` + `git diff --cached` are both clean on those
#     paths in the directory the command will actually run in.
# reset --hard/--keep and clean -f outside a disposable tree ALWAYS ask.
# $GUARD_ALLOWED_EXTRA does not make a tree disposable: it says where rm may
# delete, and a scratch area can hold long-lived clones with real work.
# Anything the hook cannot establish falls back to the confirmation: command or
# process substitution, backticks, an unterminated quote; a destructive git run
# by another program (ssh, bash -c, env, xargs, a heredoc fed to bash); a `cd`
# it cannot follow (variable or missing target, conditional position, subshell,
# compound or pipe, a symlink where logical and physical cd disagree, CDPATH,
# eval/source/repeat, `builtin cd`, noglob/nocorrect cd, zsh AUTO_CD, also in
# an if/while/until condition); any word naming GIT_* or CDPATH; an
# env assignment before git; a non-literal path; a path flagged
# assume-unchanged/skip-worktree or under a clean filter (git diff reports those
# clean while checkout still overwrites them); and ANY other git command on the
# line that is not read-only (`git stash pop && git checkout -- f` is clean at
# hook time and still loses the stash).
# Limits, by construction: the state is read BEFORE the command runs, so a
# non-git program earlier on the line that moves pre-existing content into those
# paths (mv of an untracked file), or another session editing them meanwhile, is
# not seen; a manual confirmation at hook time has the same blind spot. And a
# shell function or alias (zoxide's `z`) can change directory unseen: after an
# unknown command the disposable exemption is withdrawn, but the state check
# still runs in the directory the hook believes, so a restore of a path that is
# clean there and dirty where the function landed would pass.

DYN=$'\002'   # sentinel for a word whose value is only known at run time
US=$'\037'

# Split a command into simple commands, quote-aware. One output line per
# simple command: "<separator before it>\037word\037word...". Quotes are
# removed; a word whose value depends on expansion (unquoted/double-quoted $,
# backslash, glob, brace, leading ~) is replaced by DYN. Redirections and their
# targets are dropped. A lone `{`/`}` counts as a separator. Emits SUBSHELL when
# `(` or `)` appears and UNSAFE for $( ... ), backticks, <( >( or an
# unterminated quote.
lex_commands() {
  awk '
  BEGIN{ SQ=sprintf("%c",39); DQ=sprintf("%c",34); US=sprintf("%c",31); DYN=sprintf("%c",2) }
  { buf=buf $0 "\n" }
  function emit(s){ if(nw>0) print cur; cur=s; nw=0 }
  function endword(){
    if(!inword) return
    if(redir) redir=0
    else if(!quoted && (word=="{"||word=="}")) emit(word)
    else { cur=cur US (dyn ? DYN : word); nw++ }
    word=""; inword=0; dyn=0; quoted=0
  }
  END{
    n=length(buf); cur="START"; nw=0; word=""; inword=0; dyn=0; quoted=0; redir=0; st=0
    i=1
    while(i<=n){
      c=substr(buf,i,1); c2=substr(buf,i,2)
      if(st==1){ if(c==SQ) st=0; else { if(c=="\n") dyn=1; word=word c } i++; continue }
      if(st==2){
        if(c==DQ){ st=0; i++; continue }
        if(c2=="$(" || c=="`") unsafe=1
        if(c=="$"||c=="\\"||c=="\n"||c=="`") dyn=1
        word=word c; i++; continue
      }
      if(c==SQ){ st=1; inword=1; quoted=1; i++; continue }
      if(c==DQ){ st=2; inword=1; quoted=1; i++; continue }
      if(c=="\\"){
        if(substr(buf,i+1,1)=="\n"){ i+=2; continue }
        dyn=1; inword=1; word=word substr(buf,i+1,1); i+=2; continue
      }
      if(c=="#" && !inword){ while(i<=n && substr(buf,i,1)!="\n") i++; continue }
      if(c==" "||c=="\t"){ endword(); i++; continue }
      if(c=="<"||c==">"||c2=="&>"){
        if(c2=="<("||c2==">(") unsafe=1
        if(inword && !quoted && !dyn && word ~ /^[0-9]+$/){ word=""; inword=0 } else endword()
        while(i<=n && index("<>&|",substr(buf,i,1))>0) i++
        redir=1; continue
      }
      if(c==";"||c=="&"||c=="|"||c=="\n"||c=="("||c==")"){
        endword()
        if(c2=="&&"||c2=="||"||c2==";;"||c2=="|&"){ s=c2; i+=2 } else { s=c; i++ }
        if(s=="(" || s==")") sub_seen=1
        if(s=="\n") s="NL"
        emit(s); continue
      }
      if(c=="`") unsafe=1
      if(c=="$"){ dyn=1; if(c2=="$(") unsafe=1 }
      if(c=="*"||c=="?"||c=="["||c=="{"||c=="}") dyn=1
      if(c=="~" && !inword) dyn=1
      word=word c; inword=1; i++
    }
    endword(); emit("")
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

# True when none of the given pathspecs carries a change that checkout/restore
# would discard, in the repo at $1.
paths_clean() {
  local dir=$1 p names; shift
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

# 0 = every destructive git command on the line is provably harmless.
# The directory is tracked twice: KNOWN (we can say where git runs) and SURE (no
# command before it could have moved the shell in a way we cannot see, such as
# a shell function or alias). The disposable-tree exemption needs both; the
# state check needs KNOWN only, see the header for the residual.
git_wt_ok() {
  local line sep dirL dirP known=0 sure=1 a t L A B kind rec raw_count s
  local cd_seen=0 sub_seen=0 compound=0 cond_cd=0 prev_cd=0 other_git=0 d_lex=0 assign
  local f w args paths recs=()
  GIT_WT_WHY=""
  # Where the command starts: the session cwd the hook was given, or unknown.
  if [[ -n "$cwd" && -d "$cwd" ]]; then dirL=$(lexnorm "$cwd"); dirP=$(pwd -P); known=1; fi
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    case "$line" in
      UNSAFE) GIT_WT_WHY="the command uses command/process substitution or an unterminated quote"; return 1 ;;
      SUBSHELL) sub_seen=1; continue ;;
    esac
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
    # from here on the repo or the directory is not the one the hook sees.
    # (zsh mirrors CDPATH in the array cdpath.) Any word naming one, not only NAME=value: `read GIT_DIR`, `export GIT_DIR`,
    # `for GIT_DIR in`, `printf -v GIT_DIR` set it too.
    for a in "${w[@]}"; do
      case "$a" in GIT_[A-Za-z_]*|CDPATH*|cdpath*) known=0 ;; esac
    done
    assign=0
    while [[ ${#w[@]} -gt 0 && "${w[0]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do w=("${w[@]:1}"); assign=1; done
    [[ ${#w[@]} -eq 0 ]] && continue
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
        kind=""
        case "${w[1]-}" in
          reset)    [[ "${w[2]-}" == --hard* || "${w[2]-}" == --keep* ]] && kind=reset ;;
          clean)    [[ "${w[2]-}" =~ ^-[a-zA-Z]*[fdx] ]] && kind=clean ;;
          checkout) [[ "${w[2]-}" == -- ]] && kind=checkout ;;
          restore)  kind=restore ;;
        esac
        if [[ -n "$kind" ]]; then
          d_lex=$((d_lex + 1))
          [[ $assign == 1 ]] && kind=envprefixed
          rec="$kind$US$known$US$sure$US$dirP"
          for a in "${w[@]:2}"; do rec+="$US$a"; done
          recs+=("$rec")
        else
          s=1; [[ "${w[1]-}" == --no-pager || "${w[1]-}" == -P ]] && s=2
          case "${w[s]-}" in
            status|diff|log|show|rev-parse|ls-files|blame|grep) ;;
            stash)  case "${w[s+1]-}" in list|show) ;; *) other_git=1 ;; esac ;;
            branch) case "${w[s+1]-}" in --show-current|--list|'') ;; *) other_git=1 ;; esac ;;
            *) other_git=1 ;;
          esac
        fi
        ;;
    esac
  done <<< "$(printf '%s' "$cmd_raw" | strip_heredocs | lex_commands)"

  # Every destructive occurrence in the RAW text must be one this parser
  # analysed in command position. The raw text includes what the parser does
  # not run as a command: heredoc bodies fed to an interpreter, arguments of
  # ssh / bash -c / env / xargs, comments (a mention there just asks).
  # Quotes and backslash-newline are removed first (removed, as the shell does,
  # not turned into a space: `chec\<NL>kout` is `checkout`): the parser counts
  # `git "checkout" --` and a continued `git checkout \<NL> --`, and the raw count
  # must see at least as many, or one such form would balance a hidden one.
  local raw=${cmd_raw//$'\\\n'/}
  raw=${raw//\"/}; raw=${raw//\'/}
  raw_count=$(printf '%s\n' "$raw" | grep -oE "$GIT_WT_RE" | wc -l | tr -d ' ')
  if [[ $raw_count -gt $d_lex ]]; then
    GIT_WT_WHY="a destructive git command is run through another program (ssh, sh -c, a heredoc, xargs, env...)"; return 1
  fi
  # A cd inside a subshell, a compound (if/for/while/case/{ }) or a conditional
  # position may or may not move the git command: the directory is unknown.
  local cd_lost=0
  [[ $cd_seen == 1 && ( $sub_seen == 1 || $compound == 1 || $cond_cd == 1 ) ]] && cd_lost=1

  for rec in "${recs[@]}"; do
    IFS=$US read -ra f <<< "$rec"
    kind=${f[0]}; known=${f[1]}; sure=${f[2]}; dirP=${f[3]}; args=("${f[@]:4}")
    [[ $cd_lost == 1 ]] && known=0
    [[ $known == 1 ]] || { GIT_WT_WHY="cannot tell which directory the git command runs in"; return 1; }
    if [[ $sure == 1 ]] && is_disposable_dir "$dirP"; then continue; fi
    case "$kind" in
      reset|clean)  GIT_WT_WHY="git $kind outside a disposable tree always asks"; return 1 ;;
      envprefixed)  GIT_WT_WHY="an environment assignment precedes git"; return 1 ;;
    esac
    [[ $other_git == 1 ]] && \
      { GIT_WT_WHY="another git command on the line can change the working tree before this one runs"; return 1; }
    paths=()
    if [[ "$kind" == checkout ]]; then
      paths=("${args[@]:1}")
    else
      local opts_done=0 want_src=0
      for a in "${args[@]}"; do
        if [[ $want_src == 1 ]]; then want_src=0; continue; fi
        if [[ $opts_done == 1 ]]; then paths+=("$a"); continue; fi
        case "$a" in
          --) opts_done=1 ;;
          -s|--source) want_src=1 ;;
          -s?*|--source=?*|--staged|--worktree|--quiet) ;;
          -*) [[ "$a" =~ ^-[SWq]+$ ]] || { GIT_WT_WHY="git restore option $a is not analysed"; return 1; } ;;
          *) paths+=("$a") ;;
        esac
      done
    fi
    paths_clean "$dirP" "${paths[@]}" || return 1
  done
  return 0
}

# --- Destructive on non-file state / rare: still force a confirmation ---

GIT_WT_RE='git[[:space:]]+(reset[[:space:]]+--(hard|keep)|clean[[:space:]]+-[a-zA-Z]*[fdx]|checkout[[:space:]]+--[[:space:]]|restore([[:space:]]|$))'
if echo "$scan" | grep -qE "$GIT_WT_RE" && ! git_wt_ok; then
  ask "Destructive git command for the working tree (reset --hard / clean -f / checkout -- / restore): uncommitted changes would be lost. Confirm before proceeding."$'\n'"Not cleared by the state check: $GIT_WT_WHY"
fi

echo "$scan" | grep -qE "${pre}(shred|truncate|mkfs[.a-zA-Z]*)([[:space:]]|\$)" && \
  ask "Destructive command (shred/truncate/mkfs) detected. Confirm before proceeding."

echo "$scan" | grep -qE "${pre}dd[[:space:]]" && \
  ask "'dd' command detected. Check of= and parameters before proceeding."

exit 0
