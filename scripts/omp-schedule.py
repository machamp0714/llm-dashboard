#!/usr/bin/env python3
"""Install or remove the same omp sender as a macOS user LaunchAgent."""
import os
import plistlib
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

LABEL = 'com.llm-dashboard.omp'
INTERVAL_SECONDS = 15 * 60
CONFIG_KEYS = ('OMP_STATS_DB', 'OMP_TELEMETRY_STATE', 'OMP_TELEMETRY_SLOT', 'OTLP_HTTP_PORT', 'XDG_STATE_HOME')


def control(*args):
    return subprocess.run(('/bin/launchctl', *args), stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode


def install(plist, domain, target):
    root = Path(__file__).resolve().parent.parent
    log_dir = Path.home() / 'Library' / 'Logs'
    env = {key: os.environ[key] for key in CONFIG_KEYS if key in os.environ}
    # The resolved omp executable may use /usr/bin/env to find its interpreter.
    env['PATH'] = os.pathsep.join(os.get_exec_path())
    if 'OMP_STATS_SYNC' in os.environ:
        sync = shlex.split(os.environ['OMP_STATS_SYNC'])
    else:
        sync = ['omp', 'stats', '--summary']
    program = shutil.which(sync[0]) if sync else None
    if program is None:
        return False
    env['OMP_STATS_SYNC'] = shlex.join([str(Path(program).absolute()), *sync[1:]])
    manifest = plistlib.dumps({
        'Label': LABEL,
        'ProgramArguments': [sys.executable, str(root / 'scripts' / 'omp-send.py')],
        'WorkingDirectory': str(root),
        'EnvironmentVariables': env,
        'RunAtLoad': True,
        'StartInterval': INTERVAL_SECONDS,
        'StandardOutPath': str(log_dir / f'{LABEL}.log'),
        'StandardErrorPath': '/dev/null',
        'Umask': 0o077,
    })
    plist.parent.mkdir(parents=True, exist_ok=True)
    log_dir.mkdir(parents=True, exist_ok=True)
    if plist.exists():
        if plist.is_symlink() or plist.read_bytes() != manifest:
            return False
        if control('print', target) == 0:
            return True
        return control('bootstrap', domain, str(plist)) == 0
    with plist.open('xb') as file:
        file.write(manifest)
    if control('bootstrap', domain, str(plist)) == 0:
        return True
    plist.unlink()
    return False


def uninstall(plist, target):
    if not plist.exists():
        return control('print', target) != 0
    if plist.is_symlink() or plistlib.loads(plist.read_bytes()).get('Label') != LABEL:
        return False
    if control('print', target) == 0 and control('bootout', target) != 0:
        return False
    plist.unlink()
    return True


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ('install', 'uninstall'):
        print('failed=1')
        return 2
    mode = sys.argv[1]
    domain = f'gui/{os.getuid()}'
    target = f'{domain}/{LABEL}'
    plist = Path.home() / 'Library' / 'LaunchAgents' / f'{LABEL}.plist'
    os.umask(0o077)
    try:
        ok = (control('print', domain) == 0 and
              (install(plist, domain, target) if mode == 'install' else uninstall(plist, target)))
    except (OSError, ValueError, plistlib.InvalidFileException):
        ok = False
    print(f'{mode}_ok={int(ok)} failed={int(not ok)}')
    return int(not ok)


if __name__ == '__main__':
    sys.exit(main())
