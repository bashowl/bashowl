# bashowl.bash - shows what a command will do while you type it, before you press Enter.
# To switch it on, add this line to the end of ~/.bashrc and open a new terminal:
#     [ -r /usr/share/bashowl/bashowl.bash ] && . /usr/share/bashowl/bashowl.bash
# To switch it off in one shell: bashowl off

if [[ $- == *i* && -n $BASH_VERSION && ${BASH_VERSINFO[0]} -ge 5 && ${TERM:-dumb} != dumb ]]; then
  _owl_home=${BASH_SOURCE[0]%/*} _owl_on= _owl_alias=
  if [[ ! -e /dev/fd/0 ]]; then
    echo "bashowl stays off: this system has no /dev/fd" >&2
  else
    shopt -q expand_aliases && _owl_alias=1
    shopt -u expand_aliases                       # so that an alias such as find=fd does not end up inside the engine
    for _owl_so in "$_owl_home/bashowl.so" /usr/lib/bashowl/bashowl.so; do
      if [[ ! $_owl_on && -r $_owl_so ]] && enable -f "$_owl_so" bashowl 2>/dev/null; then
        source "$_owl_home/engine.bash" && bashowl on && _owl_on=1
      fi
    done
    [[ $_owl_alias ]] && shopt -s expand_aliases
    [[ $_owl_on ]] || echo "bashowl stays off: this version of bash cannot load it" >&2
  fi
  unset _owl_home _owl_so _owl_on _owl_alias
fi
