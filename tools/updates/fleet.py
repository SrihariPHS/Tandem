"""Private release distributor. Only locally staged releases qualify."""
import fcntl
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tarfile
import tempfile

from install import sha, version, mac_version, APP, run

ROOT = Path(__file__).resolve().parent
TS = '/Applications/Tailscale.app/Contents/MacOS/Tailscale'
ADB = '/opt/homebrew/bin/adb'
SSH = ['ssh', '-oBatchMode=yes', '-oConnectTimeout=7', '-oStrictHostKeyChecking=yes']
PACKAGE = 'com.srihari.tandem.app'


def release():
    data = json.loads(run('curl', '-qfsS', '--max-time', '25',
                          'https://api.github.com/repos/SrihariPHS/Tandem/releases/latest'))
    if data['draft'] or data['prerelease'] or not data['tag_name'].startswith('v'):
        raise ValueError('Not stable')
    tag = data['tag_name'][1:]
    version(tag)
    return tag, {a['name']: a.get('digest') for a in data['assets']}


def verified_file(folder, assets, name):
    path = folder / 'assets' / name
    if assets.get(name) != 'sha256:' + sha(path):
        raise ValueError('Published asset does not match the local build')
    return path


def phone(config, dry):
    # One-time migration. Subsequent updates come directly from GitHub on Android.
    address = config['phone']
    target = config['bootstrapVersion']
    apk = ROOT / 'Tandem.apk'
    if sha(apk) != config['bootstrapSHA256']:
        raise ValueError('Unexpected bootstrap')
    receipt = ROOT / 'phone.json'
    previous = json.loads(receipt.read_text()) if receipt.exists() else {}
    if previous and version(previous['version']) > version(target):
        return 'newer'
    if dry:
        return 'verified'
    if previous.get('version') == target and previous.get('installed'):
        return 'installed'
    installed = False
    for line in run(ADB, 'devices').splitlines()[1:] if Path(ADB).exists() else []:
        if not line.endswith('\tdevice'):
            continue
        serial = line.split()[0]
        adb = [ADB, '-s', serial]
        if run(*adb, 'shell', 'getprop', 'ro.product.manufacturer').lower() != 'oppo':
            continue
        if address + '/' not in run(*adb, 'shell', 'ip', '-4', 'addr', 'show'):
            continue
        info = run(*adb, 'shell', 'dumpsys', 'package', PACKAGE)
        if any(item.startswith('versionName=') and version(item.split('=')[1]) >= version(target)
               for item in info.split()):
            return 'installed'
        if PACKAGE in run(*adb, 'shell', 'ps', '-A'):
            return 'phone busy'
        if 'Success' not in run(*adb, 'install', '-r', str(apk)):
            raise RuntimeError('Android rejected update')
        installed = 'versionName=' + target in run(*adb, 'shell', 'dumpsys', 'package', PACKAGE)
        if not installed:
            raise RuntimeError('Phone version unavailable')
        break
    if not installed:
        if previous.get('version') == target or (ROOT / 'downloaded').exists():
            return 'sent, awaiting confirmation'
        if not any(line.startswith(address + '\t') and 'offline' not in line
                   for line in run(TS, 'file', 'cp', '--targets').splitlines()):
            return 'offline'
        subprocess.run([TS, 'file', 'cp', '--update-interval=0', str(apk), address + ':'],
                       check=True, timeout=180, capture_output=True)
    receipt.write_text(json.dumps(dict(version=target, installed=installed)))
    return 'installed' if installed else 'sent, awaiting confirmation'


def desktop(name, host, folder, assets, target, dry):
    if not dry:
        if name == 'local':
            current = mac_version(APP)
        elif name == 'mac':
            current = run(*SSH, host, '/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" /Applications/Tandem.app/Contents/Info.plist')
        else:
            current = run(*SSH, host, 'cat ~/.config/tandem-2/installed-version')
        if version(current) >= version(target):
            return 'current'
    with tempfile.TemporaryDirectory() as tmp:
        if name == 'linux':
            archive = verified_file(folder, assets, 'Tandem-Linux-arm64.tar.gz')
            payload = Path(tmp) / 'tandem-desktop'
            with tarfile.open(archive) as files:
                member = files.getmember('tandem-desktop')
                if not member.isfile() or member.size > 150_000_000:
                    raise ValueError('Invalid Linux package')
                payload.write_bytes(files.extractfile(member).read())
        else:
            verified_file(folder, assets, 'Tandem-macOS-arm64.zip')
            # Private build is checked against each Mac's installed signing identity.
            payload = folder / 'local.zip'
        args = [target, sha(payload)] + (['--dry-run'] if dry else [])
        script = ROOT / 'install.py'
        cmd = [sys.executable, str(script), *args] if not host else [
            *SSH, host, shlex.join(['python3', '-c', script.read_text(), *args])]
        with payload.open('rb') as data:
            result = subprocess.run(cmd, stdin=data, capture_output=True, timeout=260, check=True)
        return result.stdout.decode().strip()


def main():
    dry = '--dry-run' in sys.argv
    config = json.loads((ROOT / 'devices.json').read_text())
    staged = config.get('staged')
    try:
        target, assets = release()
    except (OSError, subprocess.SubprocessError):
        if not staged:
            raise
        target, assets = staged['version'], staged['assets']
    if staged and version(staged['version']) > version(target):
        target, assets = staged['version'], staged['assets']
    builds = Path(config['builds'])
    folder = builds / ('v' + target)
    if not folder.is_dir():
        folder = builds / ('v' + target.replace('.', ''))

    failed = False
    for name in ['mac', 'linux', 'local', 'phone']:
        try:
            if name == 'phone':
                outcome = phone(config, dry)
            else:
                outcome = desktop(name, config.get(name), folder, assets, target, dry)
        except Exception as exc:
            outcome = 'deferred (' + type(exc).__name__ + ')'
            failed = True
        print(target, name, outcome, flush=True)
    return int(failed)


if __name__ == '__main__':
    with (ROOT / 'running.lock').open('w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sys.exit(main())
