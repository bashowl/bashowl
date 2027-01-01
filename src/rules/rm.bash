# rm: deletes files and folders
# kind: 1
# options: -f, -i, -I, -r, -R, -d, -v, --force, --recursive, --interactive, --interactive=always, --interactive=once,
#     --interactive=never, --dir, --verbose, --one-file-system, --preserve-root, --no-preserve-root
# declined: --interactive=no, --recurs
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir -p old/empty; echo x > 'my file'
# examples:
#   $ rm a.log
#   deletes 1 file (10 B): a.log
#   $ rm a.log b.log nofile
#   deletes 2 files (21 B): a.log  b.log
#   nofile does not exist
#   $ rm old
#   old is a folder, so rm skips it without -r
#   $ rm -r old/empty
#   deletes 1 folder: old/empty
#   $ rm -d old
#   old is not empty, so rm refuses it
#   $ rm 'my file'
#   deletes 1 file (2 B): my file
#   $ rm *.txt
#   nothing matches *.txt
#   $ rm -i a.log
#   deletes 1 file (10 B): a.log
#   it will ask before deleting
#   $ rm -rf /
#   this is your entire system
#   rm refuses to delete / itself
#   $ rm -rf $nothing/
#   $nothing is empty here
#   this is your entire system
#   rm refuses to delete / itself
#   $ rm $(ls)
#   no preview: $(ls) is only known once it runs

