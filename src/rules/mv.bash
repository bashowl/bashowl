# mv: moves or renames files and folders
# kind: 1
# options: -f, -i, -n, -v, --force, --interactive, --no-clobber, --verbose
# declined: -b, -S .bak, -t old, -T, -u, -Z, --backup, --suffix=.bak, --target-directory=old, --no-target-directory, --update,
#     --context, --strip-trailing-slashes, --exchange, --no-copy, --debug
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir -p old/sub; echo x > old/a.log
# examples:
#   $ mv a.log c.log
#   moves a.log to c.log
#   $ mv a.log b.log
#   moves a.log to b.log
#   overwrites 1 file (11 B): b.log
#   $ mv a.log b.log old
#   moves 2 items to old/
#   overwrites 1 file (2 B): old/a.log
#   $ mv -n a.log b.log
#   b.log exists, so -n leaves it alone
#   $ mv -i a.log b.log
#   moves a.log to b.log
#   overwrites 1 file (11 B): b.log
#   it will ask before overwriting
#   $ mv old old/sub
#   old cannot go inside itself, so mv will refuse
#   $ mv a.log nofolder/
#   nofolder/ is not a folder, so mv will refuse
#   $ mv nofile old
#   nofile does not exist
#   $ mv a.log a.log
#   a.log and a.log are the same file
#   $ mv -u a.log b.log
#   no preview: -u is not covered yet

