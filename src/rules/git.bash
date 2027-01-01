# git: previewed for the commands that lose work: clean, reset --hard, checkout --, restore and branch -D
# kind: 1
# options: clean -f, clean -d, clean -x, clean -X, clean -q, clean -n, clean --force, clean --quiet, clean --dry-run, reset --hard,
#     reset --hard -q, reset --hard --quiet, checkout -- a.txt, checkout ., restore a.txt, restore -W a.txt,
#     restore --worktree a.txt, branch -D old
# declined: clean -i, clean -f -e x, clean -f --exclude=x, restore -S a.txt, restore --staged a.txt, restore -s HEAD a.txt,
#     restore -p a.txt
# folder: git init -q; echo one > a.txt; git add a.txt; git -c user.name=me -c user.email=me commit -qm 1; echo two >> a.txt; echo old > b.txt; git branch old
# examples:
#   $ git clean -f
#   deletes 1 file (4 B): b.txt
#   $ git clean
#   git clean does nothing without -f
#   $ git clean -n
#   $ git reset --hard
#   throws away changes in 1 file (8 B): a.txt
#   $ git reset --hard nowhere
#   nowhere is not a commit here
#   $ git checkout -- a.txt
#   throws away changes in 1 file (8 B): a.txt
#   $ git checkout .
#   throws away changes in 1 file (8 B): a.txt
#   $ git restore a.txt
#   throws away changes in 1 file (8 B): a.txt
#   $ git restore b.txt
#   git does not know all of these names, so it changes nothing
#   $ git branch -D old
#   old is fully merged, nothing is lost
#   $ git branch -D nowhere
#   there is no branch nowhere
#   $ git status

_owl_git() {
  (( $# )) || { last=fail; return; }
  local g=(git -c core.fsmonitor=false -c core.pager=cat -c core.quotepath=false) sub=$1 a b p k=(); shift
  last=unknown needs=folder unnamed=1                                # git decides by itself which files it changes
  [[ $sub == @(clean|reset|checkout|restore|branch) ]] || return
  _owl_words "$@" || return; local -x GIT_OPTIONAL_LOCKS=0 LC_ALL=C      # C: git's messages are translated otherwise
  type -P git >/dev/null || { _owl_fails "git is not installed here"; return; }
  "${g[@]}" rev-parse --git-dir &>/dev/null || { _owl_fails "this is not a git repository"; return; }
  case $sub in
    clean)
      _owl_only fdxXqn '--force|--quiet|--dry-run' 'ei' || return
      _owl_has n dry-run && return
      _owl_has f force || [[ $("${g[@]}" config --type=bool clean.requireForce 2>/dev/null) == false ]] || { _owl_fails "git clean does nothing without -f"; return; }
      for a in "${flags[@]}"; do [[ $a == --* ]] || a=${a//q/}; [[ $a == @(-[fdxX]*|--force) ]] && k+=("$a"); done   # a second -f counts: it takes other repositories too
      while IFS= read -r p; do [[ $p == 'Would remove '* ]] || continue; p=${p#Would remove }
        [[ $p == \"* ]] && p=${p:1:-1} && printf -v p "${p//%/%%}"          # git writes an odd name as "a\"b", and printf reads that the same way
        _owl_under "${p%/}"; del+=("${found[@]}"); done < <("${g[@]}" clean -n "${k[@]}" -- "${args[@]}" 2>/dev/null) ;;
    reset)
      _owl_has '' hard || return; _owl_only q '--hard|--quiet' || return
      (( ${#args[@]} > 1 )) && return
      [[ " $* " == *' -- '[^\ ]* ]] && { _owl_fails "git reset --hard takes no files"; return; }
      b=${args[0]:-HEAD}; "${g[@]}" rev-parse -q --verify "$b^{commit}" &>/dev/null || { _owl_fails "$b is not a commit here"; return; }
      while IFS=$'\t' read -r _ _ p; do chg+=("$p"); done < <("${g[@]}" diff --no-renames --no-ext-diff --no-textconv --numstat "$b" 2>/dev/null)
      what='throws away changes in'; a=$("${g[@]}" rev-list --count "$b..HEAD" 2>/dev/null)
      (( a )) && warn+=("drops $a commit$( (( a > 1 )) && echo s) from this branch") ;;
    checkout | restore)
      if [[ $sub == checkout ]]; then [[ " $* " == ' -- '* || " $* " == ' . '* ]] || return; _owl_only '' '' || return
      else _owl_only W '--worktree' 'Ssp' || return; fi
      (( ${#args[@]} )) || return
      "${g[@]}" ls-files --error-unmatch -- "${args[@]}" &>/dev/null || { _owl_fails "git does not know all of these names, so it changes nothing"; return; }
      while IFS=$'\t' read -r _ _ p; do chg+=("$p"); done < <("${g[@]}" diff --relative --no-renames --no-ext-diff --no-textconv --numstat -- "${args[@]}" 2>/dev/null); what='throws away changes in' ;;
    branch)
      _owl_has D '' || return
      for b in "${args[@]}"; do
        a=$("${g[@]}" rev-list --count "$b" --not --exclude="refs/heads/$b" --all 2>/dev/null) || { _owl_fails "there is no branch $b"; continue; }
        if (( a )); then warn+=("$b has $a commit$( (( a > 1 )) && echo s) that exist nowhere else"); else note+=("$b is fully merged, nothing is lost"); fi
      done ;;
  esac
}
