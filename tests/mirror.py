"""A plain bash and one with the plugin get the same random keys. The line and the cursor must match after every key.

python3 tests/mirror.py KEYS SEED
python3 tests/mirror.py KEYS SEED --image bashowl-test:13    inside a throwaway Debian (podman or docker)
python3 tests/mirror.py KEYS SEED --beside "fzf, before" --image bashowl-test:13    both shells also load fzf, before bashowl or after it
sudo python3 tests/mirror.py KEYS SEED FOLDER    inside an unpacked Debian system, with chroot
"""

import sys, os, random

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import live

tool = order = ''
if '--beside' in sys.argv:
    at = sys.argv.index('--beside')
    tool, order = sys.argv[at + 1].split(', ')
    del sys.argv[at : at + 2]
if tool == 'ble.sh':  # its suggestions come a moment after a key, and never at the same moment in two shells
    live.TOOLS[tool] += ' bleopt complete_auto_complete=;'
N = int(sys.argv[1])
R = random.Random(int(sys.argv[2]))
deb = sys.argv[3] if len(sys.argv) > 3 else ''
D = live.setup(deb)
C = D[len(deb) :]
name = live.system(deb)
keys = {
    'Home': '\x01',
    'End': '\x05',
    'left': '\x1b[D',
    'right': '\x1b[C',
    'word left': '\x1bb',
    'word right': '\x1bf',
    'backspace': '\x7f',
    'Delete': '\x1b[3~',
    'Ctrl-W': '\x17',
    'Ctrl-K': '\x0b',
    'Ctrl-Y': '\x19',
    'undo': '\x1f',
    'up': '\x1b[A',
    'down': '\x1b[B',
    'swap': '\x14',
    'upper': '\x1bu',
    'Ctrl-L': '\x0c',
    'Ctrl-C': '\x03',
    'Tab': '\t',
    'Tab twice': '\t\t',
}
if tool == 'ble.sh':
    del keys['undo']  # how much it takes back depends on the moment: two shells with only ble.sh differ too
if 'fzf' in tool or tool == 'all four':
    keys.update({'Ctrl-T': '\x14', 'Ctrl-R': '\x12', 'Alt-C': '\x1bc', 'Esc': '\x1b'})
text = [
    'mv draft.txt ',
    'cp *.log ',
    'notes.txt ',
    'build/',
    'src/main.c ',
    'chmod 600 ',
    'sed -i s/a/b/ app.conf ',
    '&& ',
    'x',
    'é',
    '"a b" ',
    '$HOME/',
    '> out.txt ',
    'averyverylongfoldernamethatwraps/',
    'echo ',
]
ROWS = 40
PAUSE = 1.2 if tool == 'ble.sh' else 0.3  # ble.sh needs about 0.6 seconds for a list, and takes an Enter that comes too soon for pasted text


bad = 0
steps = 0
shown = 0
while steps < N:
    k = dict(
        cols=R.choice([40, 57, 74, 100]),
        rows=ROWS,
        ps1=R.choice(['$ ', r'\W $ ', r'\[\e[1;32m\]you@debian\[\e[0m\]:\[\e[34m\]\w\[\e[0m\]\$ ', r'\n\W\n> ']),
    )
    first, late = (live.TOOLS[tool], '') if order == 'before' else ('', live.TOOLS[tool] if tool else '')
    a, b = live.T(C, deb, False, extra=live.ONE_NAME + first, late=late, **k), live.T(C, deb, True, extra=first, late=late, **k)
    log = []
    for t in (a, b):
        t.type("HISTFILE=; echo one")
        t.pump(PAUSE)
        t.send('\r')
        t.pump(0.1)
        t.type("echo a longer line from the history that will wrap in a narrow window, twice even")
        t.pump(PAUSE)
        t.send('\r')
        t.pump(0.15)
        t.send('\x0c')
        t.pump(0.1)
    for _ in range(60):
        if R.random() < 0.55:
            w = s = R.choice(text)
        else:
            w = R.choice(list(keys))
            s = keys[w]
        for t in (a, b):
            t.send(s)
        for t in (a, b):
            t.pump(PAUSE if '\t' in s else 0.045)  # Ctrl-C while bash still looks for names ends differently in any two shells
        log.append(w)
        steps += 1
        same, rest, n = live.compare(a, b, ROWS)
        shown += bool(rest)
        if not same or any(not x.startswith('  ') for x in rest):
            for t in (a, b):
                t.pump(0.4)
            same, _, n = live.compare(a, b, ROWS)
            if not same:
                bad += 1
                print(
                    name,
                    'DIFFERENT after',
                    log[-6:],
                    k,
                    '\n  plain :',
                    a.screen.cursor.y,
                    a.screen.cursor.x,
                    a.lines()[:n],
                    '\n  plugin:',
                    b.screen.cursor.y,
                    b.screen.cursor.x,
                    [x for x in b.lines() if x],
                )
                break
        if n > 28:
            for t in (a, b):
                t.send('\x03')
                t.pump(0.1)
                t.send('\x0c')
                t.pump(0.1)
    a.close()
    b.close()
    if bad > 5:
        break
print(name, '|', *([f'{tool}, loaded {order} bashowl |'] if tool else []), steps, 'random keys, previews on screen after', shown, 'of them, differences from plain bash:', bad)
sys.exit(bool(bad))
