"""Optional macOS PAC integration. Never print PAC locations or contents."""
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit
from urllib.request import build_opener, ProxyHandler

import serve

SOURCE = Path(__file__).resolve().parent
ROOT = Path.home() / ".config/system-proxy-pac"
AGENTS = Path.home() / "Library/LaunchAgents"
GUI = "gui/" + str(os.getuid())
SERVER = "local.system-proxy-pac"
WATCH = SERVER + ".reconnect"
LOCAL = "http://127.0.0.1:17892/system.pac"
STATE = ROOT / "managed.json"
NETWORK = "/usr/sbin/networksetup"


def run(*args, data=None, check=True):
    return subprocess.run(args, input=data, text=True, capture_output=True,
                          timeout=15, check=check)


def write(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data if isinstance(data, bytes) else data.encode())
    os.replace(f.name, path)


def fields(text):
    return dict(line.strip().split(" : ", 1) for line in text.splitlines() if " : " in line)


def service():
    for family in ("IPv4", "IPv6"):
        info = fields(run("/usr/sbin/scutil", data="show State:/Network/Global/" + family + "\n").stdout)
        if "PrimaryService" in info:
            setup = "show Setup:/Network/Service/" + info["PrimaryService"] + "\n"
            name = fields(run("/usr/sbin/scutil", data=setup).stdout).get("UserDefinedName")
            if name:
                return name
    raise RuntimeError("Cannot identify active network service")


def setting(name):
    lines = run(NETWORK, "-getautoproxyurl", name).stdout.splitlines()
    return next((s[5:] for s in lines if s.startswith("URL: ")), ""), "Enabled: Yes" in lines


def current():
    name = service()
    proxies = fields(run("/usr/sbin/scutil", "--proxy").stdout)
    if any(proxies.get(k + "Enable") == "1" for k in ("HTTP", "HTTPS", "SOCKS")):
        return name, None
    url = proxies.get("ProxyAutoConfigURLString")
    if proxies.get("ProxyAutoConfigEnable") != "1" or setting(name) != (url, True):
        return name, None
    return name, url


def identity(url):
    if not url or any(c.isspace() for c in url):
        return None
    u = urlsplit(url)
    if (u.scheme != "https" or not u.hostname or u.username is not None
            or u.query or u.fragment or not re.fullmatch(
                r"/[a-fA-F0-9]{12}/[a-fA-F0-9]{32}/[^/]+/[^/]+", u.path)):
        return None
    return u.hostname, u.port, u.path.split("/")[3:]


def connected():
    result = run("/usr/sbin/lsof", "-nP", "-a", "-c", "AliMgrSoc",
                 "-iTCP:13659", "-sTCP:LISTEN", "-Fp", check=False)
    return result.returncode == 0 and re.search(r"^p\d+$", result.stdout, re.M)


def core():
    sock = Path.home() / ".config/mihomo/mihomo.sock"
    run("/usr/bin/curl", "-q", "-fsS", "--max-time", "3", "--noproxy", "*",
        "--unix-socket", str(sock), "http://localhost/version")
    with socket.create_connection(("127.0.0.1", 17890), timeout=2):
        pass


def ready(url):
    with build_opener(ProxyHandler({}), serve.NoRedirect()).open(LOCAL, timeout=12) as r:
        body = r.read()
    cached = ROOT / "company-cache.json"
    if cached.exists():
        snapshot = json.loads(cached.read_text())
        source, raw = snapshot["url"], snapshot["pac"].encode()
    else:
        source, raw = (ROOT / "company-url").read_text(), (ROOT / "company.pac").read_bytes()
    if source != url or body != serve.compose(raw):
        raise RuntimeError("Combined PAC does not match the current source")


def switch(name, url, state):
    core()
    active = ROOT / "active-company-url"
    previous = active.read_text() if active.exists() else (ROOT / "company-url").read_text()
    write(active, url)
    try:
        ready(url)
        if current() != (name, url) or not connected():
            raise RuntimeError("Network changed")
    except Exception:
        write(active, previous)
        raise
    state["services"][name] = url
    write(STATE, json.dumps(state))
    run(NETWORK, "-setautoproxyurl", name, LOCAL)
    if setting(name) != (LOCAL, True):
        raise RuntimeError("Could not verify PAC change")
    state["last"] = time.time()
    write(STATE, json.dumps(state))


def reconcile(state):
    name, url = current()
    origin = (ROOT / "company-url").read_text()
    if not identity(origin) or identity(url) != identity(origin):
        return 0
    if not connected() or 0 <= time.time() - state["last"] < 30:
        return 2
    switch(name, url, state)
    return 0


