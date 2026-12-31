#!/bin/sh
# Runs only when the plugin is not switched on in this shell; once it is on, "bashowl" is a bash builtin.
f=/usr/share/bashowl/bashowl.bash
cat <<END
bashowl is installed, but not switched on in this shell.

To switch it on for good, run this line and open a new terminal:

    echo '[ -r $f ] && . $f' >> ~/.bashrc

To try it only here:

    . $f
END
