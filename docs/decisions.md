# Decisions

One line for each choice, newest last.

- docs/coverage.md lists the packages Debian calls required, important or standard, with what they depend on and recommend, because that is what the installer puts on a computer without a desktop.
- A command that does several things has the kind of its most dangerous use: `date` is kind 1 because of `date -s`.
- Editors, network clients and programs that keep running are kind 5: what they do is decided after Enter, so nobody can know in advance.
- Commands that change only the current shell, such as `cd` and `alias`, are kind 4: nothing is lost when the terminal closes.
- docs/coverage.md is written by hand until version 0.2, which makes it from one list.
- The dim line for commands without a preview is a box in 0.2, because it needs that list.
- `find -delete` is previewed by the same `find`, with `-delete` swapped for printing the name in the same place, so find itself decides what matches.
- `find -delete` gets no preview when a match depends on what is already gone: `-quit`, `-links`, `-xtype` other than `l`, folders inside each other, or `-empty` on a folder that empties on the way.
- `rm` and `chmod` work through their names in order, so the preview does too. When a name goes through a link or `..`, the answer is "no preview".
- `sed -i` with a file that comes up twice, or that is also another one's backup, gets no preview: the second pass reads what the first one wrote.
- Every run of tests/truth.py also tries a fixed list, `KNOWN`, with every mistake we made once. A random test alone can miss them.
- The web page's demo knows `-delete` only at the end of the line, and says so otherwise.
- The test images are built on the computer that runs the tests, from tests/Dockerfile. Nothing has to be published or trusted, and no account is needed.
- `tests/truth.py --image bashowl-test:13` builds its image by itself, and stops if git is missing or an ordinary user can't use sudo there. A check that was left out must not look like one that passed.
- In the test images every user may use sudo without a password, because the tests run under whatever user id the person has.
- "$x is empty here" also stands above "no preview", because that is when an ordinary user would miss it: `rm -rf $x/*` reaches files that belong to root.
- For `rm -rf /` the preview says both that it is your entire system and that rm refuses it, so that the warning stays when a variable is empty.
- tests/empty.py copies the plugin into its containers instead of sharing the folder, because its commands delete the whole system as root.
- `cp -r` with two different folders of the same name gets no preview: cp merges them, and which file wins depends on the order.
- `mv` and `cp` compare names by their real folder and last part, because that is how they decide whether two names are the same file.
- When `-n` makes `mv` or `cp` leave a file alone, what follows `&&` gets no preview: coreutils 9.2 to 9.4 end with an error there, other versions don't.
- With `--image`, a typing test runs whole inside the container, Python and screen included, because it makes files and looks at processes next to the shell it types into.
- The typing tests end with an error when something is wrong, so that `make` and GitHub can notice. Before, they only printed it.
- When rm asks about read-only files follows what it does on Debian 12, 13 and testing: you may not write to the file, rm isn't root, there is no `-f`, and its input is a terminal. tests/asks.py checks each of these against the real rm.
- `rm -r` with a folder you may not read gets no preview: it depends on what is inside, and Debian 12 and 13 ask different questions there.
- Past the 5,000 files we count, the row says that rm may ask about others, because we haven't looked at them.
- The plugin keeps the text of engine.bash and only the copies of the shell run it. A preview takes about 3 ms longer, a new terminal opens about 3 ms sooner, and Tab, `set` and `declare -F` show nothing of ours but the command `bashowl`.
- tests/mirror.py gives the plain bash a command named `bashowl` too, so that Tab must offer exactly the same in both.
- Ctrl-C while bash is still busy with the keys before it ends differently in two plain shells too, so tests/mirror.py waits after each key, and longer after Tab.
- When a Tab list fills the window, a preview scrolls it up by as many rows as it needs. tests/mirror.py allows up to seven there, and still compares every other row.
- With `set -k` there is no preview: bash then takes every `x=y` away from the command, wherever it stands.
