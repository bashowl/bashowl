# engine.bash - works out what a command line would do, without running it.
#
# This runs in a throwaway copy of your shell. The plugin has already split the line into OWL_TOK, and
# "bashowl expand WORD" fills the array reply with what bash would turn that word into.
# The rule that matters most: when unsure, say "no preview". A wrong preview is worse than none.

# The plugin also says where this file is, in OWL_HOME, and which commands have a rule, in OWL_COMMANDS: /cp/mv/rm/
[[ $BASHOWL_LIMIT =~ ^[1-9][0-9]{0,8}$ ]] || BASHOWL_LIMIT=5000      # stop counting after this many files

# ---- 1. Reading words -----------------------------------------------------------------------------

# Expands one word into reply. Sets why and fails when that is not possible. With a second word, the number of names before this one,
# a list that gets too long is cut, and names is set.
_owl_expand() {
  reply=(); bashowl expand "$@"
  case $? in
    0) return 0 ;; 2) why=quiet ;;                                    # a quote is still open: wait for more
    3) why="${1:0:30} is not set, so bash will stop (set -u is on)" ;;
    *) why="${1:0:30} is only known once it runs" ;;
  esac
  return 1
}

# Fills args and flags from the words of a command.
_owl_words() {
  local w r only=; args=() flags=()
  for w in "$@"; do
    _owl_expand "$w" || return
    for r in "${reply[@]}"; do
      if [[ $only ]]; then args+=("$r")
      elif [[ $r == -- ]]; then only=1
      elif [[ $r == -?* ]]; then flags+=("$r")
      else args+=("$r"); fi
    done
  done
}

# _owl_has x long : was the option -x, or --long, given?
_owl_has() {
  local f
  for f in "${flags[@]}"; do
    if [[ $f == --* ]]; then [[ -n $2 && ( $f == --$2 || $f == --$2=* ) ]] && return 0
    elif [[ -n $1 && $f == -*$1* ]]; then return 0; fi
  done
  return 1
}

