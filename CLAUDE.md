# bashowl

Shows what a command will do while someone types it in bash. A wrong preview is worse than none.

## Commands

- Build: `make` (needs only gcc)
- Quick check, about 15 seconds: `make check`
- All checks in Debian containers, with commands that delete files: `make check-debian` (needs podman or docker)
- Typing in a real terminal: `python3 tests/live.py`, `python3 tests/setups.py`, `python3 tests/mirror.py 900 1` (need pyte: `sudo apt install python3-pyte`)
- The page's demo against the real tool: `node tests/demo.mjs`
- One preview as text: `make && bash --norc -c 'enable -f src/bashowl.so bashowl; . src/engine.bash; bashowl explain "mv a b"'`
- The one-file version: `make try` writes docs/try-bashowl.sh. Rebuild it after every change in src/.

## How a change gets in

- Take one box from PLAN.md at a time, on its own branch, in small commits.
- When the checks pass, open a pull request. Put the numbers they printed in its description, and tick the box in the same pull request.
- Push only your own branch. A person merges, tags and releases.

## In a cloud session

- Docker is there but not running. Start it with `dockerd > /tmp/dockerd.log 2>&1 &`.
- The typing tests need pyte: `pip install --break-system-packages pyte`.
- Everything starts as root. `tests/truth.py` steps down to an ordinary user by itself.

## Rules

- Never run what the user is typing, and never expand anything that could run code.
- When unsure, set `why` and stop. Never guess, and never show nothing when something went wrong.
- Test commands that delete files only through `tests/truth.py --image`. Never on this computer.
- Never loosen a test to make it pass. Fix the preview, or decline it with a clear reason.
- Test the plugin the way people load it: from the startup file, in a real terminal. Loading it at the prompt hides bugs.
- No paid services, no network use, no telemetry, nothing extra for users to install.
- Text on screen is plain English: short, lower case, no jargon.

## Traps we already fell into

- readline: if `rl_redisplay_function` is set while readline starts, or when TERM changes, it never learns what the terminal can do. Ctrl-L and long lines break. So the hook is in place only while waiting for a key.
- bash points `prompt_string_pointer` at PS2 right after it prints PS1. Compare `current_prompt_string` with `ps1_prompt` instead.
- Ctrl-C: drop our rows, call `rl_check_signals()`, then `rl_signal_event_hook`, which jumps to a new prompt. In any other order the shell hangs or the rows come back.
- A resized window: hand drawing back to readline for that moment, or it prints the line twice.
- A long line can wrap onto our rows. readline doesn't know they are there, so we clear them.
- `<( ... )` is read again when it runs, so an alias such as `find=fd` leaks in unless aliases are off in the copy.
- Names inside the engine can hide the user's own. Declare every one `local`, and expand words only with `bashowl expand`, which uses the user's names.
- bash collects every finished child by itself. When we wait for one, block SIGCHLD first, or on a busy computer bash is sometimes quicker and we report a failure that never happened.
- The copy of the shell must drop all traps. Tools such as bash-preexec use a DEBUG trap and would record commands nobody ran.
- Test as an ordinary user, not as root. Root never meets a permission problem, and that hid real mistakes: `chmod -R 600 folder` locks its owner out halfway, `cp` can't replace a read-only file but `mv` can, and `sudo` does not cover a `>`.
- git's messages are translated. Read them with LC_ALL=C.
- `history_tokenize` splits `&>>` into `&>` and `>`.
