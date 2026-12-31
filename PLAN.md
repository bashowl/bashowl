# Plan

Milestones, in order. A box is ticked only after its check has been run and has passed.
Version 0.0 is the prototype. Each finished milestone becomes the next version: 0.1, 0.2, 0.3.

## 1. Previews people can trust (0.1)

- [ ] `make check-debian` passes three times in a row with new seeds. It includes commands that delete files.
- [ ] The git previews are compared on Debian too, in a test image that has git.
- [ ] The typing tests (`tests/live.py`, `tests/setups.py`, `tests/mirror.py`) can also run inside a container, and pass on Debian 12, 13 and testing.
- [ ] `tests/mirror.py` presses 20,000 random keys on each system without a difference. One turned up once on Debian 13, and 4,800 more keys did not bring it back.
- [ ] Everything also passes on Ubuntu 22.04, Ubuntu 24.04 and Fedora.
- [ ] It works next to bash-completion, fzf, starship and bash-preexec, loaded before or after them. With ble.sh it either works or stays out of the way. There is a test for each.
- [ ] The warning "$x is empty here" has a test with `rm`, inside a container.
- [ ] `rm` says when it will ask about a read-only file.
- [ ] GitHub runs all of this for every pull request, and the README shows the numbers for each system. Today it only compares previews that don't delete anything.

## 2. Previews for daily work (0.2)

- [ ] Fewer than 8% of the random commands end in "no preview", with no wrong previews. Today it is about 13%.
- [ ] These options work: `cp -u -b --parents`, `mv -u -b`, `sed -f -z`, `tar --strip-components`, unpacking only some files.
- [ ] Loops, `if`, `( )`, `{ }` and here-documents are either previewed or declined with a reason that makes sense to a beginner.
- [ ] Each command lives in its own file in `rules/`, with examples that are also its tests. The program loads just as fast as before.
- [ ] New: `ln -sf`, `truncate`, `unzip -o`, `rsync --delete`, `crontab -r`, `git push --force`, `git stash drop`, `git stash clear`, `apt remove`, `systemctl stop`, `docker volume rm`.
- [ ] Someone who has never seen the code can add a command with only CONTRIBUTING.md. Prove it by adding one that way.

## 3. Easy to install (0.3)

- [ ] A tag on GitHub builds the packages for amd64 and arm64. `lintian` finds no errors or warnings.
- [ ] Our own apt repository on GitHub Pages. In a clean Debian 12 and a clean Debian 13, the commands in the README install it, and `apt upgrade` brings a newer version.
- [ ] A manual page, and `bashowl help`.
- [ ] A proper Debian source package in `debian/`, with a test that Debian's own machines can run.
- [ ] Drafts of the two messages Debian needs, the intent to package and the request for a sponsor, in `docs/debian/`.

The date that matters: a new package must be in Debian testing before 15 April 2027 to be part of Debian 14.
Our own apt repository doesn't depend on that date, so it comes first.

## 4. More places

- [ ] AI coding tools can ask for a preview before they run a command. Claude Code first, as a hook that calls `bashowl explain`.
- [ ] zsh.
- [ ] fish.

## Needs a person

- Merge pull requests, and make each release on GitHub. Claude Code can't push tags from the browser.
- Make the key that signs the apt repository, and keep it private.
- Decide on 1 March 2027 whether version 0.x is good enough to freeze into Debian 14 for years.
- Send the two messages to Debian, and work with the sponsor.
- Invite people. Google Summer of Code asks for a project with 18 months of history and at least five active people, so January 2029
  is the first realistic time to apply.
