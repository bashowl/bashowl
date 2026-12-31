# Decisions

One line for each choice, newest last.

- docs/coverage.md lists the packages Debian calls required, important or standard, with what they depend on and recommend, because that is what the installer puts on a computer without a desktop.
- A command that does several things has the kind of its most dangerous use: `date` is kind 1 because of `date -s`.
- Editors, network clients and programs that keep running are kind 5: what they do is decided after Enter, so nobody can know in advance.
- Commands that change only the current shell, such as `cd` and `alias`, are kind 4: nothing is lost when the terminal closes.
- docs/coverage.md is written by hand until version 0.2, which makes it from one list.
- The dim line for commands without a preview is a box in 0.2, because it needs that list.
- The test images are built on the computer that runs the tests, from tests/Dockerfile. Nothing has to be published or trusted, and no account is needed.
- `tests/truth.py --image bashowl-test:13` builds its image by itself, and stops if git is missing or an ordinary user can't use sudo there. A check that was left out must not look like one that passed.
- In the test images every user may use sudo without a password, because the tests run under whatever user id the person has.
