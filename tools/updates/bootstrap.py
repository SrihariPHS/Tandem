"""Temporary single-file download for one enrolled Tailscale peer."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import shutil
import time
from install import sha
from fleet import ROOT


class Download(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.client_address[0] != self.server.peer or self.path != '/Tandem.apk':
            self.send_error(404)
            return
        self.connection.settimeout(45)
        apk = ROOT / 'Tandem.apk'
        with apk.open('rb') as data:
            self.send_response(200)
            self.send_header('Content-Type', 'application/vnd.android.package-archive')
            self.send_header('Content-Disposition', 'attachment; filename="Tandem.apk"')
            self.send_header('Content-Length', str(apk.stat().st_size))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            shutil.copyfileobj(data, self.wfile)
            (ROOT / 'downloaded').touch()


if __name__ == '__main__':
    config = json.loads((ROOT / 'devices.json').read_text())
    if sha(ROOT / 'Tandem.apk') != config['bootstrapSHA256']:
        raise SystemExit('Wrong installer')
    with HTTPServer((config['mini'], 48802), Download) as server:
        server.peer = config['phone']
        server.timeout = 60
        while time.time() < config['expires']:
            server.handle_request()
