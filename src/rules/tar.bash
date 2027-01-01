# tar: packs and unpacks archives. Only unpacking is previewed: making one shows nothing yet
# kind: 1
# options: -x, -v, -p, -a, -z, -j, -J, -f a.tar, -C old, --extract, --get, --verbose, --gzip, --bzip2, --xz, --zstd,
#     --auto-compress, --file=a.tar, --directory=old
# declined: -k, -O, -m, -c, -t, -r, -u, -A, --strip-components=1, --overwrite, --keep-old-files, --to-stdout, --exclude=x, --list,
#     --create, --one-top-level
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old; tar cf a.tar a.log b.log; rm b.log; echo 'GET / 500' > a.log
# examples:
#   $ tar -xf a.tar
#   overwrites 1 file (10 B): a.log
#   creates 1 file: b.log
#   $ tar xf a.tar
#   overwrites 1 file (10 B): a.log
#   creates 1 file: b.log
#   $ tar -xf a.tar -C old
#   creates 2 files: old/a.log  old/b.log
#   $ tar xf a.tar a.log
#   no preview: unpacking only some files is not covered yet
#   $ tar xf nofile
#   nofile does not exist
#   $ tar xf a.tar -C nofolder
#   there is no folder nofolder, so tar will stop
#   $ tar tf a.tar
#   $ tar -xkf a.tar
#   no preview: -k is not covered yet
#   $ tar xf *.tgz
#   nothing matches *.tgz
#   $ tar --extract --file=a.tar --directory=old
#   creates 2 files: old/a.log  old/b.log

_owl_into() { if [[ $dir == . || $1 == /* ]]; then dir=$1; else dir=${dir%/}/$1; fi; }    # each -C starts from the one before it
_owl_tar() {
  (( $# )) || { last=fail; return; }; needs=folder
  local all=() w f= dir=. x= i=0 bundle c e
  for w in "$@"; do _owl_expand "$w" || return; all+=("${reply[@]}"); done
  while (( i < ${#all[@]} )); do
    w=${all[i]}; (( i++ ))
    case $w in
      --extract | --get) x=1 ;; --file=*) f=${w#*=} ;; --directory=*) _owl_into "${w#*=}" ;;
      --file) f=${all[i]}; (( i++ )) ;; --directory) _owl_into "${all[i]}"; (( i++ )) ;;
      --verbose | --gzip | --bzip2 | --xz | --auto-compress | --zstd) ;;
      --*) why="${w%%=*} is not covered yet"; return ;;
      *)
        if [[ $w == -?* ]]; then bundle=${w#-}; elif (( i == 1 )); then bundle=$w; else why="unpacking only some files is not covered yet"; return; fi
        while [[ $bundle ]]; do
          c=${bundle:0:1}; bundle=${bundle:1}
          case $c in
            x) x=1 ;; v | z | j | J | a | p) ;;
            f | C) if [[ $w == -* && $bundle ]]; then e=$bundle; bundle=; else e=${all[i]}; (( i++ )); fi; if [[ $c == f ]]; then f=$e; else _owl_into "$e"; fi ;;
            c | t | r | u | d | A)                              # making or listing an archive, not unpacking one
              if [[ $x || $bundle == *x* || " ${all[*]:i} " == *\ -@(x|-extract|-get)* ]]; then why="tar with two jobs at once is not covered yet"; else last=unknown; fi; return ;;
            *) why="-$c is not covered yet"; return ;;
          esac
        done ;;
    esac
  done
  [[ $x && $f ]] || return; args=("$f")
  [[ -f $f ]] || { _owl_missing "$f"; return; }
  [[ -d $dir ]] || { _owl_fails "there is no folder $dir, so tar will stop"; return; }
  if [[ $dir == . ]]; then c=; else c=${dir%/}/; fi
  while IFS= read -r e; do
    (( ${#make[@]} + ${#over[@]} >= BASHOWL_LIMIT )) && { more=1; break; }
    [[ $e == ./ || $e == . ]] && continue; e=${e#./}
    [[ $e == /* || $e == *'../'* ]] && { why="the archive has unusual paths in it"; return; }
    w=$c${e%/}
    if [[ $e == */ ]]; then
      if [[ ! -e $w ]]; then make+=("$w"); kind[$w]=d; elif [[ ! -d $w ]]; then why="a file is in the way of a folder"; return; fi
    elif [[ -d $w && ! -L $w ]]; then why="a folder is in the way of a file"; return
    elif [[ -e $w || -L $w ]]; then over+=("$w"); else make+=("$w"); fi
  done < <(tar -tf "$f" --force-local --quoting-style=literal 2>/dev/null)
  args+=("${make[@]}" "${over[@]}")
}
