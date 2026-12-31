"""A plain bash and one with the plugin get the same random keys. The line and the cursor must match after every key.

python3 tests/mirror.py KEYS SEED
python3 tests/mirror.py KEYS SEED --image bashowl-test:13    inside a throwaway Debian (podman or docker)
sudo python3 tests/mirror.py KEYS SEED FOLDER    inside an unpacked Debian system, with chroot
"""

import sys, os, random

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import live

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
bad = 0
steps = 0
shown = 0
while steps < N:
    k = dict(
        cols=R.choice([40, 57, 74, 100]),
        rows=40,
        ps1=R.choice(['$ ', r'\W $ ', r'\[\e[1;32m\]you@debian\[\e[0m\]:\[\e[34m\]\w\[\e[0m\]\$ ', r'\n\W\n> ']),
    )
    a, b = live.T(C, deb, False, extra=live.ONE_NAME, **k), live.T(C, deb, True, **k)
    log = []
    for t in (a, b):
        t.type("HISTFILE=; echo one")
        t.send('\r')
        t.pump(0.1)
        t.type("echo a longer line from the history that will wrap in a narrow window, twice even")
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
            t.pump(0.045)
        log.append(w)
        steps += 1
        L = a.lines()
        while L and not L[-1]:
            L.pop()
        n = max(len(L), a.screen.cursor.y + 1)
        L = a.lines()[:n]
        M = b.lines()
        rest = [x for x in M[n:] if x]
        shown += bool(rest)
        if (
            M[:n] != L
            or (a.screen.cursor.x, a.screen.cursor.y) != (b.screen.cursor.x, b.screen.cursor.y)
            or any(not x.startswith('  ') for x in rest)
        ):
            for t in (a, b):
                t.pump(0.4)
            M = b.lines()
            L = a.lines()[:n]
            if M[:n] != L or (a.screen.cursor.x, a.screen.cursor.y) != (b.screen.cursor.x, b.screen.cursor.y):
                bad += 1
                print(
                    name,
                    'DIFFERENT after',
                    log[-6:],
                    k,
                    '\n  plain :',
                    a.screen.cursor.y,
                    a.screen.cursor.x,
                    L,
                    '\n  plugin:',
                    b.screen.cursor.y,
                    b.screen.cursor.x,
                    [x for x in M if x],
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
print(name, '|', steps, 'random keys, previews on screen after', shown, 'of them, differences from plain bash:', bad)
sys.exit(bool(bad))