_owl_place() { # cp|mv : works out where each source lands
  local verb=$1 n=${#args[@]} s bare t f d p dest real dir skip rec= keep= into= src keys=() real_src=() at=0 k here odd= asks= inter=; local -A seen=() copied=() gone=() above=() landed=()
  (( n < 2 )) && { last=fail; return; }
  dest=${args[n-1]}; src=("${args[@]:0:n-1}")
  _owl_has '[rRa]' recursive && rec=1; _owl_has '' archive && rec=1; [[ -d $dest ]] && into=1
  for f in "${flags[@]}"; do                                             # the last of -i and -n decides, and for mv also -f
    case $f in
      --interactive) inter=1 keep= ;; --no-clobber) keep=1 inter= ;; --force) [[ $verb == mv ]] && inter= keep= ;; --*) ;;
      *) f=${f//[!fin]/}; [[ $verb == cp ]] && f=${f//f/}; case ${f: -1} in i) inter=1 keep= ;; n) keep=1 inter= ;; f) inter= keep= ;; esac ;;
    esac
  done
  if [[ ! $into && ( ${#src[@]} -gt 1 || $dest == */ ) ]]; then
    if [[ ${#src[@]} -eq 1 && -d ${src[0]} && ! -L ${src[0]} && ( $verb == mv || $rec ) ]]; then dest=${dest%/}; else _owl_fails "$dest is not a folder, so $verb will refuse"; return; fi
  fi
  if [[ ! $into && $dest == */* && ! -d ${dest%/*}/ ]]; then _owl_fails "there is no folder ${dest%/*}, so $verb will refuse"; return; fi
  if (( ${#src[@]} > 1 )); then _owl_once "${src[@]}" "$dest/." || return; real_src=("${keys[@]}"); here=$(builtin pwd -P); fi
  for s in "${src[@]}"; do
    k=${real_src[at++]}
    if [[ ! -e $s && ! -L $s ]]; then
      f=$k; while [[ $f == */* ]]; do [[ ${landed[$f]} ]] && { why="$s may be there by then"; return; }; f=${f%/*}; done
      _owl_missing "$s"; continue
    fi
    bare=${s%"${s##*[!/]}"}                                              # without slashes at the end
    [[ $bare == . || $bare == .. || $bare == */. || $bare == */.. ]] && { why="copying or moving $s is not covered yet"; return; }
    if [[ $k ]]; then                                                    # the names before this one have been moved or copied by now
      [[ $odd ]] && ! _owl_plain "$s" "$k" && { why="$s goes through a link or .., and what comes before it may be gone by then"; return; }
      [[ ${above[$k]} ]] && { why="$s overlaps with something that moves first"; return; }
      f=$k; while [[ $f == */* ]]; do
        f=${f%/*}; [[ ${gone[$f]} ]] && { why="$s overlaps with something that moves first"; return; }
        [[ ${landed[$f]} ]] && { why="$s is inside ${landed[$f]}, which changes first"; return; }
      done
    fi
    t=$dest; if [[ $into ]]; then t=${dest%/}/${bare##*/}; fi
    dir=; [[ -d $s && ! -L $bare ]] && dir=1
    if [[ $verb == cp && ! $rec && -d $s ]] && { [[ $dir || $s == */ ]] || ! _owl_has d; }; then
      _owl_fails "$s is a folder, so cp skips it without -r"; continue
    fi
    if [[ $verb == cp && ! -e $s && ! $rec ]] && ! _owl_has d; then _owl_fails "$s is a broken link, so cp cannot copy it"; continue; fi
    if [[ ${seen[$t]} ]]; then                                           # an earlier name already landed here
      f=${seen[$t]}; _owl_once "$s" "$f" || return
      if (( ${#reply[@]} == 1 )); then
        p=${s%/*} d=${f%/*}; p=${p%"${p##*[!/]}"} d=${d%"${d##*[!/]}"}      # link//x is behind the link too
        [[ $verb == cp && ! $dir && $s != "$f" && ( $s == */* && -L $p || $f == */* && -L $d ) ]] && { why="$s is $f again, through a link"; return; }
        if [[ $verb == cp ]]; then note+=("$s comes up twice, so cp copies it once"); else _owl_fails "$s has moved already, so mv cannot find it"; fi
      elif [[ $keep && ( $verb == mv || ! $dir ) ]]; then _owl_leaves "$t exists by then"
      elif [[ $dir && -d $f && ! -L $f ]]; then why="two folders would both become $t"; return
      else [[ $inter && ( $verb == mv || ! $dir ) ]] && asks=1; _owl_fails "two sources share the name ${t##*/}, so $verb will refuse the second"; fi
      continue
    fi
    if [[ -e $t && $s -ef $t ]]; then
      if [[ $keep && ! ( $verb == cp && $dir && -L $t ) ]]; then
        [[ $verb == cp && $dir && $n -gt 2 ]] && { why="copying $s onto itself is not covered yet"; return; }
        _owl_leaves "$t exists"; continue
      fi
      _owl_same || { [[ $why ]] && return; [[ $inter && $verb == mv && $s == */ && -L $bare ]] && asks=1; _owl_fails "$s and $t are the same file"; continue; }
    fi
    if [[ $verb == mv && ! $keep && ! -e $s && -L $t ]]; then              # a broken link, which -ef knows nothing about
      _owl_once "$s" "$t" || return
      (( ${#reply[@]} == 1 )) && { _owl_fails "$s and $t are the same file"; continue; }
    fi
    [[ $inter && ( -e $t || -L $t ) && ( $verb == mv || ! $dir ) ]] && asks=1
    if [[ $dir ]]; then
      real=$(realpath -m -- "$s"); p="a file"; [[ -L $t ]] && p="a link"
      if [[ "$(realpath -m -- "$t")/" == "$real"/* && ! -L $t ]]; then
        [[ $verb == cp ]] && { why="this copies a folder into itself"; return; }
        [[ $verb == mv ]] && { _owl_fails "$s cannot go inside itself, so mv will refuse"; continue; }
      fi
      if [[ $verb == cp ]]; then
        [[ -L $t || -e $t && ! -d $t ]] && { _owl_fails "$t is $p, so cp will refuse"; continue; }
        p=$s skip=; [[ $p == -* ]] && p=./$p; _owl_under "$p"
        for f in "${found[@]}"; do
          [[ $skip && $f == "$skip"/* ]] && continue
          d=${f#"$p"}; d=${d#"${d%%[!/]*}"}
          if [[ $d && ${kind[$f]} == d && ${copied[$real/$d]} ]]; then       # cp copies a folder it was given by name only once
            _owl_fails "$f was already copied to ${copied[$real/$d]}, so cp refuses to copy it again"; skip=$f; continue
          fi
          [[ -r $f || -L $f ]] || { why="you may not read $f"; return; }
          d=${t%/}/$d; d=${d%/}
          if [[ ${kind[$f]} == d ]]; then
            if [[ ! -e $d ]]; then make+=("$d"); kind[$d]=d; elif [[ ! -d $d ]]; then why="a file is in the way of a folder"; return; fi
          elif [[ -d $d && ! -L $d ]]; then why="a folder is in the way of a file"; return
          elif [[ -L $d ]]; then why="$d is a link"; return
          elif [[ -e $d ]]; then [[ $inter ]] && asks=1; [[ $keep ]] || over+=("$d")
          else make+=("$d"); fi
        done
        copied[$real]=$t
      else
        [[ $keep && ( -e $t || -L $t ) ]] && { _owl_leaves "$t exists"; continue; }
        [[ -L $t || -e $t && ! -d $t ]] && { _owl_fails "$t is $p, so mv will refuse to replace it with a folder"; continue; }
        [[ -e $t ]] && ! _owl_empty "$t" && { _owl_fails "$t already exists and is not empty, so mv will refuse"; continue; }
        moved+=("$s" "$t")
      fi
    elif [[ $s == */ ]]; then why="$s is a link with a slash at the end"; return
    elif [[ $keep && ( -e $t || -L $t ) ]]; then _owl_leaves "$t exists"; continue
    elif [[ -d $t && ! -L $t ]]; then _owl_fails "$t is a folder, so $verb will refuse"; continue
    elif [[ -e $t || -L $t ]]; then
      if [[ $verb == mv ]]; then over+=("$t"); moved+=("$s" "$t")
      elif [[ -L $t && ( ! -e $t || -L $s ) ]]; then why="$t is a link"; return
      elif [[ -L $t && ! $root && ! -w $t ]] && _owl_has f force; then     # cp -f can't open the file behind the link, so it deletes the link
        note+=("$t is a link to a file you may not change, so -f replaces the link"); over+=("$t")
      else p=$t; [[ -L $t ]] && { note+=("$t is a link, so the file it points to changes"); p=$(realpath -- "$t"); p=${p#"$PWD"/}; }; over+=("$p"); fi
    elif [[ $verb == mv ]]; then moved+=("$s" "$t")
    else make+=("$t"); fi
    [[ $verb == cp && ! -d $s && ! -r $s && ! -L $s ]] && { why="you may not read $s"; return; }
    seen[$t]=$s
    [[ $k ]] && landed[${real_src[n-1]}/${bare##*/}]=$t
    if [[ $k && $verb == mv ]]; then
      [[ $dir || -L $bare ]] && odd=1
      for f in "$k" "${real_src[n-1]}/${bare##*/}"; do gone[$f]=1; while [[ $f == */* ]]; do f=${f%/*}; above[${f:-/}]=1; done; done
    fi
  done
  [[ $asks ]] && note+=("it will ask before overwriting")
}
_owl_leaves() { note+=("$1, so -n leaves it alone"); [[ $last == fail ]] || last=maybe; }    # coreutils 9.2 to 9.4 call this an error
_owl_same() { # s and t lead to the same file: does mv or cp go on anyway? It can, when one of them is only a link to it
  _owl_once "$s" "$t" && (( ${#reply[@]} == 2 )) || return
  if [[ $verb == cp ]]; then [[ -L $s && -L $t ]] && { [[ $rec ]] || _owl_has d; }
  else [[ -L $t || -L $bare && ! -d $t && "$(realpath -- "$s")" != "$(realpath -- "$t")" ]]; fi
}
_owl_mv() { needs=folder; _owl_words "$@" && _owl_only fivn '--force|--interactive|--verbose|--no-clobber' 'btTuSZ' && _owl_place mv; }
_owl_mv_allowed() {
  local p d i
  for (( i = n[4]; i < ${#moved[@]}; i += 2 )); do                       # a folder that changes place must itself be writable
    p=${moved[i]} d=${moved[i+1]}; p=${p%"${p##*[!/]}"} d=${d%"${d##*[!/]}"}; [[ $p == */* ]] || p=./$p; [[ $d == */* ]] || d=./$d
    [[ -d $p && ! -L $p && ! -w $p && ! ${p%/*}/ -ef ${d%/*}/ ]] && { why="you may not move ${p#./}, because it is read-only"; return; }
  done
  _owl_has f force || for p in "${over[@]:n[1]}"; do [[ -w $p ]] || { note+=("$p is read-only, so mv will ask first"); break; }; done
}
