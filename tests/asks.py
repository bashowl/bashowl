"""Does the preview say when rm will ask about a read-only file?

Types commands into a real bash in a container, where bashowl is loaded from the startup file, and reads the rows on the
screen. Then it presses Enter, answers yes to everything rm asks, and compares: how many read-only files rm asked about,
and whether the one named in the row is among them.

    python3 tests/asks.py                           Debian, Ubuntu and Fedora (needs podman or docker, and pyte)
    python3 tests/asks.py 200 --seed 7 --system 13  200 made-up lines on one system, the same ones as last time
"""

import argparse, concurrent.futures, os, random, re, select, sys, time
import images
from empty import TOOL, Box, rows

START = r"""
useradd -m me; cd /home/me
cat > .bashrc <<'RC'
PS1='> '; f=ro; alias del='rm -r'
[[ $SMALL ]] && BASHOWL_LIMIT=3
new() { # the folder every line starts in
  cd /home/me; chmod -R u+rwX work; rm -rf work; mkdir -p work/{d/sub,many,shut,full,dark,blind,list}; cd work
  touch a.log b.log ro 'my ro.txt' ./-odd zero write d/{x,y} d/sub/z many/{1,2,3,4,5,6} full/x; mkfifo pipe
  sudo install -m 644 /dev/null theirs; ln -s ro link; ln -s d dlink; ln -s nowhere broken
  chmod 444 ro 'my ro.txt' ./-odd d/x d/sub/z many/[1-4] pipe; chmod 0 zero dark; chmod 222 write; chmod 300 blind
  chmod 555 shut full; chmod 444 list; clear; echo ready
} 2>/dev/null
source /opt/bashowl/bashowl.bash
RC
chown -R me .; export HOME=/home/me
if [ "$1" = root ]; then exec bash -i; fi
[ "$1" = small ] && export SMALL=1
exec setpriv --reuid me --regid me --clear-groups bash -i
"""

LINES = [  # where the rule has an edge
    'rm ro', 'rm a.log', 'rm ro a.log theirs', 'rm "my ro.txt"', 'rm -- -odd ro', 'rm ./ro', 'rm $f', 'rm *o', 'rm pipe', 'rm write',
    'rm zero', 'rm link', 'rm broken ro', 'rm ro ./ro', 'rm nofile a b c ro', 'rm -i nofile a b c ro', 'rm -I nofile a b c ro', 'rm d ro', 'rm -r d', 'rm -r d/ d/x', 'rm -r dlink', 'rm many/*',
    'rm -r many d ro', 'rm -r shut', 'rm -d shut', 'rm -r list', 'rm shut', 'rm -f ro', 'rm -rf d shut', 'rm -i ro', 'rm -I ro', 'rm -rI d',
    'rm -I ro a.log b.log theirs', 'rm -fI ro', 'rm -If ro', 'rm -fi ro', 'rm --interactive=never ro', 'rm --interactive=never -I ro',
    'rm -f --interactive=once ro', 'rm -i --interactive=never ro', 'rm ro < /dev/null', 'rm ro < /dev/tty', 'rm ro 0< a.log', 'rm ro 3< a.log',
    'rm ro <<< y', 'rm -v ro zero write | cat', 'rm --interactive=once -v -I ro *o write | cat', 'echo y | rm ro', 'echo y | rm -i ro', 'echo y | rm ro < /dev/tty', 'echo y |& rm ro theirs', 'rm ro | cat', 'rm -v *o full d/sub/z | cat',
    'nohup rm ro; cat nohup.out; echo', 'nohup rm ro < /dev/tty; cat nohup.out; echo', 'env rm ro', 'command rm ro', 'x=1 rm ro', 'sudo rm ro', 'sudo rm -r d', 'del d', 'cd d && rm x y',
    'rm ro && rm theirs', 'rm a.log; rm ro', 'false || rm ro', 'rm ro > out', 'rm ro > nodir/x', 'cat ro | rm a.log; rm ro',
]  # fmt: skip
DECLINED = ['rm -r full', 'rm -r dark', 'rm -rf dark', 'rm -d dark', 'rm -r blind', 'rm ro <&-', 'rm ro 0<&-', 'rm ro < $(ls)']
SMALL = ['rm -r many', 'rm -r d many ro', 'rm a.log b.log write', 'rm a.log b.log write ro', 'rm -rf many', 'rm ro']  # the count stops at 3
OPTIONS = ['-r', '-R', '-f', '-I', '-i', '-d', '-v', '-rf', '-rI', '-fI', '--force', '--recursive', '--dir', '--interactive=once']
OPTIONS += ['--interactive=never', '--interactive', '--interactive=always', '--one-file-system']
NAMES = ['a.log', 'b.log', 'ro', '"my ro.txt"', './-odd', 'zero', 'write', 'theirs', 'pipe', 'link', 'dlink', 'broken', 'nofile', '$f', './ro']
NAMES += ['d', 'd/', 'd/x', 'd/sub', 'd/sub/z', 'd/*', 'many', 'many/*', 'many/[3-6]', 'shut', 'full', 'list', 'dark', 'blind', '*o', '*.log']
AROUND = ['%s'] * 6 + ['%s < /dev/null', 'ls | %s', 'nohup %s; cat nohup.out; echo', 'sudo %s', '%s < /dev/tty', '%s | cat', 'true && %s', 'command %s']


