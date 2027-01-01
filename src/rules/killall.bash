# killall: stops every program with this name
# kind: 3
# options: -9, -KILL, -15, -TERM
# declined: another-name, -HUP, -e, -i, -I, -o 1h, -q, -r, -s KILL, -u root, -v, -w, -y 1h, -g, --wait
# folder: true
# examples:
#   $ killall no-such-program
#   no process matches no-such-program
#   $ killall -9 no-such-program
#   no process matches no-such-program
#   $ killall -i no-such-program
#   no preview: -i is not covered yet
#   $ killall -u root no-such-program
#   no preview: -u is not covered yet
#   $ killall $(cat name)
#   no preview: $(cat name) is only known once it runs

_owl_killall() { _owl_load pkill && _owl_pkill "$@"; }
