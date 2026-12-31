# Help build bashowl

You need Linux, `gcc`, `make` and `python3`. Build it and check that everything works:

```
make
make check
```

`make check` makes up 1,000 random commands, asks for each preview, really runs the command in a scratch folder under
`/tmp`, and compares. It takes about 15 seconds and never deletes anything.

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

3. **Teach the test** to make up such commands: add one line to `cmd()` in `tests/truth.py`. Include the odd cases: files that
   aren't there, folders, names with spaces, variables, wildcards. If your command can write the same text a file already has,
   add its name next to `'tee'` further down too.

4. **Run** `make check` until it passes several times. Then see it for yourself: `make try && bash docs/try-bashowl.sh` opens
   a practice shell with your version.

Then open a pull request. GitHub runs the same check on Ubuntu and on Debian 12, 13 and testing, and shows the result there.

If your command deletes files, its test runs only inside a container. Install one (`sudo apt install podman`) and run:

```
python3 tests/truth.py 1000 --image debian:13 --removals
```

The container has no network and sees nothing of your computer except one new folder.

## Two rules

- **Never run what the user is typing**, and never expand anything that could run code.
- **When you aren't sure, say so.** Set `why`. A wrong preview is worse than none.

## How it works

`src/bashowl.c` is a plugin that bash loads into itself. It hooks into readline, the part of bash that draws the line
you type. When the line starts with a command it knows, it makes a copy of your shell in the background. In that copy,
`src/engine.bash` reads the line, looks at the files, and sends back up to seven rows of text. The plugin draws them under
the line and removes them when you press Enter. Typing never waits for any of this.

`CLAUDE.md` lists the traps we already fell into. Read it before you change the plugin.
