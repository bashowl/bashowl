"""Is what each file in src/rules/ says at its top true?

Asks for previews with every option it lists: the handled ones must get a preview, and the declined ones a "no preview" with a
reason. Nothing is run but the line that makes the sample folder.

    python3 tests/rules.py            every rule
    python3 tests/rules.py rm mv      only these
"""

import concurrent.futures, os, re, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RULES = ROOT + '/src/rules'
ASK = f'enable -f {ROOT}/src/bashowl.so bashowl && bashowl on {ROOT}/src/engine.bash || exit; for c; do bashowl explain "$c"; echo ==; done'


def read(name):
    """The lines at the top, as a dict. A list goes on in lines that start with four more spaces."""
    top, key = {}, ''
    for l in open(f'{RULES}/{name}.bash'):
        if not l.startswith('#'):
            break
        l = l[1:].rstrip('\n')
        m = re.match(r' ([^ :]+):(?: (.*))?$', l)
        if key != 'examples' and m:
            key = m[1]
            top[key] = [] if key == 'examples' else m[2] or ''
        elif key == 'examples':
            top[key].append(l[3:])
        elif key:
            top[key] += ' ' + l.strip()
    return top


def check(name):
    top, bad = read(name), []
    bad += [f'the line "{k}:" is missing' for k in (name, 'kind', 'options', 'declined', 'folder', 'examples') if not top.get(k)]
    if bad:
        return 0, bad
    row = re.search(rf'^\| `{re.escape(name)}` \|[^|]*\| (\d) \|', open(ROOT + '/docs/coverage.md').read(), re.M)
    if top['kind'] != (row and row[1]):
        bad.append(f"kind {top['kind']} here, but {row and row[1]} in docs/coverage.md")
    first = next((l[2:] for l in top['examples'] if l.startswith('$ ')), '')

    def line(option):  # the first example, with this option in it
        if name == 'git':
            return f'git {option}'
        return f'{first} {option}' if name in ('find', 'tee') else first.replace(name, f'{name} {option}', 1)

    options = [(o, good) for key, good in (('options', True), ('declined', False)) for o in top[key].split(', ')]
    folder = tempfile.mkdtemp(prefix='bashowl-rule-')
    env = dict(PATH=os.environ['PATH'], LANG='C.UTF-8', HOME='/home/you')
    subprocess.run(['bash', '-c', top['folder']], cwd=folder, env=env, check=True)
    run = subprocess.run(['bash', '--norc', '-c', ASK, 'x', *(line(o) for o, _ in options)], cwd=folder, env=env, capture_output=True, text=True)
    shutil.rmtree(folder)
    rows = run.stdout.split('==\n')[:-1]
    if len(rows) != len(options):
        return 0, bad + ['the previews stopped early: ' + run.stderr]
    for (o, good), r in zip(options, rows):
        if good == ('no preview: ' in r) or 'went wrong' in r or 'as an option' in r:
            bad.append(f'{o} is listed as {"handled" if good else "declined"}, but "{line(o)}" says: {r.strip() or "nothing"}')
    return len(options), bad


names = sys.argv[1:] or sorted(f[:-5] for f in os.listdir(RULES))
with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
    done = dict(zip(names, pool.map(check, names)))
wrong = [f'  WRONG {n}: {b}' for n, (_, bad) in done.items() for b in bad]
print(f'{len(names)} rules with {sum(n for n, _ in done.values())} options, {len(wrong)} not as their file says', *wrong, sep='\n')
sys.exit(bool(wrong))