def made_up(r):
    words = r.choices(OPTIONS, k=r.choice([0, 1, 1, 2, 3])) + r.choices(NAMES, k=r.choice([1, 1, 2, 3, 4]))
    if r.random() < 0.2:
        r.shuffle(words)  # rm takes options after names too
    return r.choice(AROUND) % ' '.join(['rm', *words])


# What "rm -v *o full d/sub/z | cat" really printed once on Ubuntu 24.04: two lines from cat behind the last question.
BEHIND = """rm: cannot remove 'full': Is a directory
rm: remove write-protected regular empty file 'd/sub/z'? removed 'ro'
removed 'zero'
"""


def asking(text, quiet):
    """Does rm wait for an answer? text is what came since the last one."""
    # with "rm -v ... | cat", what cat prints can land behind the question, and then rm waits in silence
    return re.search(r'\? $', text) or quiet and re.search(r"rm: .*'\? (.*\n)+$", text)


def run(t):
    """Presses Enter and answers yes until the prompt is back. Returns what rm asked."""
    got, answered, end = '', 0, time.time() + 20
    t.send('\r')
    while time.time() < end:
        quiet = not select.select([t.fd], [], [], 0.1)[0]
        if not quiet:
            data = os.read(t.fd, 65536)
            t.stream.feed(data)
            got += data.decode(errors='replace')
        clean = re.sub(r'\x1b\[[?0-9;]*[A-Za-z]|\r', '', got)
        if asking(clean[answered:], quiet):
            answered = len(clean)
            t.send('y\r')
        elif re.search(r'(\n|\? )> $', clean):  # at the end of its input, rm stops behind its question
            return re.findall(r'rm: ((?:remove|descend into|attempt removal of) .*?)\? ', clean), clean
    return None, got


def wrong(said, asked):
    """What is wrong with the rows, compared with what rm asked."""
    about = [re.search("(?:write-protected|inaccessible) .*?'(.*)'$", q) for q in asked]
    about = [m[1].removeprefix('./') for m in about if m]
    once = [q for q in asked if re.match(r'remove \d+ arguments?', q)]
    text = '\n'.join(said)
    if bool(once) != ('it will ask once' in text):
        return 'asking once'
    if 'it will ask before deleting' in text:
        return '' if asked else 'rm does not ask'
    if len(asked) != len(about) + len(once):
        return 'rm asks about more than read-only files'
    if 'read-only files, if there are any' in text:
        return ''
    named = [m for l in said if (m := re.fullmatch(r'(.*?)(?: and (\d+) more| and (maybe others))? (?:is|are) read-only, so rm will ask about .*', l))]
    if any(m[1] not in about for m in named):
        return 'the wrong file is named'
    if any(m[3] for m in named):
        return ''
    return '' if sum(1 + int(m[2] or 0) for m in named) == len(about) else 'the number of read-only files'