_owl_rm() {
  _owl_words "$@" && _owl_only fiIrRdv '--force|--recursive|--interactive|--dir|--verbose|--one-file-system|--preserve-root|--no-preserve-root' || return
  local p l here odd= lap= rec= stay= sys=() todo=() ask= force= at=0 keys=(); local -A gone=() dirs=()
  _owl_has '[rR]' recursive && rec=1
  for p in "${flags[@]}"; do                                             # the last of -f, -i and -I decides
    case $p in
      --interactive | --interactive=always) ask=all force= ;; --interactive=once) ask=once force= ;; --interactive=never) ask=never ;;
      --interactive=*) why="$p is not covered yet"; return ;; --force) ask= force=1 ;; --*) ;;
      *) p=${p//[!fiI]/}; case ${p: -1} in f) ask= force=1 ;; i) ask=all force= ;; I) ask=once force= ;; esac ;;
    esac
  done
  (( ${#args[@]} )) || [[ $force ]] || last=fail
  for p in "${args[@]}"; do
    if [[ $p =~ ^/+$ ]]; then
      warn+=("this is your entire system")
      if [[ ! $rec ]]; then _owl_fails "$p is a folder, so rm skips it without -r"
      elif [[ "${flags[*]}" =~ .*(--no-preserve-root|--preserve-root) && ${BASH_REMATCH[1]} == --no* ]]; then todo+=("$p")
      else _owl_fails "rm refuses to delete $p itself"; fi
      continue
    fi
    l=${p%"${p##*[!/]}"}
    [[ -d $p && ! $rec && $force && ( $l == @(.|*/.) || ( $p == */ && -L $l ) ) ]] && _owl_has d dir && { why="$p with -d and -f ends differently in different versions of rm"; return; }
    [[ -e $p && $force && $l == *[!./]*/@(.|..) ]] && for l in "${todo[@]}"; do [[ -d $l && ! -L $l ]] && { why="$p may be gone by then, and rm refuses it only if it is still there"; return; }; done
    [[ -e $p ]] && case ${p%"${p##*[!/]}"} in . | .. | */. | */..) _owl_fails "rm refuses to delete $p"; continue ;; esac
    if [[ -d $p && ! -L $p ]]; then                                      # link/ too: rm empties its folder and keeps the link
      if [[ $rec ]]; then
        [[ -n $HOME && $p -ef $HOME ]] && warn+=("this is your whole home folder")
        [[ $p =~ ^/+[^/]+/*$ ]] && sys+=("$p")
        todo+=("$p")
      elif _owl_has d dir; then if _owl_empties "$p"; then todo+=("$p"); else _owl_fails "$p is not empty, so rm refuses it"; fi
      else _owl_fails "$p is a folder, so rm skips it without -r"; fi
    elif [[ -e $p || -L $p ]]; then todo+=("$p")
    elif [[ ! $force ]]; then _owl_missing "$p"; fi
  done
  for p in "${todo[@]}"; do l=${p%"${p##*[!/]}"}; [[ $p == */ && -L $l ]] && stay=$l; done
  [[ $stay ]] && (( ${#args[@]} > 1 )) && { why="$stay is a link with a slash at the end, next to other names"; return; }
  [[ $rec ]] || flat=1; _owl_under "${todo[@]}"; flat=
  if [[ $stay ]]; then
    [[ -r $stay/ && -w $stay/ && -x $stay/ ]] || { why="you may not change what is in $stay"; return; }
    found=("${found[@]:1}"); note+=("$stay is a link: with a slash at the end, rm empties its folder and keeps the link")
    [[ $force ]] || last=fail
  elif (( ${#todo[@]} > 1 )); then
    _owl_once "${todo[@]}" || return
    local -A all=(); (( ${#reply[@]} < ${#todo[@]} )) && lap=1; for p in "${keys[@]}"; do all[${p:-/}]=1; done; [[ ${all[/]} ]] && lap=1
    at=0; gone=() here=$(builtin pwd -P); for p in "${keys[@]}"; do      # deleted already, so rm reports an error
      l=${todo[at++]}; [[ $odd ]] && ! _owl_plain "$l" "$p" && { why="$l goes through a link or .., and what comes before it may be gone by then"; return; }
      [[ -d ${todo[at-1]} || -L ${todo[at-1]} ]] && odd=1
      [[ ${gone[/]} && ! $force ]] && last=fail
      l=${p:-/}; while [[ $p ]]; do
        [[ ${gone[$p]} && ! $force ]] && last=fail; [[ $rec ]] || break
        p=${p%/*}; [[ $p && ${all[$p]} ]] && lap=1
      done; gone[$l]=1
    done
    [[ $lap ]] && { _owl_once "${found[@]}" || return; found=("${reply[@]}"); }
  fi
  del+=("${found[@]}")
  (( ${#sys[@]} )) && warn+=("includes top-level system folders: ${sys[*]:0:6}")
  p=                                                                     # questions come first: only three notes fit on screen
  if [[ $ask == once ]]; then [[ $rec || ${#args[@]} -gt 3 ]] && (( ${#args[@]} )) && p="it will ask once before deleting" asks=1
  elif [[ $ask == all ]] && (( ${#todo[@]} )); then p="it will ask before deleting"; fi
  [[ $p ]] && note=("${note[@]:0:n[6]}" "$p" "${note[@]:n[6]}")
  [[ $force || $ask == @(all|never) ]] || asks=${asks:-0}                   # then it still asks about read-only files
}
_owl_empties() { # folder : is it empty once the names in todo are gone? rm works through its names in order
  local q d same=()
  while (( at < ${#todo[@]} )); do
    q=${todo[at++]}; q=${q%"${q##*[!/]}"}; [[ $q == */* ]] || q=./$q
    d=${q%/*}; d=${d:-/}; dirs[$d]=1 gone[$d/${q##*/}]=1
  done
  for d in "${!dirs[@]}"; do [[ $d -ef $1 ]] && same+=("$d"); done
  (( ${#same[@]} )) || { _owl_empty "$1"; return; }
  while IFS= read -r -d '' q; do
    for d in "${same[@]}"; do [[ ${gone[$d/$q]} ]] && continue 2; done; return 1
  done < <(find "$1/" -mindepth 1 -maxdepth 1 -printf '%f\0' 2>/dev/null || printf '/\0')
}
_owl_rm_allowed() { # will rm ask about read-only files?
  local p d i ro=()
  for p in "${del[@]:n[0]}"; do
    [[ ${kind[$p]} == l ]] && continue
    [[ ${kind[$p]} == d && ! -r $p ]] && { why="you may not look inside ${p#./}"; return; }
    [[ -w $p ]] || ro+=("${p#./}")
  done
  [[ $asks ]] && (( ${#ro[@]} || more )) || return 0
  if [[ $stdin ]]; then                                                  # rm asks only when its input is a terminal
    _owl_expand "$stdin" || return; [[ ${reply[0]} == /dev/@(tty*|pts/*|stdin|console) ]] || return 0
  fi
  i=$(( ${#ro[@]} - 1 )); d="${ro[0]} is read-only, so rm will ask about it"
  if (( i < 0 )); then d="rm will also ask about read-only files, if there are any among the rest"
  elif (( more )); then d="${ro[0]} and maybe others are read-only, so rm will ask about each"
  elif (( i )); then d="${ro[0]} and $i more are read-only, so rm will ask about each"; fi
  note=("${note[@]:0:n[6]+asks}" "$d" "${note[@]:n[6]+asks}")
}
