# chmod: changes who may read, write and run files
# kind: 1
# options: -R, -c, -v, -f, --recursive, --changes, --verbose, --silent, --quiet
# declined: -h, -H, -L, -P, --reference=a.log, --dereference, --no-dereference, --preserve-root, --no-preserve-root
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old
# examples:
#   $ chmod 600 a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod +x a.log b.log
#   changes permissions on 2 files (21 B): a.log  b.log
#   $ chmod -x a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod 777 a.log
#   777 lets every user on this machine change them
#   changes permissions on 1 file (10 B): a.log
#   $ chmod -R 700 old
#   changes permissions on 1 folder: old
#   $ chmod 600 a.log ./a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod a.log 600
#   a.log is not a mode, so chmod will refuse
#   $ chmod 644 nofile
#   nofile does not exist
#   $ chmod 600 *.txt
#   nothing matches *.txt
#   $ chmod 1755,u+x a.log
#   no preview: the mode 1755,u+x is not covered yet

_owl_closes() { # mode : would a folder with this mode be closed to its owner? Leaves r and x behind.
  local c w; r=1 x=1
  if [[ $1 =~ ^[0-7]+$ ]]; then (( 8#$1 & 8#400 )) || r=; (( 8#$1 & 8#100 )) || x=
  else
    local IFS=,
    for c in $1; do
      [[ $c =~ ^([ugoa]*)([-+=])([rwxXst]*)$ ]] || { why="$1 is not covered yet"; return 1; }
      c=${BASH_REMATCH[2]} w=${BASH_REMATCH[3]}; [[ ${BASH_REMATCH[1]} && ${BASH_REMATCH[1]} != *[ua]* ]] && continue
      [[ $c == = ]] && r= x=
      if [[ $c == - ]]; then [[ $w == *r* ]] && r=; [[ $w == *[xX]* ]] && x=; else [[ $w == *r* ]] && r=1; [[ $w == *[xX]* ]] && x=1; fi
    done
  fi
  [[ ! $r || ! $x ]]
}
_owl_chmod() {
  needs=owner
  local w mode= p q r x d n only= shuts= shut=() way=() keys=() before=${#chg[@]}; local -A near=()
  args=() flags=()
  for w in "$@"; do
    _owl_expand "$w" || return
    for w in "${reply[@]}"; do                                           # the mode is the first name, or something like -x anywhere
      if [[ $only || $w != -?* ]]; then args+=("$w"); elif [[ $w == -- ]]; then only=1
      elif [[ $w == --* || $w == *[!-+=,ugoarwxXst0-7]* ]]; then flags+=("$w"); else mode+=${mode:+,}$w; fi
    done
  done
  _owl_only Rcvf '--recursive|--changes|--verbose|--silent|--quiet' hHLP || return
  [[ $mode ]] && r=1 || { r= mode=${args[0]}; args=("${args[@]:1}"); }
  [[ $mode ]] && (( ${#args[@]} )) || { last=fail; return; }
  [[ $mode =~ ^([0-7]{1,4}|[ugoa]*([-+=]([rwxXst]*|[ugo]))+(,[ugoa]*([-+=]([rwxXst]*|[ugo]))+)*)$ ]] || {
    if [[ $mode =~ ^[-+=,ugoarwxXst0-7]+$ ]]; then why="the mode $mode is not covered yet"; else _owl_fails "$mode is not a mode, so chmod will refuse"; fi; return; }
  [[ $r && ( $mode == *w* || $(umask) != *[0-3][0-3] ) && $last != fail ]] && last=maybe   # the umask holds some of it back, and chmod calls that an error
  if (( ${#args[@]} > 1 )); then _owl_closes "$mode"; [[ $x ]] || shuts=1; [[ $why ]] && shuts=maybe why=; fi
  for p in "${args[@]}"; do
    if (( EUID )) && [[ ! $root ]]; then
      d=$p; while [[ ! -e $p && $d == */* ]]; do d=${d%/*}; [[ -d ${d:-/} && ! -x ${d:-/} ]] && { why="you may not look inside ${d:-/}"; return; }; done
      q=${p%"${p##*[!/]}"}; [[ $q == /* ]] || q=./$q
      way=("$q"); [[ $shuts && -L $q ]] && way+=("$(realpath -- "$q" 2>/dev/null)")
      for d in "${way[@]}"; do
        w=$d; while [[ $shuts && $w == */* ]]; do                          # chmod works through its names in order
          w=${w%/*}; for (( n = ${near[${w:-/}]:-0}; n < ${#shut[@]}; n++ )); do [[ ${w:-/} -ef ${shut[n]} ]] && break; done; near[${w:-/}]=$n
          (( n < ${#shut[@]} )) || continue
          [[ $shuts == maybe || $d != "$q" ]] && { why="${shut[n]} changes first, and $p is inside it"; return; }
          _owl_fails "${shut[n]} is closed by then, so chmod cannot reach $p"; continue 3
        done
      done
    fi
    [[ -e $p ]] || { _owl_missing "$p"; continue; }
    [[ -d $p ]] && shut+=("$p")
    if [[ -L ${p%"${p##*[!/]}"} ]]; then [[ $p != */ ]] && _owl_has R recursive && { why="$p is a link"; return; }; p=$(realpath -- "$p"); p=${p#"$PWD"/}; fi
    if [[ -d $p && ! $root ]] && (( EUID )) && _owl_has R recursive && _owl_closes "$mode"; then
      chg+=("$p"); if [[ $r ]] && _owl_empty "$p"; then :; else _owl_fails "this closes $p to you too, so chmod cannot go inside"; fi
    elif [[ $why ]]; then return
    elif _owl_has R recursive; then _owl_under "$p"; for w in "${found[@]}"; do [[ ${kind[$w]} == l ]] || chg+=("$w"); done; else chg+=("$p"); fi
  done
  if (( ${#args[@]} > 1 )); then _owl_once "${chg[@]:before}" || return; chg=("${chg[@]:0:before}" "${reply[@]}"); fi
  what='permissions on'; [[ $mode =~ ^0?777$ && ${#chg[@]} -gt 0 ]] && warn+=("777 lets every user on this machine change them")
}