# _owl_only letters long-options unsupported : gives up when there is an option we do not model.
_owl_only() {
  local f t
  for f in "${flags[@]}"; do
    if [[ $f == --* ]]; then [[ "|$2|" == *"|${f%%=*}|"* ]] || { why="${f%%=*} is not covered yet"; return 1; }
    else
      t=${f#-}; [[ $1 ]] && t=${t//[$1]/}; [[ -z $t ]] && continue
      if [[ $3 && $t == *[$3]* ]]; then why="$f is not covered yet"; else _owl_fails "$cmd stops with an error: it reads $f as an option"; fi
      return 1
    fi
  done
}

# _owl_options SHORT LONG words... : reads options the way getopt does, for commands where an option takes a word with it. The words are
# already expanded. SHORT is as in getopt, "cm:v". LONG names the letter each long option stands for, "mode/m: verbose/v context/Z::".
# opts gets the letters in the order they were given, val[x] the word that came with x, and args the rest.
_owl_options() {
  local s=$1 l=$2 w f k h only= need=; shift 2; args=() opts= val=()
  for w in "$@"; do
    if [[ $need ]]; then val[$need]=$w need=
    elif [[ $only || $w != -?* ]]; then args+=("$w")
    elif [[ $w == -- ]]; then only=1
    elif [[ $w == --* ]]; then
      f=${w%%=*} k= h=; for h in $l help/- version/-; do                 # a long option may be cut short, as long as only one fits
        [[ --$h == "$f"/* ]] && { k=${h##*/}; break; }
        [[ --$h == "$f"* ]] && { [[ $k && $k != "${h##*/}" ]] && { k='!'; break; }; k=${h##*/}; }
      done
      case $k in
        '' | '!') _owl_fails "$cmd stops with an error: it reads $w as an option"; return 1 ;;
        -) last=ok; return 1 ;;                                          # --help and --version only print
        ?::) val[${k:0:1}]= ; [[ $w == *=* ]] && val[${k:0:1}]=${w#*=} ;;
        ?:) if [[ $w == *=* ]]; then val[${k:0:1}]=${w#*=}; else need=${k:0:1}; fi ;;
        *) [[ $w == *=* ]] && { _owl_fails "$cmd stops with an error: ${w%%=*} takes no value"; return 1; } ;;
      esac
      opts+=${k:0:1}
    else
      for (( f = 1; f < ${#w}; f++ )); do
        k=${w:f:1}
        if [[ $s != *"$k"* || $k == : ]]; then _owl_fails "$cmd stops with an error: it reads $w as an option"; return 1; fi
        opts+=$k; [[ $s == *"$k:"* ]] || continue
        if [[ ${w:f+1} ]]; then val[$k]=${w:f+1}; else need=$k; fi; break
      done
    fi
  done
  [[ ! $need ]] || { _owl_fails "$cmd stops with an error: -$need needs a word after it"; return 1; }
}
_owl_twice() { # letter : for an option whose every word is checked, while only the last one counts
  [[ ${opts//[!$1]/} == ??* ]] && why="the same option twice is not covered yet"
}
# Expands all words into reply. Of a wildcard that fits more names than we count it keeps only the first, unless one could be an option.
_owl_all() {
  local w all=() IFS=/
  for w in "$@"; do
    _owl_expand "$w" || return
    if (( ${#reply[@]} > BASHOWL_LIMIT )) && [[ "/${reply[*]}" != */-* ]]; then reply=("${reply[@]:0:BASHOWL_LIMIT+1}"); fi
    all+=("${reply[@]}")
  done
  reply=("${all[@]}")
}

_owl_enough() { # looks at no more names than we count
  (( ${#args[@]} > BASHOWL_LIMIT )) && { args=("${args[@]:0:BASHOWL_LIMIT}"); more=1 last=maybe; }
}
# Reads options the way getopt_long does, for commands that take values. Each word of the first argument is LETTERS/LONG:
# "f/force S:/suffix: u/update:: i/ /debug". One : means that a value must follow, two that it can, after =.
# flags gets the long name, as in --suffix=.bak, or the letter where there is no long one. args gets everything else.
_owl_getopt() {
  local spec=$1 o w l v r=() i hit only= exact; shift; args=() flags=()
  for w in "$@"; do
    _owl_expand "$w" ${#r[@]} || return
    # more than 1500 names, one by one, would take longer than a person waits, so bashowl expand has cut the list and set names.
    # rm takes its names in order, so the first 500 are right whatever follows. Of the rest, only options and the folders that matter most count
    [[ $names && $cmd != rm ]] && { why="more than 1500 names are too many to check one by one"; return 1; }
    r+=("${reply[@]}")
  done
  for (( i = 0; i < ${#r[@]}; i++ )); do
    w=${r[i]}
    if [[ $only || $w != -?* ]]; then args+=("$w"); continue; elif [[ $w == -- ]]; then only=1; continue; fi
    if [[ $w == --* ]]; then
      w=${w#--} v=; [[ $w == *=* ]] && v="=${w#*=}"; w=${w%%=*} hit=() exact=
      [[ $w ]] && for o in $spec help version; do
        o=${o#*/}; l=${o%%:*}; [[ $o && $l == "$w" ]] && hit=("$o") && break; [[ $o && $l == "$w"* ]] && hit+=("$o")
      done
      if (( ${#hit[@]} > 1 )); then why="--$w could be short for several options"; return 1; fi
      o=${hit[0]}; l=${o%%:*}
      if [[ ! $o || ( $v && $o != *: ) ]]; then _owl_fails "$cmd stops with an error: it does not know --$w${v:+ with a value}"; return 1; fi
      [[ $l == @(help|version) ]] && { args=() flags=(); return 1; }       # it prints that and stops
      if [[ $o == *[!:]: && ! $v ]]; then (( ++i < ${#r[@]} )) || { _owl_fails "--$l needs a word after it"; return 1; }; v="=${r[i]}"; fi
      flags+=("--$l$v")
    else
      w=${w#-}; while [[ $w ]]; do
        v=${w:0:1} w=${w:1} l=; for o in $spec; do [[ ${o%%/*} == *"$v"* && $v != [:/] ]] && { l=$o; break; }; done
        [[ $l ]] || { _owl_fails "$cmd stops with an error: it does not know -$v"; return 1; }
        o=-$v; [[ ${l#*/} ]] && { o=${l#*/}; o=--${o%%:*}; }
        if [[ ${l%%/*} == *: ]]; then
          [[ $w ]] || { (( ++i < ${#r[@]} )) || { _owl_fails "-$v needs a word after it"; return 1; }; w=${r[i]}; }
          o+="=$w" w=
        fi
        flags+=("$o")
      done
    fi
  done
}
_owl_pick() { # option value choices... : which choice does the value mean? It may be shortened. Choices that mean the same are written a|b
  local o=$1 v=$2 c w hit=(); shift 2; reply=()
  for c in "$@"; do
    for w in ${c//|/ }; do [[ $w == "$v" ]] && { reply=("${c%%|*}"); return; }; done
    for w in ${c//|/ }; do [[ $w == "$v"* ]] && { hit+=("${c%%|*}"); break; }; done
  done
  (( ${#hit[@]} == 1 )) && { reply=("${hit[0]}"); return; }
  _owl_fails "$cmd stops with an error: $o cannot be '$v'"; return 1
}
_owl_offers() { # option words : does the command installed here know this option? Its help text has the words then
  [[ $help ]] || help=$(LC_ALL=C command "$cmd" --help 2>/dev/null)
  [[ $help == *"GNU coreutils"* ]] || { why="bashowl does not know this version of $cmd"; return 1; }
  [[ $help == *"$2"* ]] || { _owl_fails "$cmd here is too old for $1"; return 1; }
}
_owl_environment() { # name : what the command finds under this name in its environment, into reply
  reply=()
  [[ $given == *" $1 "* ]] && { why="$1 is set just for this command"; return 1; }
  [[ -v $1 && ${!1@a} == *x* ]] || return 0
  [[ $root ]] && { why="sudo may not pass $1 on"; return 1; }
  reply=("${!1}")
}

_owl_fails() { note+=("$1"); last=fail; }                              # the command would end with an error
_owl_hidden() { # a name that seems not to be there: or may you only not look? Then nobody knows
  local d=$1; while [[ ! -e $d && $d == */* ]]; do d=${d%/*}; [[ -d ${d:-/} && ! -x ${d:-/} ]] && { why="you may not look inside ${d:-/}"; return; }; done
  return 1
}
_owl_missing() { # a name that is not there: is it a pattern that matched nothing?
  _owl_hidden "$1" && return
  if [[ ! $1 ]]; then _owl_fails "an empty name does not exist"; elif [[ $1 == *[*?[]* ]]; then _owl_fails "nothing matches $1"; else _owl_fails "$1 does not exist"; fi
}
_owl_empty() { [[ -z $(find "${1/#-/./-}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; }

# Lists everything under the given paths into found, stopping at the limit. With flat set, only the paths themselves.
# walk=-L goes through links, and stay_on=-xdev doesn't go into other disks.
_owl_under() {
  local a=() t s p; found=()
  for p in "$@"; do [[ $p == -* ]] && p=./$p; a+=("$p"); done
  (( ${#a[@]} )) || return 0
  while IFS=$'\t' read -r -d '' t s p; do
    [[ $p ]] || { more=1; continue; }                                 # find could not read everything
    (( ${#found[@]} >= BASHOWL_LIMIT )) && { more=1; break; }
    found+=("$p"); kind[$p]=$t; size[$p]=$s
  done < <(find $walk "${a[@]}" $stay_on ${flat:+-maxdepth 0} -printf '%y\t%s\t%p\0' 2>/dev/null || printf 'x\t0\t\0')
}

# The same names without repeats, into reply. a.log, ./a.log, src/../a.log and link-to-this-folder/a.log are one file.
# keys gets the full path of every name given, in the same order.
_owl_once() {
  local p q i=0 r=() d=(); local -A real=() seen=(); keys=(); reply=()
  for p in "$@"; do _owl_split "$p"; real[$q]=1; done
  d=("${!real[@]}"); (( ${#d[@]} )) && readarray -d '' -t r < <(realpath -mz -- "${d[@]}" 2>/dev/null)
  (( ${#r[@]} == ${#d[@]} )) || { why="these names could not be looked up"; return 1; }
  for p in "${d[@]}"; do real[$p]=${r[i++]%/}; done
  for p in "$@"; do _owl_split "$p"; q=${real[$q]}${p:+/$p}; keys+=("$q"); [[ ${seen[/$q]} ]] || reply+=("$1"); seen[/$q]=1; shift; done
}
# The full path behind every name, with all links followed, into real.
_owl_real() {
  local p; real=(); (( $# )) || return 0
  readarray -d '' -t real < <(realpath -mz -- "$@" 2>/dev/null)
  if (( ${#real[@]} != $# )); then                                         # realpath refuses an empty name
    real=(); for p in "$@"; do real+=("${p:-/}"); done; readarray -d '' -t real < <(realpath -mz -- "${real[@]}" 2>/dev/null)
  fi
  (( ${#real[@]} == $# )) || { why="these names could not be looked up"; return 1; }
}
_owl_plain() { # name key : is the name written without going through a link or ..? here is the current folder
  local l=$1 s=$here; while [[ $l == ../* ]]; do l=${l#../} s=${s%/*}; done; l=${l#./}; l=${l%"${l##*[!/]}"}; [[ $l == /* ]] || l=$s/$l
  [[ $l == "$2" ]]
}
_owl_split() { # path : its folder into q, its last part into p
  p=${1%"${1##*[!/]}"}; case ${p##*/} in '' | . | ..) q=$1 p=; return ;; esac
  if [[ $p == */* ]]; then q=${p%/*}/ p=${p##*/}; else q=./; fi
}

# ---- 2. What each command would do ------------------------------------------------------------------
# That is in rules/NAME.bash, one file for each command, and it is read only when that command is in the line.
# Its function _owl_NAME fills: del, over, make, chg, moved, back (paths) and warn, note (sentences). back has pairs, like moved: a file, and
# the name its old version is kept under. swap[path]=1 says that a new file takes the place of this one. grave has the warnings
# that stand above "no preview" too, and top the system folders for one of them: an ordinary user would miss them there.

_owl_knows() { [[ $OWL_COMMANDS == *"/$1/"* ]]; }                      # a / can't be part of a name, so nothing else matches
_owl_load() { # name : reads its rule, once. What is not a letter, digit or _ becomes _ in the function's name
  local f=_owl_${1//[!a-zA-Z0-9_]/_}
  declare -F "$f" >/dev/null || { builtin . "$OWL_HOME/rules/$1.bash" && declare -F "$f" >/dev/null; } || { why="bashowl's rule for $1 is missing or damaged"; return 1; }
}

# An ordinary user may not change everything. When a command would hit such a file, say so: how far it gets is hard to tell.
# n says how long each list was before this command, so that it only looks at what this one added. A rule can add its own check,
# and says in needs what it takes to change a file: folder (a new file takes its place), or nothing for writing into the file itself.
# With "checked" the rule has looked at all of chg by itself. With "either" it writes into the file, or replaces it where it may not.
_owl_allowed() {
  local p d in=("${del[@]:n[0]}" "${make[@]:n[2]}" "${moved[@]:n[4]}" "${back[@]:n[7]}") self=(); local -A seen=()
  case $needs in
    folder) in+=("${over[@]:n[1]}" "${chg[@]:n[3]}") ;;
    checked) self=("${over[@]:n[1]}") ;;
    owner) for p in "${chg[@]:n[3]}"; do [[ -O $p ]] || { why="$p belongs to someone else"; return; }; done ;;
    *) self=("${over[@]:n[1]}" "${chg[@]:n[3]}") ;;
  esac
  for p in "${self[@]}"; do
    [[ ${swap[$p]} ]] && { in+=("$p"); continue; }
    [[ -w $p ]] && continue
    if [[ $needs == either ]]; then in+=("$p"); else why="you may not change $p"; return; fi
  done
  for p in "${in[@]}"; do
    p=${p%"${p##*[!/]}"}; d=.; [[ $p == */* ]] && d=${p%/*} && d=${d:-/}
    if [[ ! ${seen[$d]} ]]; then
      seen[$d]=1; [[ -d $d && ! ( -w $d && -x $d ) ]] && { [[ $d == . ]] && d="this folder"; why="you may not change what is in $d"; return; }
    fi
    [[ -k $d && ( -e $p || -L $p ) && ! -O $p && ! -O $d ]] && { why="$p belongs to someone else"; return; }
  done
}

# ---- 3. Walking the line --------------------------------------------------------------------------------

_owl_mark() { local i; for (( i = ${#ways[@]}; i < ${#chg[@]}; i++ )); do ways[i]=$what; done; }   # each name in chg keeps its own what
_owl_count() { count=$(( ${#del[@]} + ${#over[@]} + ${#make[@]} + ${#chg[@]} + ${#moved[@]} + ${#back[@]} + ${#warn[@]} )); }

_owl_command() { # separator words... : one command from the line
  local sep=$1 cmd= neg= dead= before count n words=() redir=() m opened=() how=() w i rule asks= stdin= needs= unnamed= outside= alien= given= help= names=; shift
  (( $# )) || return
  _owl_count; before=$count; n=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]} ${#back[@]})
  [[ $prev == @('|'|'|&') ]] && stdin=/dev/null                           # where its input comes from, if not from the terminal
  while (( $# )); do
    case $1 in
      '>' | '>|' | '>>' | [0-9]'>' | [0-9]'>|' | [0-9]'>>' | '<' | [0-9]'<') [[ $1 == ?(0)'<' ]] && stdin=$2; redir+=("${1#[0-9]}" "$2"); shift ;;
      '&>') if [[ $2 == '>' ]]; then redir+=('>>' "$3"); shift; else redir+=('>' "$2"); fi; shift ;;
      '>&') [[ $2 == [0-9-]* ]] || redir+=('>' "$2"); shift ;;
      '<<<') stdin=/dev/null; shift ;;
      [0-9]'<&'*) why="$1 is not covered yet"; return ;;
      '<<' | '<<-' | '<>') why=quiet; return ;;
      [0-9]'>&'[0-9-]*) ;;
      '(' | ')') why="brackets are not covered yet"; return ;;
      *) words+=("$1") ;;
    esac
    shift
  done
  set -- "${words[@]}"
  while (( $# )); do
    if [[ $1 == @(sudo|doas|env) ]]; then
      [[ $2 == -* ]] && { why="$1 $2 is not covered yet"; return; }
      [[ $1 != env ]] && root=1 sudo=1; outside=$1; shift
    elif [[ $1 == builtin ]]; then
      shift; [[ $1 == -- ]] && shift; (( $# )) || break
      _owl_expand "$1" || return; [[ $'\n'$(compgen -b)$'\n' == *$'\n'"${reply[0]}"$'\n'* ]] || { alien=${reply[0]}; set --; break; }
    elif [[ $1 == @(command|nohup|time|!) ]]; then [[ $1 == '!' ]] && neg=1; [[ $1 == nohup ]] && stdin=/dev/null outside=$1; shift
    elif [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]]; then
      (( $# == 1 )) && [[ $sep != '|' ]] && frozen="an earlier part of this line sets a variable first"; given+=" ${1%%[+=]*} "; shift
    else break; fi
  done
  if [[ $1 == @(for|while|until|if|then|else|elif|fi|do|done|case|esac|select|function|'{'|'}'|'[[') ]]; then why="loops and conditions are not covered yet"; return; fi
  while (( $# )) && [[ ! $cmd ]]; do                                        # $x can be empty, or hold several words: x="rm -f"
    _owl_expand "$1" || return; shift; (( ${#reply[@]} )) || continue
    cmd=${reply[0]##*/}; [[ $cmd ]] || break; reply=("${reply[@]:1}"); set -- "${reply[@]@Q}" "$@"
  done
  if [[ $frozen ]] && { _owl_knows "$cmd" || (( ${#redir[@]} )); }; then why=$frozen; return; fi
  [[ "${words[*]}" =~ \$\{[^}]*=|\$(\(\(|\[).*(=|\+\+|--) || $cmd == printf && "$*" == *-v* ]] && frozen="an earlier part of this line sets a variable first"
  last=unknown args=(); [[ $alien ]] && _owl_fails "$alien is not built into bash, so builtin will refuse"
  if [[ $cmd ]] && { [[ $mine == *" $cmd "* ]] || declare -F -- "$cmd" >/dev/null; }; then
    _owl_knows "$cmd" && { why="$cmd is a function of your own here"; return; }
    frozen="an earlier part of this line runs a function first"
  else
    case $cmd in
      cd)
        _owl_words "$@" || return; reply=("${flags[@]}" "${args[@]}")
        (( ${#reply[@]} )) || reply=("$HOME")                              # also for cd $x, when x is empty
        if [[ $outside ]]; then
          if type -P cd >/dev/null; then last=ok; else _owl_fails "cd is built into bash, so $outside cannot run it"; fi
        elif [[ $sep == @('|'|'&'|'|&') ]]; then :
        elif builtin cd -- "${reply[0]}" &>/dev/null; then last=ok
        elif [[ -d ${reply[0]} ]]; then _owl_fails "you may not open ${reply[0]}"
        else _owl_fails "there is no folder ${reply[0]}"; fi ;;
      true | : | echo | printf) last=ok ;;
      false) last=fail ;;
      export | declare | typeset | local | readonly | read | mapfile | readarray | unset | eval | source | . | set | shopt | pushd | popd | let | trap | exec | alias | unalias | getopts | umask)
        frozen="an earlier part of this line changes the shell first" ;;
      *) if _owl_knows "$cmd"; then _owl_load "$cmd" || return; rule=_owl_${cmd//[!a-zA-Z0-9_]/_} last=ok; $rule "$@"; fi ;;
    esac
  fi
  [[ ! $why && ! $root ]] && (( EUID )) && { _owl_allowed; [[ ! $why && $rule ]] && declare -F "${rule}_allowed" >/dev/null && "${rule}_allowed"; }
  [[ $why ]] && return
  [[ $neg ]] && case $last in ok) last=fail ;; fail) last=ok ;; esac
  _owl_mark; m=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]} ${#back[@]})
  for (( i = 0; i < ${#redir[@]}; i += 2 )); do _owl_redirect "${redir[i]}" "${redir[i+1]}"; [[ $why || $dead ]] && return; done
  _owl_count; (( count > before )) && (( steps++ ))
}

_owl_redirect() { # operator word
  local op=$1 w=$2 d p k keys=()
  [[ $w ]] || return; _owl_expand "$w" || return
  (( ${#reply[@]} == 1 )) || { why="$w is not a single file name"; return; }
  w=${reply[0]}
  if [[ $op == '<' ]]; then
    if [[ ! -e $w ]]; then                                                 # unless an earlier > has just made it
      _owl_once "$w" "${opened[@]}" || return; for p in "${keys[@]:1}"; do [[ $p == "${keys[0]}" ]] && return; done; _owl_dead "$w does not exist"
    elif [[ ! -r $w ]]; then _owl_dead "you may not read $w${root:+, and sudo does not cover the < part}"; fi
    return
  fi
  if [[ -d $w ]]; then _owl_dead "$w is a folder"; return; fi
  [[ -c $w || -b $w || -p $w || $w == /dev/* ]] && return
  if [[ $w == */* && ! -d ${w%/*}/ ]]; then _owl_dead "there is no folder ${w%/*}"; return; fi
  if [[ -L $w ]]; then [[ -e $w ]] || { why="$w is a broken link"; return; }; w=$(realpath -- "$w"); w=${w#"$PWD"/}; fi
  d=.; [[ $w == */* ]] && d=${w%/*} && d=${d:-/}
  if [[ -e $w && ! -w $w || ! -e $w && ! ( -w $d && -x $d ) ]]; then     # bash opens the file, before sudo even starts
    _owl_dead "you may not write to $w${root:+, and sudo does not cover the $op part}"; return
  fi
  _owl_knows "$cmd" || args=()
  _owl_once "$w" "${opened[@]}" "${args[@]}" || return; k=${keys[0]}
  for (( d = 1; d < ${#keys[@]}; d++ )); do
    p=${keys[d]}
    if (( d > ${#opened[@]} )); then                                       # bash opens it before the command looks at its files
      [[ $k/ == "$p"/* ]] && { why="$w is also among the files $cmd works on"; return; }
    elif [[ $p == "$k" ]]; then                                            # opened twice in this command, as in > a 2> a
      [[ -o noclobber || $op != '>>' && ${how[d-1]} == '>>' ]] && why="$w is opened twice here"; return
    fi
  done
  [[ $unnamed ]] && (( m[0] + m[3] > n[0] + n[3] )) && { why="$cmd may change $w too"; return; }
  opened+=("$w") how+=("$op")
  if [[ ! -e $w ]]; then make+=("$w")
  elif [[ $op == '>>' ]]; then chg+=("$w"); what='the end of'; _owl_mark
  elif [[ -o noclobber && $op != *'|' ]]; then _owl_dead "noclobber is on and $w exists"
  else over+=("$w"); note+=("> empties the file first"); fi
}
_owl_dead() { # reason : bash cannot open the file, so the whole command never starts
  del=("${del[@]:0:n[0]}" "${del[@]:m[0]}") over=("${over[@]:0:n[1]}" "${over[@]:m[1]}") make=("${make[@]:0:n[2]}" "${make[@]:m[2]}") chg=("${chg[@]:0:n[3]}" "${chg[@]:m[3]}") ways=("${ways[@]:0:n[3]}" "${ways[@]:m[3]}")
  back=("${back[@]:0:n[7]}" "${back[@]:m[7]}") moved=("${moved[@]:0:n[4]}" "${moved[@]:m[4]}") warn=("${warn[@]:0:n[5]}" "${warn[@]:m[5]}") note=("${note[@]:0:n[6]}" "${note[@]:m[6]}")
  _owl_fails "$1, so ${cmd:-this} will not run"; dead=1
}

_owl_main() {
  local seg=() args=() flags=() reply=() found=() del=() over=() make=() chg=() ways=() moved=() back=() warn=() note=() empty=() grave=() top=() old=() new=()
  local -A kind=() size=() swap=()
  local w IFS=$' \t\n' mine=                                         # words are still split with your own IFS
  for w in find stat diff sed tar git lsblk realpath ps pgrep command_not_found_handle; do
    declare -F "$w" >/dev/null && { mine+=" $w "; unset -f "$w"; }    # look things up with the real tools
  done
  local why= what= sudo= flat= walk= stay_on= more=0 lines=0 sample= i n=${#OWL_TOK[@]} steps=0 frozen= root= human= last=ok last_before=ok prev= count i0
  for (( i = 0; i <= n; i++ )); do
    w=${OWL_TOK[i]-;}; [[ $w == '#'* ]] && { i=$n; w=';'; }            # a comment ends the line
    case $w in
      ';' | '&&' | '||' | '|' | '|&' | '&' | ';;' | $'\n')
        if [[ $prev == '&&' && $last == fail ]]; then (( ${#seg[@]} )) && note+=("so the part after && will not run")
        elif [[ $prev == '||' && $last == ok ]]; then :
        elif [[ $prev == @('&&'|'||') && $last == maybe ]]; then why="the part before $prev may end with an error"
        else
          _owl_count; i0=$count; _owl_command "$w" "${seg[@]}"; _owl_count
          [[ $prev == '||' && $last_before == unknown && $count -gt $i0 ]] && note+=("only if the part before || fails")
        fi
        [[ $prev$w == '|&' ]] && (( ! ${#seg[@]} )) && w='|'                 # |& arrives in two pieces
        last_before=$last prev=$w seg=() root=; [[ $why ]] && break ;;
      *) seg+=("$w") ;;
    esac
  done
  _owl_count; (( more && count + ${#note[@]} == 0 )) && [[ ! $why ]] && why="some of these files could not be read"
  (( steps > 1 )) && note+=("each part is judged on your files as they are now")
  (( more )) && [[ $sudo ]] && note+=("this runs with sudo, so there may be more than I can see")
  if (( ${#empty[@]} )) && (( ${#del[@]} + ${#over[@]} + ${#chg[@]} + ${#moved[@]} + ${#warn[@]} )); then warn=("${empty[0]} is empty here" "${warn[@]}"); fi
  _owl_print
  [[ $OWL_PLAIN ]] || printf '=\n'                                     # tells the plugin that nothing broke on the way
  return 0
}

# ---- 4. The report: one row per line, "colour<tab>text" ------------------------------------------------------

_owl_say() { local t=${2//[$'\n\t']/?}; if [[ $OWL_PLAIN ]]; then printf '%s\n' "$t"; else printf '%s\t%s\n' "$1" "$t"; fi; }
_owl_human() { # bytes -> human
  local b=$1 u=0 d=0 U=(B KB MB GB TB)
  while (( b >= 1000 && u < 4 )); do d=$(( b % 1000 / 100 )); b=$(( b / 1000 )); (( u++ )); done
  if (( u )); then human="$b.$d ${U[u]}"; else human="$b B"; fi
}
_owl_line() { # colour verb path...
  local c=$1 verb=$2 p files=0 links=0 dirs=0 bytes=0 ask=() s; shift 2; (( $# )) || return
  for p in "$@"; do
    case ${kind[$p]} in
      d) (( dirs++ )) ;;
      '') if [[ -d $p && ! -L $p ]]; then (( dirs++ )); else (( files++ )); [[ -f $p ]] && ask+=("$p"); fi ;;
      l) if [[ $verb == creates ]]; then (( links++ )); else (( files++, bytes += ${size[$p]:-0} )); fi ;;
      *) (( files++ )); (( bytes += ${size[$p]:-0} )) ;;
    esac
  done
  if (( ${#ask[@]} )); then while read -r s; do (( bytes += s )); done < <(stat -c %s -- "${ask[@]}" 2>/dev/null); fi
  s=$verb; (( more )) && s+=" at least"
  (( files )) && { s+=" $files file"; (( files > 1 )) && s+=s; }
  (( links )) && { (( files )) && { (( dirs )) && s+=, || s+=" and"; }; s+=" $links link"; (( links > 1 )) && s+=s; }
  (( files + links && dirs )) && s+=" and"
  (( dirs )) && { s+=" $dirs folder"; (( dirs > 1 )) && s+=s; }
  [[ $verb != creates && $verb != cuts* ]] && (( bytes )) && { _owl_human $bytes; s+=" ($human)"; }
  s+=":"
  for p in "${@:1:5}"; do while [[ $p == ./*[!/]* ]]; do p=${p#./}; p=${p#"${p%%[!/]*}"}; done; [[ -n $HOME && $HOME != / && $p == "$HOME"/* ]] && p="~/${p#"$HOME"/}"; s+=" $p "; done
  (( $# > 5 )) && s+=" and $(( $# - 5 )) more"
  _owl_say "$c" "${s% }"
}
_owl_print() {
  local w i s now later left
  if [[ $BASHOWL_RAW ]]; then                                   # for the tests
    [[ $why ]] && { printf 'why\t%s\n' "$why"; return; }
    for w in "${del[@]}"; do printf 'del\t%s\n' "$w"; done; for w in "${over[@]}"; do printf 'over\t%s\n' "$w"; done
    for w in "${make[@]}"; do printf 'make\t%s\n' "$w"; done; for i in "${!chg[@]}"; do printf 'chg\t%s\t%s\n' "${chg[i]}" "${ways[i]}"; done
    for (( i = 0; i < ${#moved[@]}; i += 2 )); do printf 'move\t%s\t%s\n' "${moved[i]}" "${moved[i+1]}"; done
    for (( i = 0; i < ${#back[@]}; i += 2 )); do printf 'back\t%s\t%s\n' "${back[i]}" "${back[i+1]}"; done
    (( more )) && printf 'more\n'
    for w in "${note[@]}"; do printf 'note\t%s\n' "$w"; done; for w in "${warn[@]}"; do printf 'warn\t%s\n' "$w"; done; return
  fi
  [[ $why == quiet ]] && return
  [[ $why ]] && { (( ${#empty[@]} )) && _owl_say r "${empty[0]} is empty here"
    (( ${#top[@]} )) && grave+=("includes top-level system folders: ${top[*]:0:6}")
    for w in "${grave[@]}"; do _owl_say r "$w"; done; _owl_say d "no preview: $why"; return; }
  for w in "${warn[@]}"; do _owl_say r "$w"; done
  _owl_line r deletes "${del[@]}"
  if (( ${#moved[@]} == 2 )); then _owl_say p "moves ${moved[0]} to ${moved[1]}"
  elif (( ${#moved[@]} == 4 )) && [[ ${moved[0]} == "${moved[3]}" ]]; then _owl_say p "${moved[0]} and ${moved[1]} change places"
  elif (( ${#moved[@]} )); then _owl_say p "moves $(( ${#moved[@]} / 2 )) items to ${moved[1]%/*}/"; fi
  _owl_line r overwrites "${over[@]}"
  if (( ${#back[@]} == 2 )); then _owl_say g "keeps the old ${back[0]#./} as ${back[1]#./}"
  elif (( ${#back[@]} )); then _owl_say g "keeps $(( ${#back[@]} / 2 )) old files under new names, such as ${back[1]#./}"; fi
  _owl_line g creates "${make[@]}"
  while (( ${#chg[@]} )); do                                               # one row for each kind of change
    what=${ways[0]} now=() later=() left=()
    for i in "${!chg[@]}"; do if [[ ${ways[i]} == "$what" ]]; then now+=("${chg[i]}"); else later+=("${chg[i]}") left+=("${ways[i]}"); fi; done
    chg=("${later[@]}") ways=("${left[@]}")
    if [[ $what == 'the text of' ]] && (( lines )); then
      s="changes $lines line"; (( lines > 1 )) && s+=s; s+=" in ${#now[@]} file"; (( ${#now[@]} > 1 )) && s+=s
      _owl_say y "$s: ${now[*]:0:5}"
      (( ${#old[@]} )) && _owl_say r "  - ${old[0]}"; (( ${#new[@]} )) && _owl_say g "  + ${new[0]}"
    elif [[ $what == @(throws|cuts|empties)* ]]; then _owl_line r "$what" "${now[@]}"
    else _owl_line y "changes $what" "${now[@]}"; fi
  done
  for w in "${note[@]:0:3}"; do _owl_say d "$w"; done
}
