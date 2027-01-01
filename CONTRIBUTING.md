# Help build bashowl

You need Linux, `gcc`, `make` and `python3`. Build it and check that everything works:

```
make
make check
```

`make check` makes up 1,000 random commands, asks for each preview, really runs the command in a scratch folder under
`/tmp`, and compares. It takes about 15 seconds and never deletes anything. First it checks that `bashowl help` and the manual page,
`src/bashowl.1`, name every setting and command. The list of commands with a preview gets into both by itself.

## The five kinds of commands

A command is supported when bashowl gives the right answer for its kind, for every option in its manual page.

| Kind | Examples | The right answer |
|---|---|---|
| 1. Changes things, and reading shows what | `rm`, `mv`, `ln`, `mkfs` | exactly what will change |
| 2. Can be asked to simulate | `apt-get -s` | what the tool says would change |
| 3. Can be looked up | `systemctl stop`, `kill`, `umount` | what is running, who uses it, what depends on it |
| 4. Only reads | `ls`, `cat`, `grep` | nothing at all |
| 5. Runs other code | `./install.sh`, `python app.py`, `ssh` | one line that says what would run; for `bash -c 'rm x'`, what is inside |

Kind 2 has conditions: the manual promises that nothing changes, it needs no root and no network, it runs no code from the folder, and
it answers in time. `make -n` fails them, because it can still run parts of the Makefile.

[docs/coverage.md](docs/coverage.md) lists every command with its kind and what works today. Pick one that says "no" or "partly". The
ones people use most, or that do the most damage, come first. [PLAN.md](PLAN.md) has the order.

## Add a command

This is the best way to start. Every command is one small function in `src/engine.bash`. Here is how `tee` was added:

1. **Write the function** `_owl_tee` in part 2 of the file. It gets the words after the command name, and it fills lists:

   | List | Meaning | On screen |
   |---|---|---|
   | `del` | files that would go | deletes ... |
   | `over` | files that would be replaced | overwrites ... |
   | `make` | files that would appear | creates ... |
   | `chg` | files that would change, with `what` saying how | changes ... |
   | `moved` | pairs: from, to | moves ... to ... |
   | `warn`, `note` | sentences: important, less important | as written |
   | `why` | you can't be sure | no preview: ... |

   Start with `_owl_words "$@" && _owl_only LETTERS LONG-OPTIONS || return`. The first part turns the words into names, the
   way bash would. The second part stops with "not covered yet" when it meets an option you don't handle.
   For a command that would end with an error, call `_owl_fails "why it fails"`. Permissions are checked for you afterwards, in
   `_owl_allowed`. Look there if your command replaces files, as `mv` does, instead of writing into them.

2. **Add its name** to the list `BASHOWL_COMMANDS` at the top of the file.

3. **Teach the test** to make up such commands: add a part to `one_cmd()` in `tests/truth.py`. `options()` picks options, `names()` picks files,
   often the same one twice or a folder with what is in it, and `mix()` puts them in any order. Include the odd cases: files that
   aren't there, folders, names with spaces, variables, wildcards. When you fix a wrong preview, add its command to `KNOWN` there. If your command can write the same text a file already has,
   add its name next to `'tee'` further down too.

4. **Run** `make check` until it passes several times. Then see it for yourself: `make try && bash docs/try-bashowl.sh` opens
   a practice shell with your version.

5. **Change its line** in docs/coverage.md.

Then open a pull request. GitHub runs every check on all six systems, in containers and also with commands that delete files. That takes
about ten minutes. A check that fails turns the pull request red, and the summary of the run shows the numbers for each system.

The commands are new in every run, so a run can also find an old mistake that has nothing to do with your change. The line above it
names the seed: `python3 tests/truth.py 1000 --seed 563182` makes up the same commands again.

If your command deletes files or needs root, its test runs only inside a container. Install one (`sudo apt install podman`) and run:

```
python3 tests/truth.py 1000 --image bashowl-test:13 --removals
```

The first run makes that image from `tests/Dockerfile`: Debian 13 with git, sudo and what the typing tests need. It downloads them
from Debian, so it takes a minute or two. `bashowl-test:12` and `bashowl-test:testing` work the same way, and so
do `bashowl-test:ubuntu-22.04`, `bashowl-test:ubuntu-24.04` and `bashowl-test:fedora`. `make check-others` runs those three. The tests need `git` on your computer too.

The container has no network and sees nothing of your computer except one new folder.

If you change how rows are drawn or when they appear, type into a real terminal too: `make -j9 -O check-typing` does that in all six
systems, in about six minutes.

Version 0.2 gives each command its own file, and these steps change then.

## When a command is finished

A pull request may cover less than this. docs/coverage.md says "partly" until all of it is true:

- You have read its manual page on Debian 12, 13 and testing. Every option is handled, harmless, or declined with a reason.
- It has at least ten examples with the odd cases: missing files, folders, links, names with spaces, line breaks or a leading dash,
  variables, wildcards, missing permissions.
- The random test makes up commands with all its options, in any order, and with the same file twice. 1,000 runs on each system, inside
  containers, without one wrong preview.
- It also works behind sudo, in a pipe, after `cd`, through an alias and in a root shell.
- It takes under 20 ms in a normal folder, and under 300 ms in a folder with 100,000 files or when it asks another tool.

## Two rules

- **Never run what the user is typing**, and never expand anything that could run code.
- **When you aren't sure, say so.** Set `why`. A wrong preview is worse than none.

## How it works

`src/bashowl.c` is a plugin that bash loads into itself. It hooks into readline, the part of bash that draws the line
you type. When the line starts with a command it knows, it makes a copy of your shell in the background. In that copy,
`src/engine.bash` is loaded, reads the line, looks at the files, and sends back up to seven rows of text. The plugin draws them under
the line and removes them when you press Enter. Typing never waits for any of this.

`CLAUDE.md` lists the traps we already fell into. Read it before you change the plugin.
