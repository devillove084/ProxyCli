import json
import re
import sys
import subprocess
import os
from urllib.request import HTTPRedirectHandler
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.request import ProxyHandler, build_opener


ROOT = Path(__file__).resolve().parent
ORIGINAL_PAC = ROOT / "company.pac"
ORIGINAL_URL = ROOT / "company-url"
ACTIVE_URL = ROOT / "active-company-url"
CACHE = ROOT / "company-cache.json"
MAX_PAC_BYTES = 2 * 1024 * 1024


def domains():
    names = json.loads((ROOT / "domains.json").read_text())
    if not isinstance(names, list) or not names or not all(
        isinstance(n, str) and re.fullmatch(r"[a-z0-9-]+(?:\.[a-z0-9-]+)+", n)
        for n in names
    ):
        raise ValueError("Invalid domain list")
    return names


WRAPPER = """
;(function (companyProxy) {
    var domains = %s;
    FindProxyForURL = function (url, host) {
        var name = host.toLowerCase().replace(/\\.$/, "");
        if (name === "localhost" || name === "127.0.0.1" || name === "::1" || name === "[::1]") {
            return "DIRECT";
        }
        for (var i = 0; i < domains.length; i++) {
            var domain = domains[i];
            var suffix = "." + domain;
            if (name === domain || name.slice(-suffix.length) === suffix) {
                return "PROXY 127.0.0.1:17890";
            }
        }
        return companyProxy(url, host);
    };
})(FindProxyForURL);
""" % json.dumps(domains())


def compose(raw):
    text = raw.decode("utf-8-sig")
    if not re.search(r"\bfunction\s+FindProxyForURL\s*\(", text):
        raise ValueError("company PAC is missing FindProxyForURL")
    return (text + "\n" + WRAPPER).encode("utf-8")


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def fetch(url, validator=ROOT / "reconnect"):
    opener = build_opener(ProxyHandler({}), NoRedirect())
    with opener.open(url, timeout=5) as response:
        raw = response.read(MAX_PAC_BYTES + 1)
    if len(raw) > MAX_PAC_BYTES:
        raise ValueError("PAC too large")
    body = compose(raw)
    subprocess.run([str(validator), "--syntax"], input=body,
                   timeout=5, check=True, stderr=subprocess.DEVNULL)
    return raw, body


def source_url():
    try:
        return ACTIVE_URL.read_text().strip()
    except FileNotFoundError:
        return ORIGINAL_URL.read_text().strip()


def load_cache():
    if CACHE.is_file():
        stored = json.loads(CACHE.read_text())
        return stored["url"], compose(stored["pac"].encode("utf-8"))
    return ORIGINAL_URL.read_text().strip(), compose(ORIGINAL_PAC.read_bytes())


def get_body(server, force=False):
    try:
        url = source_url()
        cached_url, cached_body = server.snapshot
        if not force and cached_url == url:
            return cached_body
        with server.refresh_lock:
            url = source_url()
            cached_url, cached_body = server.snapshot
            if not force and cached_url == url:
                return cached_body
            raw, body = fetch(url)
            if source_url() != url:
                return None
            if (url, body) != server.snapshot:
                staging = CACHE.with_suffix(".tmp")
                staging.write_text(json.dumps({"url": url, "pac": raw.decode("utf-8-sig")}))
                staging.replace(CACHE)
                server.snapshot = url, body
            return body
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print("Company PAC refresh failed; keeping last good copy:", type(error).__name__, file=sys.stderr)
        return None


def refresh(server):
    while True:
        get_body(server, force=True)
        time.sleep(900)


class PacHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.serve_pac(True)

    def do_HEAD(self):
        self.serve_pac(False)

    def serve_pac(self, include_body):
        if self.path != "/system.pac":
            self.send_error(404)
            return
        body = get_body(self.server)
        if body is None:
            self.send_error(503, "Current company PAC unavailable")
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ns-proxy-autoconfig")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if include_body:
            self.wfile.write(body)


def main():
    os.umask(0o077)
    with ThreadingHTTPServer(("127.0.0.1", 17892), PacHandler) as server:
        server.snapshot = load_cache()
        server.refresh_lock = threading.Lock()
        threading.Thread(target=refresh, args=(server,), daemon=True).start()
        server.serve_forever()


if __name__ == "__main__":
    main()
