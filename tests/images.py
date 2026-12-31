"""Builds the test images from tests/Dockerfile, for every test that takes --image bashowl-test:NAME."""

import os, subprocess, sys

DEBIAN, OTHERS = ['12', '13', 'testing'], ['ubuntu-22.04', 'ubuntu-24.04', 'fedora']  # the systems we test on; fedora is the newest one


def build(tool, image):
    """Builds bashowl-test:NAME. Leaves any other image alone, and says whether it was one of ours."""
    if not image.startswith('bashowl-test:'):
        return False
    name = image.split(':')[1]
    base = 'debian:' + name if name in DEBIAN else name.replace('-', ':')
    here = os.path.dirname(os.path.abspath(__file__))
    args = [f'--build-arg=BASE={base}', f'--build-arg=WHO={os.getuid() or 65534}']  # root's tests go on as nobody
    if subprocess.run([tool, 'build', '-q', '--network=host', *args, '-t', image, '-f', here + '/Dockerfile', here], stdout=subprocess.DEVNULL).returncode:
        sys.exit(f'Could not build {image} from tests/Dockerfile. It needs to reach the package servers of {base}.')
    return True
