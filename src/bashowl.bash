# bashowl.bash - shows what a command will do while you type it, before you press Enter.
# To switch it on, add this line to the end of ~/.bashrc and open a new terminal:
#     [ -r /usr/share/bashowl/bashowl.bash ] && . /usr/share/bashowl/bashowl.bash
# To switch it off in one shell: bashowl off

if [[ $- == *i* && -n $BASH_VERSION && ${BASH_VERSINFO[0]} -ge 5 && ${TERM:-dumb} != dumb ]]; then
  _owl_home=${BASH_SOURCE[0]%/*} _owl_loaded=
  if [[ ! -e /dev/fd/0 ]]; then
    echo "bashowl stays off: this system has no /dev/fd" >&2
  else
    for _owl_so in "$_owl_home/bashowl.so" /usr/lib/bashowl/bashowl.so; do
      if [[ ! $_owl_loaded && -r $_owl_so ]] && enable -f "$_owl_so" bashowl 2>/dev/null; then
        _owl_loaded=1; bashowl on "$_owl_home/engine.bash"     # it is only read here, and runs in copies of this shell
      fi
    done
    [[ $_owl_loaded ]] || echo "bashowl stays off: this version of bash cannot load it" >&2
    [[ ! $_owl_loaded || ! ${BLE_VERSION-} ]] || echo "bashowl shows nothing while ble.sh draws the line" >&2
  fi
  unset _owl_home _owl_so _owl_loaded
fi
