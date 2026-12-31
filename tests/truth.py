#!/usr/bin/env python3
"""Does the preview tell the truth?

Makes up random commands in scratch folders, asks for the preview, really runs each command there, and compares.

    python3 tests/truth.py 1000                                       on this computer, without commands that delete files
    python3 tests/truth.py 1000 --image bashowl-test:13               inside a throwaway container (podman or docker)
    python3 tests/truth.py 1000 --image bashowl-test:13 --removals    also rm, find -delete and git clean

bashowl-test:12, :13 and :testing are Debian with git and sudo. They are built here from tests/Dockerfile, which needs
the network the first time. Any other image with bash works too, but without git in it the git commands are left out.

Commands that delete files run only inside a container. It has no network, and it can see nothing of this
computer except one new folder under /tmp and the plugin, which it cannot change.
"""

import argparse, atexit, collections, concurrent.futures, hashlib, os, random, re, shutil, stat, subprocess, sys, tempfile

ap = argparse.ArgumentParser(formatter_class=argparse.RawDescriptionHelpFormatter, description=__doc__)
ap.add_argument('count', type=int)
ap.add_argument('--seed', type=int, default=random.randrange(10**6))
ap.add_argument('--image', default='')
ap.add_argument('--removals', action='store_true')
ap.add_argument('--show', type=int, default=12, help='how many misses to print')
A = ap.parse_args()
R = random.Random(A.seed)
SRC = PLUGIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'src')
if A.removals and not A.image:
    sys.exit('Commands that delete files run only inside a container. Add, for example: --image bashowl-test:13')
if not os.path.exists(SRC + '/bashowl.so'):
    sys.exit('Build the plugin first: make')
