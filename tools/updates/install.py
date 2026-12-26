"""Install one verified, privately staged Tandem build on an enrolled desktop."""
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

MAC = sys.platform == 'darwin'
HOME = Path.home()
APP = Path('/Applications/Tandem.app') if MAC else HOME / '.local/opt/tandem2/tandem-desktop'
DATA = HOME / ('Library/Application Support/Tandem 2' if MAC else '.config/tandem-2')


def run(*args, **kw):
    return subprocess.run(args, check=True, capture_output=True, timeout=45, **kw).stdout.decode().strip()


def version(value):
    if not re.fullmatch(r'[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}', value):
        raise ValueError('Invalid stable version')
    return tuple(map(int, value.split('.')))


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def mac_version(path):
    info = plistlib.loads((path / 'Contents/Info.plist').read_bytes())
    if info['CFBundleIdentifier'] != 'com.srihari.tandem.desktop':
        raise ValueError('Wrong application')
    return info['CFBundleShortVersionString']


def state():
    token = json.loads((DATA / 'tandem.json').read_text())['adminToken']
    conn = http.client.HTTPConnection('127.0.0.1', 48800, timeout=4)
    try:
        conn.request('GET', '/api/admin/state', headers={'Authorization': 'Bearer ' + token})
        response = conn.getresponse()
        if response.status != 200:
            raise RuntimeError('Host unavailable')
        return json.loads(response.read())
    finally:
        conn.close()


def idle(s, sockets):
    return not (s['sessions'] or s['requests'] or s.get('code') or
                re.search(r'->(?!127\.0\.0\.1:)\S+:48800\b|\s(?!127\.0\.0\.1:)\S+:48800\s+users:', sockets))


def pid():
    if MAC:
        return int(run('/usr/bin/pgrep', '-f', r'^/Applications/Tandem\.app/Contents/MacOS/tandem-desktop( |$)'))
    result = int(run('pgrep', '-u', str(os.getuid()), '-x', 'tandem-desktop'))
    if Path(f'/proc/{result}/exe').resolve() != APP:
        raise RuntimeError('Unexpected executable')
    return result


def sockets():
    if not MAC:
        return run('ss', '-Hntp', 'state', 'established')
    proc = subprocess.run(['/usr/sbin/lsof', '-nP', '-iTCP:48800', '-sTCP:ESTABLISHED'],
                          capture_output=True, timeout=10)
    if proc.stderr or proc.returncode not in (0, 1):
        raise RuntimeError('Socket check failed')
    return proc.stdout.decode()


def wait_until(predicate, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(0.5)
    raise TimeoutError('Tandem did not reach expected state')


def alive(process):
    try:
        os.kill(process, 0)
        return True
    except ProcessLookupError:
        return False


def healthy():
    try:
        return state()['tailscale'] == 'ok'
    except (OSError, http.client.HTTPException, RuntimeError):
        return False


def start():
    if MAC:
        run('/usr/bin/open', '-ng', APP, '--args', '--quiet')
    else:
        run('systemd-run', '--user', '--collect', '--unit=tandem2-desktop', APP, '--quiet')
    wait_until(healthy, 90)


def stop(process):
    os.kill(process, signal.SIGTERM)
    wait_until(lambda: not alive(process), 15)


def replace(candidate, backup, process):
    stop(process)
    try:
        APP.rename(backup)
        candidate.rename(APP)
        start()
    except Exception:
        if backup.exists():
            if APP.exists():
                try:
                    stop(pid())
                except (subprocess.CalledProcessError, ValueError):
                    pass
                APP.rename(candidate)
            backup.rename(APP)
        start()
        raise


def install(target, expected, archive, dry=False):
    marker = DATA / 'installed-version'
    current = mac_version(APP) if MAC else marker.read_text().strip()
    if version(target) < version(current) or (target == current and not dry):
        return 'current'
    if sha(archive) != expected:
        raise ValueError('Bad transfer')
    if not idle(state(), sockets()):
        return 'busy'
    with tempfile.TemporaryDirectory(dir=APP.parent, prefix='.tandem-') as tmp:
        candidate = Path(tmp) / APP.name
        if MAC:
            run('/usr/bin/ditto', '-x', '-k', archive, tmp)
            requirement = subprocess.run(['codesign', '-dr', '-', APP], check=True,
                                         capture_output=True, text=True).stdout.split('designated => ')[-1].strip()
            if 'certificate leaf' not in requirement or mac_version(candidate) != target:
                raise ValueError('Unexpected Mac build')
            run('codesign', '--verify', '--deep', '--strict', '-R=' + requirement, candidate)
        else:
            shutil.copyfile(archive, candidate)
            candidate.chmod(0o755)
            if 'not found' in run('ldd', candidate):
                raise RuntimeError('Missing libraries')
        process = pid()
        if dry:
            return 'verified'
        if not idle(state(), sockets()):
            return 'busy'
        backup = APP.parent / ('.tandem-backup-' + current)
        if backup.exists():
            raise RuntimeError('Backup already exists')
        replace(candidate, backup, process)
        if not MAC:
            marker.write_text(target)
        return 'installed'


if __name__ == '__main__':
    target, expected = sys.argv[1:3]
    with tempfile.NamedTemporaryFile() as f:
        shutil.copyfileobj(sys.stdin.buffer, f)
        f.flush()
        print(install(target, expected, Path(f.name), '--dry-run' in sys.argv))
