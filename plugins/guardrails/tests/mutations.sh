#!/usr/bin/env bash
# Mutation bench: proves that the suites can say no. Each mutation removes ONE
# guard from a copy of the hook, runs a suite against the copy, and asserts that
# EXACTLY the expected cases go red: the case written for that guard must fail,
# and every other case must keep passing (a case that passes beside its guard,
# because something earlier short-circuits, shows up here as an unexpected
# survivor).
#
#   bash tests/mutations.sh
#
# Two kinds, for the two kinds of suite:
#   mutate        the git working-tree rule, against git-state.sh (cases by id)
#   mutate_cases  the rules that read the command alone, against cases/*.txt
#                 (cases by their command, one per line)
#
# A mutation whose target string is not found exactly once is itself a failure:
# a mutation that did not apply would "survive" for the wrong reason.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOK="$here/../hooks/guard-destructive.sh"
src=$(cat "$HOOK"; printf x); src=${src%x}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/guard-mutants.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT

# Mutants run MUTATION_JOBS at a time (each run builds its own fixtures), and
# the verdicts are printed at the end, in the order written here.
jobs=${MUTATION_JOBS:-4}; idx=0; running=0
# Writes mutant $idx; 1 when the target is not there exactly once.
apply() {  # name old new
  local name=$1 old=$2 new=$3 rest
  idx=$((idx+1))
  rest=${src#*"$old"}
  if [[ "$rest" == "$src" || "$rest" == *"$old"* ]]; then
    echo "BAD  $name: target not found exactly once" > "$tmp/$idx.res"; return 1
  fi
  # Not ${src/"$old"/"$new"}: bash 3.2 (stock macOS) keeps the quotes of the
  # replacement literally, and bash 5.2 expands & in an unquoted one.
  printf '%s%s%s' "${src%%"$old"*}" "$new" "$rest" > "$tmp/$idx.hook"
}
launched() { running=$((running+1)); if [[ $running -ge $jobs ]]; then wait; running=0; fi; }
mutate() {  # name expected-failing-ids old new
  local name=$1 exp=$2 i
  apply "$name" "$3" "$4" || return
  i=$idx
  {
    raw=$(GUARD_HOOK="$tmp/$i.hook" bash "$here/git-state.sh")
    got=$(printf '%s\n' "$raw" | sed -n 's/^FAIL \([^ ]*\).*/\1/p' | sort | tr '\n' ' ')
    exp=$(printf '%s\n' $exp | sort | tr '\n' ' ')
    if [[ "$raw" == *"got=ERR"* ]]; then printf 'BAD  %-14s the mutant crashed (got=ERR): a broken hook is not a kill\n%s\n' "$name" "$(grep 'got=ERR' <<<"$raw" | head -3)"
    elif [[ "$got" == "$exp" ]]; then printf 'ok   %-14s kills: %s\n' "$name" "$got"
    else printf 'BAD  %-14s expected: %s got: %s\n' "$name" "$exp" "$got"; fi
  } > "$tmp/$i.res" 2>&1 &
  launched
}
# The cases/*.txt tables have no ids: a case is named by its command, as run.sh
# prints it (a newline as " <NL> "). Expected: one command per line.
mutate_cases() {  # name expected-failing-commands old new
  local name=$1 exp=$2 i
  apply "$name" "$3" "$4" || return
  i=$idx
  {
    raw=$(GUARD_HOOK="$tmp/$i.hook" bash "$here/run.sh" "$here"/cases/*.txt)
    got=$(printf '%s\n' "$raw" | sed -n 's/^    exp=[A-Z]* got=[^|]*| //p' | LC_ALL=C sort)
    exp=$(printf '%s\n' "$exp" | sed '/^$/d' | LC_ALL=C sort)
    if [[ "$raw" == *"got=ERR"* ]]; then printf 'BAD  %-14s the mutant crashed (got=ERR): a broken hook is not a kill\n%s\n' "$name" "$(grep 'got=ERR' <<<"$raw" | head -3)"
    elif [[ "$got" == "$exp" ]]; then printf 'ok   %-14s kills %s case(s)\n' "$name" "$(printf '%s\n' "$got" | sed '/^$/d' | wc -l | tr -d ' ')"
    else printf 'BAD  %-14s expected:\n%s\n     got:\n%s\n' "$name" "$exp" "$got"; fi
  } > "$tmp/$i.res" 2>&1 &
  launched
}

# ------------------------------------------------- the rules that read the command
# 1.9.0, an in-scope rm ended the whole hook: put the exit back.
mutate_cases rm-exit 'rm -f /tmp/x.log; dd if=/dev/zero of=/dev/sdz
rm -f build/x.o && git reset --hard
rm -f build/x.o && shred -u secret.key
rm -f build/x.o; truncate -s 0 data.db
rm -f build/x.o; mkfs.xfs /dev/sdz1
rm -f build/x.o; git clean -fdx
rm -rf /srv/scratch/x; dd if=/dev/zero of=/dev/sdz
rm -f /tmp/x; rmdir /etc/foo' \
  '[[ "$operands" -gt 0 && "$outside" -eq 0 ]] && return 0' '[[ "$operands" -gt 0 && "$outside" -eq 0 ]] && exit 0'
# 1.9.0, where a comment opens: put `{` back among the characters before a #.
mutate_cases hash-brace 'echo a{#; rm -rf /etc/x
echo a{#; dd if=/dev/zero of=/dev/sdz
echo a{#; rm -rf /' \
  'pc=="&"||pc=="(")){ flush(); state=3; continue }' 'pc=="&"||pc=="("||pc=="{")){ flush(); state=3; continue }'
mutate_cases hash-escaped 'echo a\ #; rm -rf /etc/x
echo \;#; rm -rf /etc/x
echo \|#; shred -u secret.key
echo a\ \ <NL> #; rm -rf /etc/x' \
  'if(c=="#" && !pe && pb==0' 'if(c=="#" && pb==0'
#     a continuation inside a word leaves the previous character alone...
mutate_cases hash-cont 'echo a\ <NL> #; rm -rf /etc/x' \
  'pesc=pe; i++; continue' 'pesc=pe; pc="\n"; i++; continue'
#     ...carries over whether that character was escaped...
mutate_cases hash-carry 'echo a\ \ <NL> #; rm -rf /etc/x' \
  'prev=""; pesc=pe; i++; continue' 'prev=""; i++; continue'
#     ...and between words it is not an escaped newline
mutate_cases hash-cont-off 'ls \ <NL> # rm -rf /etc/x' \
  'if(substr(buf,i+1,1)=="\n"){
            # Line continuation: bash removes' 'if(0){
            # Line continuation: bash removes'
#     a # that is not a comment must survive the second pass of the fixpoint
mutate_cases hash-quote 'nix build "$flake"#pkg && rm -rf /etc/x
echo '"''"'#; rm -rf /etc/x
echo "a"#1; rm -rf /' \
  'word=word (c=="#" ? H : c); pc=c; continue' 'word=word c; pc=c; continue'
mutate_cases hash-data 'rm -f /tmp/a '"'"'#x'"'"'; rm -rf /etc/x
rm /tmp/a '"'"'#'"'"' /etc/x' \
  'if(!pending) gsub(/#/,H,q); ' ''
mutate_cases hash-param 'echo ${x%% #*}; rm -rf /etc/x
l=${l%% #*}; dd if=/dev/zero of=/dev/sdz' \
  '&& pb==0 && !inbb &&' '&& !inbb &&'
mutate_cases hash-bracket '[[ $l =~ ^[[:space:]]*(#|$) ]] && continue; rm -rf /etc/x' \
  '&& pb==0 && !inbb &&' '&& pb==0 &&'
#     ${#x} is held twice, by `{` out of the list and by the ${ } counter: only
#     with both gone do the two everyday cases go red
mutate_cases hash-len 'echo a{#; rm -rf /etc/x
echo a{#; dd if=/dev/zero of=/dev/sdz
echo a{#; rm -rf /
echo ${#x}; rm -rf /etc/x
n=${#files[@]}; rm -rf /etc/x
echo ${x%% #*}; rm -rf /etc/x
l=${l%% #*}; dd if=/dev/zero of=/dev/sdz' \
  '&& pb==0 && !inbb && (pc==""||pc==" "||pc=="\t"||pc=="\n"||pc==";"||pc=="|"||pc=="&"||pc=="("))' '&& !inbb && (pc==""||pc==" "||pc=="\t"||pc=="\n"||pc==";"||pc=="|"||pc=="&"||pc=="("||pc=="{"))'
#     ...and both close again: a comment after them is a comment
mutate_cases hash-param-end 'echo ${x} # rm -rf /etc/x' \
  'else if(c=="}" && pb>0) pb--' ''
mutate_cases hash-brkt-end '[[ -f f ]] # rm -rf /etc/x' \
  'else if(word=="]]") inbb=0' ''
#     the placeholder becomes a # again before the operands are judged
mutate_cases hash-back "rm -rf '/srv/#s/x'" \
  'printf '"'"'%s'"'"' "${cur//$h/$hash}"' 'printf '"'"'%s'"'"' "$cur"'

# ------------------------------------------------- the git working-tree rule
mutate state-wt    "c5 c6a c6b c11b c42b c51c c51d c52 c55a c58a c58c c61a c61b c61e c63b c72a c72b" \
  'if ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet' 'if false && ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --quiet'
mutate state-index "c8" \
  'if ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --cached' 'if false && ! GIT_OPTIONAL_LOCKS=0 git -C "$dir" diff --cached'
mutate state-off   "c5 c6a c6b c8 c11b c9 c15 c33 c42b c51c c51d c52 c55a c58a c58c c59a c59b c59c c59d c59f c59f2 c59f3 c59g c59g2 c59g3 c59g4 c59h c59i c59i2 c59i3 c59k c61a c61b c61e c63b c70 c71a c71b c71c c71d c72a c72b" \
  'paths_clean "$dirP" "$tree" "${paths[@]}" || return 1' ':'
mutate verb        "c7a c7b c27 c28 c35 c41 c42 c50 c60a c60b c60c c60m c60n c60o c60p c60p2 c60p3 c60p4 c60q c60s c60s2 c60s3 c60s4 c60s5 c60s8 c61h" \
  'reset|clean)  GIT_WT_WHY="git $kind outside a disposable tree always asks"; return 1 ;;' 'reset|clean) continue ;;'
mutate disposable  "c2 c3 c3b c47 c61g" \
  'if [[ $sure == 1 ]] && is_disposable_dir "$dirP"; then continue; fi' ':'
mutate toplevel    "c27" \
  'top=$(GIT_OPTIONAL_LOCKS=0 git -C "$1" rev-parse --show-toplevel 2>/dev/null) || top=$1' 'top=$1'
mutate sure        "c35 c41 c42 c50" \
  'if [[ $sure == 1 ]] && is_disposable_dir' 'if [[ $sure == $sure ]] && is_disposable_dir'
mutate assume      "c9" \
  "grep -q '^[a-zS]'" "grep -q '^NO-MATCH'"
mutate filter      "c33" \
  "awk 'NR%3==0 && \$0!=\"unspecified\"{f=1} END{exit !f}'" "awk 'END{exit 1}'"
mutate subshell    "c12b" \
  '$cd_seen == 1 && ( $sub_seen == 1 ||' '$cd_seen == 1 && ( $sub_seen == 99 ||'
mutate compound    "c19" \
  '$compound == 1 || $cond_cd' '$compound == 99 || $cond_cd'
mutate cd-before   "c18" \
  "case \"\$sep\" in START|';'|NL) ;; *) cond_cd=1 ;; esac" ':'
mutate cd-after    "c17 c20" \
  "case \"\$sep\" in ';'|NL|'&&') ;; *) cond_cd=1 ;; esac" ':'
mutate cd-exists   "c30" \
  'if [[ -n "$A" && "$A" == "$B" ]]; then dirL=$L; dirP=$A; known=1; else known=0; fi' 'dirL=$L; dirP=$L; known=1'
mutate cd-logical  "c30" \
  '[[ -n "$A" && "$A" == "$B" ]]' '[[ -n "$A" ]]'
mutate lexical     "c29" \
  'L=$(lexnorm "$dirL/$t")' 'L=$(lexnorm "$dirP/$t")'
mutate git-vars    "c31 c32 c45 c49 c62c c62c2 c62d" \
  'GIT_[A-Za-z_]*|CDPATH*|cdpath*) envbad=1 ;;' 'NO-MATCH) envbad=1 ;;'
mutate builtin-cd  "c21" \
  'case "${w[1]-}" in cd|pushd|popd|chdir) cd_seen=1; known=0; continue ;; esac ;;' ': ;;'
mutate auto-cd     "c22" \
  'if [[ "${w[0]}" != *"$DYN"* ]] && {' 'if false && {'
mutate eval        "c34b" \
  'eval|repeat) cd_seen=1; known=0; continue ;;' 'NO-MATCH) ;;'
mutate source      "c23b" \
  '      source|.)' '      NO-MATCH)'
mutate literal     "c15 c59g2" \
  '[[ -z "$p" || "$p" == *"$DYN"* ]] &&' '[[ -z "$p" ]] &&'
mutate if-cond     "c38 c39 c40 c41" \
  'if|while|until) compound=1; w=("${w[@]:1}") ;;' 'if|while|until) compound=1; break ;;'
mutate precommand  "c42b" \
  'noglob|nocorrect) w=("${w[@]:1}") ;;' 'NO-MATCH) ;;'
mutate var-names   "c45" \
  'GIT_[A-Za-z_]*|CDPATH*|cdpath*) envbad=1 ;;' 'GIT_[A-Za-z_]*=*|CDPATH=*|cdpath*) envbad=1 ;;'
mutate venv        "c46" \
  '*/bin/activate|bin/activate) [[ ${#w[@]} -eq 2 ]] && { sure=0; continue; } ;;' 'NO-MATCH) ;;'
mutate venv-sure   "c50" \
  '&& { sure=0; continue; } ;;' '&& continue ;;'
mutate zsh-cdpath  "c49" \
  'CDPATH*|cdpath*) envbad=1' 'CDPATH*) envbad=1'
mutate env-prefix  "c67" \
  '[[ ${f[6]} == 1 ]] && {' 'false && {'
mutate safe-words  "c47" \
  '|sleep|wait|export|unset|set) ;;' '|sleep|wait) ;;'

# --- a substitution the parser cannot read: the flag, and each of its two readers
mutate unsafe      "c24 c68a c68b" \
  'UNSAFE) unsafe=1; continue ;;' 'UNSAFE) continue ;;'
mutate unsafe-text "c68b" \
  '    if [[ $unsafe == 1 ]]; then
      GIT_WT_WHY="the command uses command/process substitution or an unterminated quote"; return 1
    fi
    # No form' '    # No form'
mutate unsafe-late "c68a" \
  '  # a backtick word).
  if [[ $unsafe == 1 ]]; then' '  # a backtick word).
  if false; then'

# --- another git command on the line: which ones count, and when
mutate other-git   "c10 c60u4 c69d c69e c69f c69g c69h c69i" \
  '[[ $og == 1 ]] && \' '[[ $og == 99 ]] && \'
mutate og-order    "c69a" \
  '[[ $unordered == 1 || $compound == 1 ]] && og=$other_git' 'og=$other_git'
mutate og-pipe     "c69g c69h" \
  "case \"\$sep\" in '|'|'|&'|'&') unordered=1 ;; esac" ':'
mutate og-loop     "c69i" \
  '[[ $unordered == 1 || $compound == 1 ]] && og=$other_git' '[[ $unordered == 1 ]] && og=$other_git'
mutate og-fetch    "c69b" \
  'fetch|push|remote) refs_git=1 ;;' 'fetch|push|remote) other_git=1 ;;'
mutate og-switch   "c69c" \
  'case "${w[gi]}" in reset) other_git=1 ;; checkout|switch) refs_git=1 ;; esac' 'other_git=1'
mutate og-reset    "c69d" \
  'case "${w[gi]}" in reset) other_git=1 ;; checkout|switch) refs_git=1 ;; esac' 'case "${w[gi]}" in checkout|switch) refs_git=1 ;; esac'
mutate og-dynopt   "c60u4" \
  '[[ $dynopt == 1 ]] && other_git=1' ':'
#     a fetch or a branch switch before a restore from a tree: each place that
#     records one, and the one that reads it
mutate rg-read     "c71a c71b c71c c71d" \
  '[[ -n "$tree" && $rg == 1 ]] && tree=$DYN' ':'
mutate rg-fetch    "c71a c71d" \
  'fetch|push|remote) refs_git=1 ;;' 'fetch|push|remote) ;;'
mutate rg-switch   "c71b" \
  'case "${w[gi]}" in reset) other_git=1 ;; checkout|switch) refs_git=1 ;; esac' 'case "${w[gi]}" in reset) other_git=1 ;; esac'
mutate rg-words    "c71c" \
  '[[ $kind == maybe ]] && refs_git=1 ;;' ';;'
mutate rg-loop     "c71d" \
  '[[ $unordered == 1 || $compound == 1 ]] && rg=$refs_git' ':'
mutate og-gunk     "c69e" \
  '[[ $kind == maybe ]] || { other_git=1; continue; }' '[[ $kind == maybe ]] || continue'
mutate og-branch   "c69f" \
  "--show-current|--list|-a|-r|-v|-vv|--all|--remotes|'') ;; *) other_git=1 ;; esac ;;" "--show-current|--list|-a|-r|-v|-vv|--all|--remotes|'') ;; esac ;;"

# --- the residue, what the parser did not analyse as a git command
mutate residue     "c13 c25 c26 c43 c44 c48 c60u c60u2 c64a c64b c65a c65b c65c c65d c65e c65f c65g c65h c65h2 c65i c65j c65k c65l c65m c65n c65o c65p c66b" \
  'if grep -qE "$GIT_WT_RE" <<< "$resid"; then' 'if false; then'
mutate res-heredoc "c26 c44" \
  'resid=$(unquote "$resid"$'"'"'\n'"'"'"$(printf '"'"'%s'"'"' "$cmd_raw" | strip_heredocs bodies)")' 'resid=$(unquote "$resid")'
mutate res-dynopt  "c60u c60u2" \
  '[[ $dynopt == 1 ]] || resid=${resid%"$span"}' 'resid=${resid%"$span"}'
#     the text is read as bash will read it, in the residue and in the test for
#     "is there anything to parse"
mutate unq-cont    "c60o c65b" \
  's=${s//$'"'"'\\\n'"'"'/}' ':'
mutate unq-quotes  "c60m c62a2 c65a c65c c65i" \
  's=${s//\"/}; s=${s//\'"'"'/}' ':'
#     each form of the text pattern
mutate re-restore  "c65f" \
  '|restore([[:space:]]|\$))"' ')"'
mutate re-clean    "c60u c65g c65k" \
  'clean[[:space:]]+${gap}(-[a-zA-Z]*[fdx]|--force)|' ''
mutate re-keep     "c65h c65h2" \
  '--(hard|keep|merge)' '--(hard)'
mutate re-co-f     "c65i" \
  '(--|\\.|--force|-[a-zA-Z]*f[a-zA-Z]*)${gend}|switch' '(--|\\.)${gend}|switch'
mutate re-end      "c65o c65p" \
  "gend='([[:space:];&|)]|\$)'" "gend='([[:space:]]|\$)'"
mutate re-orphan   "c66b" \
  'else if(sp ~ /[^ \t]/) print "ORPHAN" XS sp' ''
mutate re-switch   "c65j c65m c65p" \
  '(--force|--discard-changes|-[a-zA-Z]*f[a-zA-Z]*)' '(--discard-changes)'
mutate re-gap-rs   "c65d" \
  'reset[[:space:]]+${gap}--' 'reset[[:space:]]+--'
mutate re-gap-cl   "c65k" \
  'clean[[:space:]]+${gap}(' 'clean[[:space:]]+('
mutate re-gap-co   "c65l" \
  'checkout[[:space:]]+${gap}(' 'checkout[[:space:]]+('
mutate re-gap-sw   "c65m" \
  'switch[[:space:]]+${gap}(' 'switch[[:space:]]+('
mutate re-gopt     "c65d c65n" \
  'GIT_WT_RE="git[[:space:]]+${gopt}(reset' 'GIT_WT_RE="git[[:space:]]+(reset'
mutate re-brace    "c65n" \
  "gw='[^[:space:];&|()]'" "gw='[^[:space:];&|(){}]'"

# --- which git commands discard, with the option anywhere
mutate co-words    "c51c c51d c52 c55a c56a c57a c57a2 c57a3 c57a4 c57c c57e c57f c57g c59d c59g c59g2 c59g3 c59g4 c61b c62b2 c62c2 c68a c70 c72a c72b" \
  'elif [[ ${#pos[@]} -gt 0 && $nb == 0 ]]; then kind=maybe; cargs=("${pos[@]}")' 'elif false; then :'
#     with a new branch or --detach the word left is no path: the reader, and
#     each option that says so
mutate co-nb       "c53j c53k c53m c53n c53o c53p" \
  'elif [[ ${#pos[@]} -gt 0 && $nb == 0 ]]; then kind=maybe' 'elif [[ ${#pos[@]} -gt 0 ]]; then kind=maybe'
mutate nb-b        "c53j c53k c53m" \
  'b|B) nb=1; break ;;' 'b|B) break ;;'
mutate nb-detach   "c53f c53n" \
  '--detach|--orphan) nb=1 ;;' '--orphan) nb=1 ;;'
mutate nb-d        "c53o" \
  '                d) nb=1 ;;' '                d) ;;'
mutate nb-orphan   "c53p" \
  '--detach|--orphan) nb=1 ;;' '--detach) nb=1 ;;'
mutate co-nothing  "c58f c58g" \
  'if [[ ${#cargs[@]} -gt 0 ]]; then kind=checkout; ctree=${pos[0]-}; fi' 'kind=checkout; ctree=${pos[0]-}'
mutate co-quiet    "c53b c53d c53k c53o c58b c61d c69c2" \
  'q|t|l) ;;' 't|l) ;;'
mutate co-newname  "c53l" \
  'b|B) nb=1; break ;;' 'b|B) nb=1 ;;'
mutate co-opt      "c58h c58i c58k c60d c60d2 c60e" \
  'if   [[ -n "$opt" ]]; then kind=coopt; cargs=("$opt")' 'if   false; then :'
mutate co-submod   "c58k" \
  '--track=*|--no-track|--guess|--no-guess) ;;' '--track=*|--no-track|--guess|--no-guess|--recurse-submodules) ;;'
mutate sw-force    "c60f c60g2 c60r" \
  '--di*|--f|--fo|--for|--forc|--force) kind=force ;;' 'NO-MATCH) ;;'
mutate sw-prefix   "c60r" \
  '--di*|--f|--fo|--for|--forc|--force) kind=force ;;' '--discard-changes|--force) kind=force ;;'
mutate sw-force2   "c60g" \
  '                f) kind=force ;;' '                f) ;;'
mutate sw-newname  "c60t" \
  'c|C) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)); break ;;' 'c|C) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)) ;;'
mutate force-asks  "c60f c60g c60g2 c60r" \
  'force)        GIT_WT_WHY="git switch -f / --discard-changes outside a disposable tree always asks"; return 1 ;;' 'force) continue ;;'
mutate rs-prefix   "c60p c60p4" \
  '--h*|--k*|--me*) kind=reset ;;' '--hard|--k*|--me*) kind=reset ;;'
mutate rs-keep     "c60p2" \
  '--h*|--k*|--me*) kind=reset ;;' '--h*|--me*) kind=reset ;;'
mutate rs-merge    "c60p3" \
  '--h*|--k*|--me*) kind=reset ;;' '--h*|--k*) kind=reset ;;'
mutate clean-force "c60b c60q" \
  '--f*) del=1 ;;' 'NO-MATCH) ;;'
mutate clean-dry   "c60k c60l c60s6" \
  'n) dry=1 ;;' 'n) ;;'
mutate clean-dry2  "c60s7" \
  '--d*) dry=1 ;;' 'NO-MATCH) ;;'
mutate clean-nodry "c60s4" \
  '--no-d*) dry=0 ;;' 'NO-MATCH) ;;'
mutate clean-e     "c60s" \
  'e) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)); break ;;' 'e) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)) ;;'
mutate clean-e2    "c60s2" \
  'e) [[ $k -eq $((${#a}-1)) ]] && i=$((i+1)); break ;;' 'e) break ;;'
mutate clean-excl  "c60s3" \
  '--e*) i=$((i+1)) ;;' '--e*) ;;'
mutate clean-excl2 "c60s8" \
  '          --e*=*) ;;                              # --exclude=<pattern>
' ''
mutate clean-dd    "c60s5" \
  '          --) break ;;
          --no-d*) dry=0 ;;' '          --no-d*) dry=0 ;;'

# --- `git checkout <words>`, what the repo says the words are
mutate commit-word "c54" \
  'if [[ "$p" != - ]] && ! gq -C "${f[3]}" rev-parse --verify --quiet --end-of-options "$p^{commit}" >/dev/null \' 'if [[ "$p" != - ]] \'
mutate tree-word   "c59d c59g c59g3" \
  '|| ! pathlike "${f[3]}" "$p"; then tree=$p; first=1; fi' '|| ! pathlike "${f[3]}" "$p"; then :; fi'
mutate tree-unread "c59g3" \
  '        if gq -C "${f[3]}" rev-parse --verify --quiet --end-of-options "$p^{tree}" >/dev/null \
           || ! pathlike "${f[3]}" "$p"; then tree=$p; first=1; fi' '        if gq -C "${f[3]}" rev-parse --verify --quiet --end-of-options "$p^{tree}" >/dev/null; then tree=$p; first=1; fi'
mutate path-index  "c51c c51d c52 c57c c57e c57g c61b c62c2 c70 c72a c72b" \
  '[[ -n "$(gq -C "$1" ls-files -- "$2" | head -1)" ]]' 'false'
mutate dyn-word    "c56a" \
  '[[ $known == 1 && -n "$(gq -C "${f[3]}" status --porcelain --untracked-files=no | head -1)" ]] && kind=dynarg' ':'
mutate path-shaped "c57a2 c57a3 c57a4" \
  'case "$p" in .|..|./*|../*|/*|:*) true ;; *) false ;; esac; then' 'false; then'
mutate path-shape2 "c57a3 c57a4" \
  'case "$p" in .|..|./*|../*|/*|:*) true ;; *) false ;; esac; then' 'case "$p" in .|./*) true ;; *) false ;; esac; then'
mutate last-dir    "c57c c57e c57g c62c2" \
  '&& pathlike "${f[3]}" "$p"; then paths=("$p"); fi' '&& [[ $known == 1 ]] && pathlike "${f[3]}" "$p"; then paths=("$p"); fi'

# --- a tree as the source overwrites untracked files too
mutate untracked   "c59a c59b c59c c59d c59f c59f2 c59f3 c59g c59g3 c59g4 c59h c59k c71a c71b c71c c71d" \
  '    if [[ -n "$(gq -C "$dir" ls-files --others -- "$@" | head -1)" ]]; then' '    if false; then'
mutate untr-tree   "c59e" \
  '[[ -n "$names" ]] && { GIT_WT_WHY="untracked files would be overwritten' 'true && { GIT_WT_WHY="untracked files would be overwritten'
mutate untr-unread "c59f c59f2 c59f3 c59g3 c59g4 c71a c71b c71c c71d" \
  'if ! gq -C "$dir" rev-parse --verify --quiet --end-of-options "$tree^{tree}" >/dev/null; then' 'if false; then'
mutate untr-parent "c59h" \
  "| awk '{ print \"f \" \$0; p=\$0; while (match(p, /\\/[^\\/]*\$/)) { p=substr(p,1,RSTART-1); if (p==\"\") break; print \"d \" p } }' \\" "| awk '{ print \"f \" \$0 }' \\"
mutate untr-dir    "c59k" \
  '$1=="blob" || $1=="commit" || ($1=="tree" && $2=="f")' '$1=="blob" || $1=="commit"'
mutate untr-file   "c59i c59i2 c59i3" \
  '[[ -n "$a" && -e "$top" && ! -d "$top" ]] && {' 'false && {'
mutate untr-up     "c59i2" \
  'while [[ "$a" == */* ]]; do' 'while [[ "$a" == */* && "$a" == "$p" ]]; do'
mutate untr-abs    "c59i3" \
  'case "$a" in /*) top=$a ;; *) top=$dir/$a ;; esac' 'top=$dir/$a'
mutate restore-s   "c59b c71b" \
  'if [[ $want_src == 1 ]]; then want_src=0; tree=$a; continue; fi' 'if [[ $want_src == 1 ]]; then want_src=0; continue; fi'
mutate restore-s2  "c59c" \
  '--source=?*) tree=${a#--source=} ;;' '--source=?*) ;;'
mutate restore-opt "c58j" \
  '-*) [[ "$a" =~ ^-[SWq]+$ ]] || {' '-*) true || {'

# --- global options
mutate dash-c      "c61a c61b c61c c61d c61g c61h c61i c63a c63b c63c" \
  'if [[ -n "$nd" ]]; then gdir=$nd; gknown=1; else gknown=0; gabs=0; fi' 'if [[ -n "$nd" ]]; then gknown=1; else gknown=0; gabs=0; fi'
mutate dash-c-gone "c61f" \
  'if [[ -n "$nd" ]]; then gdir=$nd; gknown=1; else gknown=0; gabs=0; fi' 'if [[ -n "$nd" ]]; then gdir=$nd; gknown=1; fi'
mutate dash-c-abs  "c61i" \
  '[[ -n "$nd" ]] && gabs=1' ':'
mutate dash-c-rel  "c61f2" \
  'elif [[ $gknown == 1 ]]; then nd=' 'elif true; then nd='
mutate dash-c-var  "c63i" \
  '[[ -n "$t" ]] || { gknown=0; gabs=0; continue; }' '[[ -n "$t" ]] || continue'
mutate no-pager    "c61e2" \
  '--no-pager|-P|-p|--paginate|--no-optional-locks) gi=$((gi+1)) ;;' 'NO-MATCH) ;;'
mutate gopt-arg    "c62a c62a2 c62b2" \
  '-c|--git-dir|--work-tree|--namespace|--config-env|--attr-source|--super-prefix) gunk=1; gi=$((gi+2)) ;;' '-c|--git-dir|--work-tree|--namespace|--config-env|--attr-source|--super-prefix) gi=$((gi+2)) ;;'
mutate gopt-other  "c62b" \
  '-*) gunk=1; gi=$((gi+1)) ;;' '-*) gi=$((gi+1)) ;;'
mutate gopt-bad    "c62a2" \
  '[[ -n "$kind" && $kind != maybe ]] && gunk_bad=1' ':'
mutate gopt-words  "c62b2" \
  '[[ $kind == maybe ]] || { other_git=1; continue; }
              gknown=0; gabs=0' '[[ $kind == maybe ]] || { other_git=1; continue; }'
mutate env-sticky  "c31 c32 c45 c49 c62c c62c2 c62d" \
  '[[ $envbad == 1 ]] && { gknown=0; gabs=0; }' ':'
#     -C $NAME
mutate var-own     "c63d c63e" \
  '    if [[ ${#w[@]} -eq 0 ]]; then
      case "$sep" in START' '    for a in "${asg[@]}"; do assigned+="$US$a"; done
    if [[ ${#w[@]} -eq 0 ]]; then
      case "$sep" in START'
mutate var-cond    "c63e" \
  "case \"\$sep\" in START|';'|NL) for a in" 'case "$sep" in *) for a in'
mutate var-gate    "c63f" \
  '[[ -n "$sv" && "$sv" == "$val" ]] && printf' '[[ -n "$val" ]] && printf'
mutate var-ran     "c63g c63h" \
  '[[ ${f[5]} == 1 && ( $sub_seen == 1 || $compound == 1 ) ]] && known=0' ':'
mutate var-suffix  "c63j" \
  "case \"\$suf\" in ''|/*) ;; *) return 0 ;; esac" ':'

# --- the parser opens a comment where transform does
mutate lex-param   "c72a" \
  '!inword && lpb==0 && !lbb' '!inword && !lbb'
mutate lex-bracket "c72b" \
  '!inword && lpb==0 && !lbb' '!inword && lpb==0'

wait
i=1; ok=0; bad=0
while [[ $i -le $idx ]]; do
  cat "$tmp/$i.res"
  if grep -q '^ok ' "$tmp/$i.res"; then ok=$((ok+1)); else bad=$((bad+1)); fi
  i=$((i+1))
done
echo "mutations.sh  killed-as-expected=$ok  wrong=$bad"
[[ $bad -eq 0 ]]