def group(job):
    """Some lines, one after the other in one container."""
    image, user, lines = job
    t, done = Box(image, user, START), []
    try:
        if t.wait(lambda x: x.endswith('>'), 40) is None:
            return [('wrong', user, '(start)', 'bash did not start: ' + t.text())]
        for line in lines:
            t.type('new\r', 0)
            if t.wait(lambda x: x == 'ready\n>', 10) is None:
                return done + [('wrong', user, line, 'no clean prompt before it: ' + t.text())]
            t.pump(0.1)
            t.type(line, 0.004)
            t.wait(lambda _: rows(t, line), 4)  # nearly every line here has something to say
            old, still = None, time.time()
            while time.time() - still < 0.4:  # and the rows are the last ones when they stay
                t.pump(0.05)
                if (now := rows(t, line)) != old:
                    old, still = now, time.time()
            said = old or []
            asked, output = run(t)
            if asked is None:
                return done + [('wrong', user, line, 'it did not end: ' + output[-300:])]
            if not said:  # right for rm -f nofile, but not for a line that is written out above
                done.append(('wrong' if asked or line in LINES + DECLINED + SMALL else 'right', user, line, 'no rows at all', False))
            elif any(l.startswith('no preview') for l in said):
                done.append(('declined', user, line, said[-1]))
            else:
                bad = wrong(said, asked)
                done.append(('wrong' if bad else 'right', user, line, f'{bad}\n      said {said}\n      rm asked {asked}', bool(asked)))
        return done
    finally:
        t.close()


if __name__ == '__main__':
    ap = argparse.ArgumentParser(formatter_class=argparse.RawDescriptionHelpFormatter, description=__doc__)
    ap.add_argument('count', type=int, nargs='?', default=100, help='made-up lines for each system')
    ap.add_argument('--seed', type=int, default=random.randrange(10**6))
    ap.add_argument('--system', choices=images.DEBIAN + images.OTHERS, action='append')
    A = ap.parse_args()
    if not asking(BEHIND, True) or asking(BEHIND, False):
        sys.exit('This test no longer sees a question when other lines stand behind it.')
    versions = A.system or images.DEBIAN + images.OTHERS
    r = random.Random(A.seed)
    mine = [made_up(r) for _ in range(A.count)]
    work = [('me', LINES + DECLINED + mine), ('root', LINES[::3] + mine[::5]), ('small', SMALL)]
    jobs = []
    for v in versions:  # the same images as tests/truth.py, because this needs sudo
        images.build(TOOL, f'bashowl-test:{v}')
        jobs += [(f'bashowl-test:{v}', u, lines[i::n]) for u, lines in work for n in [len(lines) // 20 + 1] for i in range(n)]
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        results = list(zip(jobs, pool.map(group, jobs)))
    bad = 0
    for v in versions:
        done = [d for (image, *_), ds in results if image == f'bashowl-test:{v}' for d in ds]
        miss = [d for d in done if d[0] == 'wrong' or (d[0] == 'declined') != (d[2] in DECLINED) and d[2] in LINES + DECLINED + SMALL and d[1] != 'root']
        right = [d for d in done if d[0] == 'right']
        bad += len(miss)
        print(f'bashowl-test:{v}, seed {A.seed}: {len(right)} of {len(right) + len(miss)} lines say what rm really asks, and it asked in {sum(d[4] for d in right)}. {sum(d[0] == "declined" for d in done)} got no preview')
        for _, user, line, what, *_ in miss[:12]:
            print(f'  WRONG as {user}: {line}\n      {what}')
    sys.exit(bool(bad))