TOP = tempfile.mkdtemp(prefix='bashowl-')
INSIDE = []
ROOT = not os.getuid()  # root never meets a permission problem, so a test that root starts goes on as "nobody"
USER, GROUP = (65534, 65534) if ROOT else (os.getuid(), os.getgid())
OURS = A.image.startswith('bashowl-test:')
if A.image:
    tool = (
        shutil.which('docker' if ROOT else 'podman')
        or shutil.which('docker')
        or sys.exit('This needs podman or docker. On Debian, as an ordinary user: sudo apt install podman')
    )
    name = os.path.basename(TOP).lower().replace('_', '-')
    PLUGIN = '/opt/bashowl'
    if OURS:
        here = os.path.dirname(os.path.abspath(__file__))
        args = [f'--build-arg=VERSION={A.image.split(":")[1]}', f'--build-arg=WHO={USER}']
        if subprocess.run(
            [tool, 'build', '-q', '--network=host', *args, '-t', A.image, '-f', here + '/Dockerfile', here],
            stdout=subprocess.DEVNULL,
        ).returncode:
            sys.exit(f'Could not build {A.image} from tests/Dockerfile. It needs to reach deb.debian.org.')
    keep = ['--userns=keep-id'] if tool.endswith('podman') else []
    subprocess.run(
        [
            tool,
            'run',
            '-d',
            '--rm',
            '--name',
            name,
            '--network',
            'none',
            '--hostname',
            'localhost',  # sudo complains about a name it can't look up
            '--user',
            f'{USER}:{GROUP}',
            *keep,
            '-v',
            f'{TOP}:{TOP}:z',
            '-v',
            f'{SRC}:{PLUGIN}:ro,z',
            A.image,
            'sleep',
            'infinity',
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    atexit.register(subprocess.run, [tool, 'kill', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    INSIDE = [tool, 'exec', name]
    if OURS and subprocess.run([*INSIDE, 'sudo', 'true'], stdin=subprocess.DEVNULL).returncode:
        sys.exit(f'An ordinary user cannot use sudo in {A.image}.')
if ROOT:
    if not INSIDE:
        PLUGIN = shutil.copytree(SRC, TOP + '/plugin')  # nobody may not be allowed to look inside root's folders
    os.chown(TOP, USER, GROUP)
    socket = '/var/run/docker.sock'
    os.setgroups([os.stat(socket).st_gid] if INSIDE and os.path.exists(socket) else [])
    os.setgid(GROUP)
    os.setuid(USER)
    os.environ['HOME'] = TOP
    os.chdir(TOP)
GIT = (
    shutil.which('git')
    and not subprocess.run(INSIDE + ['sh', '-c', 'command -v git'], capture_output=True).returncode
)
if OURS and not GIT:
    sys.exit('This needs git, on this computer and in the image.')

F = [
    'a.log',
    'b.log',
    'app.log',
    'notes.txt',
    'draft.txt',
    'my file.txt',
    'data 1.csv',
    '.env',
    'x[1].txt',
    '-odd',
    'über.txt',
    'run.sh',
]
S = [
    'src/main.c',
    'src/util.c',
    'src/inc/a.h',
    'src/a.log',
    'build/out.o',
    'build/main.o',
    'build/tmp/t1',
    'build/a.log',
    'docs/notes.txt',
    'docs/img/logo.png',
]
LOCKED = []


def tree(d):
    os.makedirs(d)
    for p in F + S:
        if R.random() < 0.72:
            q = os.path.join(d, p)
            os.makedirs(os.path.dirname(q), exist_ok=True)
            with open(q, 'w') as f:
                f.write(
                    ''.join(
                        f"{R.choice(['host','port','name','path','foo'])}={R.randrange(10**6)}\n"
                        for _ in range(R.randrange(1, 40))
                    )
                )
    if R.random() < 0.3:
        os.makedirs(d + '/empty')
    for p, m in (
        (R.choice(F + S), R.choice([0o444, 0o444, 0o000])),
        (R.choice(['src', 'build', 'docs', 'src/inc', 'build/tmp']), R.choice([0o555, 0o555, 0o500])),
    ):
        q = os.path.join(d, p)
        (
            LOCKED.append((q, m)) if R.random() < 0.25 and os.path.exists(q) else None
        )  # some things are read-only, as in real life
    if R.random() < 0.3 and os.path.exists(d + '/notes.txt'):
        os.symlink('notes.txt', d + '/link.txt')


def snap(d):
    o = {}

    def look(p, k):
        m = os.lstat(p).st_mode
        keep = m & 0o7777
        if stat.S_ISLNK(m):
            o[k] = ('l', os.readlink(p), 0)
            return
        need = 0o700 if stat.S_ISDIR(m) else 0o400
        if keep & need != need:
            os.chmod(p, keep | need)  # look inside locked things, then lock them again
        if stat.S_ISDIR(m):
            o[k] = ('d', '', keep)
            for n in sorted(os.listdir(p)):
                look(os.path.join(p, n), os.path.join(k, n))
        else:
            o[k] = ('f', hashlib.md5(open(p, 'rb').read()).hexdigest(), keep)
        if keep & need != need:
            os.chmod(p, keep)

    for n in sorted(os.listdir(d)):
        if n != '.git':
            look(os.path.join(d, n), n)
    return o


# The engine uses these names too, so they check that $p means the user's p.
V = dict(
    p='a.log',
    f='b.log',
    dir='src',
    n='notes.txt',
    t='draft.txt',
    w='my file.txt',
    i='*.txt',
    size='build',
    args='docs',
    V='notes.txt',
)
q = lambda p: "'" + p + "'" if any(c in p for c in " []") else p
fl = lambda: q(R.choice(F + ['link.txt']))
dr = lambda: R.choice(['src', 'build', 'docs', 'empty', 'src/', 'build/', 'src/inc'])
gl = lambda: R.choice(
    [
        '*.log',
        '*.txt',
        '*',
        '*.c',
        '[ab].log',
        '?.log',
        'src/*',
        'build/*',
        'docs/*',
        '**/*.o',
        '*.zip',
        '.*env',
        '{a,b}.log',
        './*.txt',
        '"$V"',
        '$p',
        '"$f"',
        '$i',
        '$w',
        '"${w}"',
        '~+/a.log',
        '$n',
        '\\*.log',
        '"*.log"',
    ]
)
any_ = lambda: R.choice([fl, fl, dr, gl, gl])()
J = lambda k: ' '.join(any_() for _ in range(R.choice(k)))
new = lambda *a: [lambda x=x: x for x in a]


def cmd():
    k = R.choice(
        ['mv'] * 3
        + ['cp'] * 3
        + ['sed'] * 3
        + ['chmod', 'chmod', 'tar', 'redir', 'redir', 'chain', 'two', 'two', 'dd', 'tee']
        + (['git'] * 2 if GIT else [])
        + (['rm'] * 5 + ['find'] * 2 + (['clean'] if GIT else []) if A.removals else [])
    )
    if k == 'mv':
        return (
            k,
            f"mv {R.choice(['','','','-f ','-n ','-v ','-u ','-b '])}{J([1,1,1,2])} {R.choice([fl, dr, dr] + new('new','new.txt','src/new.c','$dir','nodir/x','new/'))()}",
        )
    if k == 'cp':
        return (
            k,
            f"cp {R.choice(['','-r ','-r ','-a ','-n ','-rn ','-u ','-p ','--parents '])}{J([1,1,1,2])} {R.choice([fl, dr, dr] + new('new','new.txt','$size','new/'))()}",
        )
    if k == 'sed':
        return (
            k,
            f"sed {R.choice(['-i','-i','-i','-i.bak','-in','-Ei','--in-place','--in-place=.old'])} "
            + R.choice(
                [
                    's/foo/bar/',
                    's/=/: /g',
                    '2d',
                    '/host/d',
                    '-e s/a/b/ -e 1d',
                    "'s/[0-9]+/N/'",
                    's/zzz/y/',
                    "'$d'",
                    "'s/a$/b/;s/`x`/y/'",
                    '"s/host/$p/"',
                ]
            )
            + ' '
            + R.choice([fl] + new('*.txt', '*.log', 'src/*.c', 'notes.txt draft.txt', '$n $t'))(),
        )
    if k == 'chmod':
        return k, f"chmod {R.choice(['','-R ','-v '])}{R.choice(['600','755','a+x','g-w','777','-x','go='])} {any_()}"
    if k == 'tar':
        return k, R.choice(
            [
                'tar xf t.tar',
                'tar -xzf t.tgz',
                'tar -xf t.tar -C build',
                'tar xvzf t.tgz -C docs',
                'tar --extract --file=t.tar',
                'tar xf t.tar notes.txt',
                'tar -xft.tar',
                'tar -C src -xf t.tar',
                'tar tf t.tar',
                'tar xkf t.tar',
            ]
        )
    if k == 'redir':
        return (
            k,
            f"{R.choice(['echo hi','ls','cat a.log'])} {R.choice(['>','>','>>','>|','2>','&>','&>>','2>>'])} {R.choice([fl] + new('new.txt','build/out.o','$n','nodir/x','src','/dev/null'))()}{R.choice(['','',' 2>&1'])}",
        )
    if k == 'git':
        return k, R.choice(
            [
                'git reset --hard',
                'git reset --hard HEAD',
                'git reset --hard HEAD~1',
                'git checkout -- .',
                'git checkout -- src',
                'git restore .',
                'git restore notes.txt',
                'git status',
                'git reset --hard nope',
                'git restore --staged .',
            ]
        )
    if k == 'chain':
        return k, f"cd {R.choice(['src','build','docs'])} && " + R.choice(
            ['mv *.c ..', 'cp -r inc other', 'mv a.log b.log', 'chmod 600 *.o', 'mv notes.txt img']
        )
    if k == 'two':
        return k, R.choice(
            [
                'mv a.log c.log; cp b.log d.log',
                'mv a.log c.log && echo hi > new.txt',
                'mv nofile x || cp a.log x',
                'echo hi > one.txt; cp a.log two.txt',
                'p=b.log; mv $p z',
                'p=b.log cp $p z',
                'ls | cat && mv a.log c.log',
                'mv nofile x && echo hi > new.txt',
                'cp a.log z || mv b.log z',
                'false || mv a.log c.log',
                'cd nodir && mv a.log c.log',
                'cd nodir; mv a.log c.log',
                'mv a.log z # and mv b.log y',
                'mv a.log y & mv b.log z',
                'true && mv a.log c.log',
                'export p=x; mv $p y',
                '! mv a.log c.log && cp b.log d.log',
                '! mv nofile x && cp b.log d.log',
                'command mv a.log c.log',
                'env mv a.log c.log',
                'mv a.log c.log && mv nofile x || cp b.log d.log',
                'mv a.log c.log; echo hi > nodir/x',
                'echo hi > nodir/x; mv a.log c.log',
                'echo hi > nodir/x && mv a.log c.log',
                'echo hi > src || mv a.log c.log',
                'mv a.log c.log > nodir/x; cp b.log d.log',
                'cp a.log x > src; cp b.log y',
            ]
        )
    if k == 'dd':
        return k, 'dd ' + R.choice(
            [
                'if=a.log of=b.log',
                'if=a.log of=new.img',
                'if=a.log of=new.img bs=1',
                'if=a.log of=nodir/x',
                'if=nofile of=b.log',
                'if=a.log of=src',
                'if=$p of=$f',
                'if=a.log of=b.log conv=notrunc',
                'if=a.log of="my file.txt"',
                'if=a.log of=/dev/null',
                'if=a.log',
            ]
        )
    if k == 'tee':
        return (
            k,
            f"{R.choice(['echo hi','ls','cat a.log'])} | tee {R.choice(['','','-a ','--append ','-ai '])}{J([1,1,2])} {R.choice(['','','new.txt','nodir/x','/dev/null','src'])}",
        )
    if k == 'find':
        return (
            k,
            f"find {R.choice(['.','src','build','src docs','./build','$args'])} "
            + R.choice(
                [
                    "-name '*.log'",
                    '-type f',
                    '-type d -empty',
                    '-size +200c',
                    "\\( -name '*.c' -o -name '*.h' \\)",
                    "-name 't*'",
                    '-maxdepth 1 -type f',
                    "-not -name '*.c' -type f",
                ]
            )
            + ' -delete',
        )
    if k == 'clean':
        return k, R.choice(
            [
                'git clean -fd',
                'git clean -f',
                'git clean -fdx',
                'git clean -fd src',
                'git clean -d',
                'git clean -n',
                'git clean -fX',
            ]
        )
    return (
        k,
        f"rm {R.choice(['','-r ','-rf ','-f ','-R ','-rf -- ','--recursive ','-fr ','-d ','-v '])}{J([1,1,1,2,3])}",
    )


ME = dict(
    LANG='C.UTF-8',
    HOME='/tmp',
    GIT_AUTHOR_NAME='t',
    GIT_AUTHOR_EMAIL='t@t',
    GIT_COMMITTER_NAME='t',
    GIT_COMMITTER_EMAIL='t@t',
    GIT_CONFIG_GLOBAL='/dev/null',
    **V,
)


def sh(d, script, *a):  # the "|| exit" matters: never run a command anywhere but in its scratch folder
    c = ['bash', '--norc', '-c', 'cd -- "$1" || exit\nshift\n' + script + '\nwait', 'x', d, *a]
    if INSIDE:
        return subprocess.run(
            [*INSIDE[:2], *[x for k, v in ME.items() for x in ('-e', f'{k}={v}')], *INSIDE[2:], *c],
            capture_output=True,
            text=True,
            errors='surrogateescape',
            stdin=subprocess.DEVNULL,
        )
    return subprocess.run(
        c,
        env=dict(PATH=os.environ['PATH'], **ME),
        capture_output=True,
        text=True,
        errors='surrogateescape',
        stdin=subprocess.DEVNULL,
    )


def prepare(turn):  # everything random happens here, in order, so that a seed gives the same run again
    k, c = cmd()
    D = f'{TOP}/{turn}'
    tree(D)
    edits = [R.random() < 0.6 for _ in range(2)]
    if k == 'tar':
        held = LOCKED[:]
        tree(D + '-packed')
        LOCKED[:] = held
    locked = [] if k in ('git', 'clean') else LOCKED[:]
    LOCKED.clear()
    return k, c, D, edits, locked


def one(job):
    k, c, D, edits, locked = job
    if k in ('git', 'clean'):
        run = lambda *a: subprocess.run(a, cwd=D, env=dict(PATH=os.environ['PATH'], **ME), capture_output=True)
        run('git', 'init', '-q')
        open(D + '/.gitignore', 'w').write('*.o\n')
        run('git', 'add', '-A', 'src', 'docs', '.gitignore')
        run('git', 'commit', '-qm', '1')
        two = [p for p in ('src/main.c', 'docs/notes.txt') if os.path.exists(f'{D}/{p}')]
        for p in two:
            open(f'{D}/{p}', 'a').write('second\n')
        run('git', 'add', '-A', 'src')
        run('git', 'commit', '-qm', '2', '--allow-empty')
        for p, e in zip(two, edits):
            if e:
                open(f'{D}/{p}', 'a').write('edit\n')
    if k == 'tar':
        subprocess.run(
            'tar cf t.tar src docs notes.txt a.log 2>/dev/null; tar czf t.tgz src docs notes.txt 2>/dev/null',
            shell=True,
            cwd=D + '-packed',
        )
        for a in ('t.tar', 't.tgz'):
            shutil.move(f'{D}-packed/{a}', f'{D}/{a}')
    for p, m in locked:
        os.chmod(p, m)
    a = snap(D)
    out = sh(
        D,
        f'enable -f {PLUGIN}/bashowl.so bashowl && source {PLUGIN}/engine.bash && BASHOWL_RAW=1 bashowl explain "$1"',
        c,
    ).stdout
    b = snap(D)
    if 'something went wrong' in out:
        return k, 'wrong', a != b, c, 'the preview broke: ' + out.strip().replace('\n', ' | ')
    base = c.split()[1] if c.startswith('cd ') and os.path.isdir(f'{D}/{c.split()[1]}') else ''
    norm = lambda x: os.path.normpath(os.path.join(base, x)) if not x.startswith('/') else os.path.relpath(x, D)
    dele, made, chg, refuse = set(), set(), set(), not out and k == 'nothing'
    for l in out.splitlines():
        z = l.split('\t')
        if z[0] == 'del':
            dele.add(norm(z[1]))
        elif z[0] == 'make':
            made.add(norm(z[1]))
        elif z[0] in ('over', 'chg'):
            chg.add(norm(z[1]))
        elif z[0] == 'move':
            s_, t_ = norm(z[1]), norm(z[2])
            for x in [x for x in a if x == s_ or x.startswith(s_ + '/')]:
                dele.add(x)
                n = t_ + x[len(s_) :]
                (chg if n in a and n not in dele else made).add(n)
        elif z[0] == 'why' or l.startswith('no preview'):
            refuse = True
    sh(D, c)
    e = snap(D)
    gone = {x for x in a if x not in e}
    fresh = {x for x in e if x not in a}
    diff = {x for x in e if x in a and a[x] != e[x] and not (a[x][0] == 'd' and e[x][0] == 'd' and 'chmod' not in c)}
    if refuse:
        return k, 'declined', a != b, c, ''
    if k == 'git':
        good = (gone | fresh | diff) == chg
    elif 'chmod' in c:  # a file may already have had the right mode: setting it once more must change nothing
        mode = re.search(r'chmod (?:-[Rv] )?(\S+)', c)[1]
        again = (
            lambda x: not subprocess.run(['chmod', '--', mode, f'{D}/{x}'], capture_output=True).returncode
            and os.lstat(f'{D}/{x}').st_mode & 0o7777 == e[x][2]
        )
        good = not gone and not fresh and diff <= chg and all(x in a and (x in diff or again(x)) for x in chg)
    elif k in ('redir', 'dd', 'tee'):
        good = dele == gone and made == fresh and diff <= chg and all(x in a for x in chg)
    else:
        good = dele - made == gone and made - dele == fresh and chg == diff
    return (
        k,
        'right' if good else 'wrong',
        a != b,
        c,
        f'said: gone {sorted(dele)} new {sorted(made)} changed {sorted(chg)} | really: gone {sorted(gone)} new {sorted(fresh)} changed {sorted(diff)}',
    )


with concurrent.futures.ThreadPoolExecutor(min(8, (os.cpu_count() or 2) * 2)) as pool:
    done = list(pool.map(one, [prepare(t) for t in range(A.count)]))
per = collections.defaultdict(collections.Counter)
for k, result, *_ in done:
    per[k][result] += 1
total = collections.Counter(r for _, r, *_ in done)
touched = [c for _, _, t, c, _ in done if t]
print(', '.join(f"{k} {n['right']}/{n['right'] + n['wrong']}" for k, n in sorted(per.items())))
print(
    f"{A.image or 'this computer'}, seed {A.seed}{', with removals' if A.removals else ''}{'' if GIT else ', without git'}: {total['right']} of {total['right'] + total['wrong']} previews exactly right, {total['declined']} declined, {len(touched)} touched a file"
)
for c in touched:
    print('  PREVIEW CHANGED FILES:', c)
for _, r, _, c, why in [d for d in done if d[1] == 'wrong'][: A.show]:
    print('  WRONG', c, '|', why)
print('scratch folders:', TOP)
sys.exit(bool(total['wrong'] or touched))
