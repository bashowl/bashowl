# Changes

## Not released yet

Wrong previews that are fixed:

- `find . -delete -name '*.log'` deletes everything, because find reads its words in order. The preview named only the logs. Also
  fixed: `-delete` used twice, `-prune`, `-print`, a missing folder, and `find ./ -delete`.
- `rm -d build/* build` deletes `build` too, once it is empty. The preview said rm would refuse.
- `rm -I` asks only with more than three names or with `-r`, and the last of `-f`, `-i` and `-I` decides. The preview always said it asks.
- `chmod 600 src src/main.c` closes the folder first and then can't reach the file. The preview showed both as changed.
- `sed -i` stops at the first folder it meets, as in `sed -i s/a/b/ *`. The preview showed the files after it as changed.
- `dd` from a file you may not read stops before it writes anything. The preview showed the other file as created or replaced.
- `mv notes.txt link.txt`, where `link.txt` is a link to `notes.txt`, replaces the link. The preview said they are the same file.
- `cp -r docs/* docs src/` copies a folder inside `docs` only once and refuses the second copy. The preview showed both.
- `cp a.log a.log docs` copies the file once and is no error. The preview said cp refuses.
- `cp` without `-r` skips a link to a folder. The preview showed the link as copied.
- `cp -r` and `mv` of a folder onto a link are refused. The preview showed files behind the link as changed.
- `mv build// src` and `cp -r -- -dir new`: slashes at the end and a dash in front gave a wrong target.
- `rm`, `chmod` and `tee` count a file once, also when it comes up twice as `a.log ./a.log`.

When rm asks:

- `rm` says when it will ask about a read-only file, and how many there are. It knows when rm won't ask: with `-f`, with `sudo`,
  as root, and when its input isn't a terminal, as in `ls | rm a.log`.
- "it will ask before deleting" could fall off the end when several names had mistakes. It now comes first.
- `echo hi |& rm a.log` was read as two separate commands.

New "no preview" answers, where the answer isn't clear:

- `rm -r` with a folder you may not look inside. The preview showed it as deleted, but rm mostly fails there.
- `0<&-` and the like. The preview took them for file names.
- `sed -i` with the same file twice, or with a file that is also the backup of another.
- `find -delete` with `-quit`, `-links`, `-L`, folders inside each other, or some mixes with `-empty`, `-xtype` or `-writable`.
- `mv` or `cp -r` with two different folders of the same name, or `cp -r` with a name inside a folder that an earlier one changes.
- What comes after `&&` or `||` when `mv -n` or `cp -n` leaves a file alone: some versions, such as mv on Ubuntu 24.04, call that an error.
- `chmod -h`, which Debian testing has. The preview took `-h` for the permissions to set.
- `rm` with several names, when one goes through a link or `..` after a folder that is deleted first.

When a variable is empty:

- As an ordinary user, `rm -rf $x/*` said only "no preview: you may not change what is in /". It now says "$x is empty here" too, as
  every "no preview" does.
- `rm -rf /` said "this is your entire system", but not that rm refuses it. So in `rm -rf / && rm a.log` the preview showed a.log as deleted.
  With `--no-preserve-root`, which rm obeys, it now shows what would go.
- `cd $x && rm -rf *` goes to your home folder when x is empty. The preview showed the files of the folder you were in.
- `: ${x:=build}; rm -rf $x/` and `printf -v x build; rm -rf $x/` said that x is empty. They now get "no preview".

In your shell:

- Pressing Tab twice where a command goes listed 38 inner functions of bashowl, such as `_owl_rm`. `set` and `declare -F` did too. They
  are gone. The only name it adds is the command `bashowl`.
- With `set -k`, no preview came at all, without a reason. It now says "no preview: set -k is on".

## 0.0

The first version people can try. It is a prototype for bash.

- Previews for rm, mv, cp, find -delete, sed -i, chmod, tar, dd, tee, file redirects, kill,
  and the git commands that throw work away.
- One file to try it without installing: try-bashowl.sh.