def plist(label):
    return AGENTS / (label + ".plist")


def start(label, args):
    config = dict(Label=label, ProgramArguments=args, RunAtLoad=True, KeepAlive=True,
                  Umask=0o077, StandardErrorPath=str(ROOT / (label + ".log")))
    with plist(label).open("xb") as f:
        f.write(plistlib.dumps(config))
    run("/bin/launchctl", "bootstrap", GUI, str(plist(label)))


def stop(label):
    if plist(label).exists():
        config = plistlib.loads(plist(label).read_bytes())
        if config.get("Label") != label or not config["ProgramArguments"][-1].startswith(str(ROOT) + "/"):
            raise RuntimeError("Foreign launch agent")
        target = GUI + "/" + label
        if run("/bin/launchctl", "print", target, check=False).returncode == 0:
            run("/bin/launchctl", "bootout", target)
        plist(label).unlink()


def uninstall(state):
    stop(WATCH)
    for name, url in state["services"].items():
        previous, enabled = setting(name)
        if previous != LOCAL:
            continue
        run(NETWORK, "-setautoproxyurl", name, url)
        if not enabled:
            run(NETWORK, "-setautoproxystate", name, "off")
        if setting(name) != (url, enabled):
            raise RuntimeError("Restore failed; PAC server retained")
    stop(SERVER)
    archive = ROOT.with_name(ROOT.name + ".backup-" + str(time.time_ns()))
    ROOT.rename(archive)
    print("PAC removed. Private backup:", archive)


def install():
    if ROOT.exists() or ROOT.is_symlink() or any(
            plist(l).exists() or plist(l).is_symlink() for l in (SERVER, WATCH)):
        raise RuntimeError("Existing deployment detected")
    for label in (SERVER, WATCH):
        if run("/bin/launchctl", "print", GUI + "/" + label, check=False).returncode == 0:
            raise RuntimeError("LaunchAgent already loaded")
    name, url = current()
    if not identity(url) or not connected():
        raise RuntimeError("Expected company PAC and listener")
    core()
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 17892))
    AGENTS.mkdir(parents=True, exist_ok=True)
    ROOT.mkdir(mode=0o700, parents=True)
    state = {"services": {}, "last": 0}
    try:
        for file in ("manage.py", "serve.py", "domains.json", "reconnect.swift"):
            shutil.copyfile(SOURCE / file, ROOT / file)
        subprocess.run(["/usr/bin/swiftc", str(ROOT / "reconnect.swift"), "-o",
                        str(ROOT / "reconnect")], timeout=180, check=True)
        raw, _ = serve.fetch(url, ROOT / "reconnect")
        write(ROOT / "company-url", url)
        write(ROOT / "company.pac", raw)
        write(STATE, json.dumps(state))
        start(SERVER, ["/usr/bin/python3", str(ROOT / "serve.py")])
        for _ in range(30):
            try:
                ready(url)
                break
            except OSError:
                time.sleep(0.3)
        switch(name, url, state)
        start(WATCH, [str(ROOT / "reconnect")])
    except BaseException:
        uninstall(state)
        raise
    print("Combined PAC enabled on", name)


def main(action):
    os.umask(0o077)
    if action == "install":
        install()
        return 0
    if action in ("check", "uninstall", "reconcile") and not STATE.is_file():
        raise RuntimeError("No managed installation found")
    if action == "check":
        name, url = current()
        core()
        if url != LOCAL:
            raise RuntimeError("Local PAC inactive")
        ready((ROOT / "active-company-url").read_text())
        for label in (SERVER, WATCH):
            run("/bin/launchctl", "print", GUI + "/" + label)
        print("Mihomo, PAC and launch agents OK on", name)
        return 0
    if action not in ("uninstall", "reconcile"):
        raise SystemExit("Usage: manage.py install|check|uninstall")
    with (ROOT / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = json.loads(STATE.read_text())
        if action == "reconcile":
            return reconcile(state)
        uninstall(state)
    return 0


if __name__ == "__main__":
    action = sys.argv[1] if len(sys.argv) == 2 else ""
    try:
        sys.exit(main(action))
    except Exception as error:
        # Exceptions from curl, networksetup and urllib can contain private URLs.
        print("PAC", action, "failed:", type(error).__name__,
              str(error) if type(error) is RuntimeError else "", file=sys.stderr)
        sys.exit(2 if action == "reconcile" else 1)
