"""Offline tests. No launchd, networksetup, live PAC downloads or listeners."""
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import patch, Mock
from types import SimpleNamespace

import manage as m
import serve

URL = "https://pac.example.test/" + "a" * 12 + "/" + "b" * 32 + "/example/proxy.pac"
NEW = URL.replace("b" * 32, "c" * 32)
RAW = b'function FindProxyForURL(url, host) { return host === "office" ? "SOCKS localhost:1234" : "DIRECT"; }'


class Tests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        for obj, key, value in [
            (m, "ROOT", self.base / "state"), (m, "STATE", self.base / "state/managed.json"),
            (m, "AGENTS", self.base / "agents"), (serve, "CACHE", self.base / "cache"),
            (serve, "ACTIVE_URL", self.base / "active"), (serve, "ORIGINAL_URL", self.base / "url"),
            (serve, "ORIGINAL_PAC", self.base / "raw"),
            (m, "run", Mock(side_effect=AssertionError("unexpected external command"))),
        ]:
            p = patch.object(obj, key, value)
            p.start()
            self.addCleanup(p.stop)

    def test_domains_in_javascript(self):
        script = serve.compose(RAW).decode() + """
        const assert = require('assert');
        const route = host => FindProxyForURL('https://' + host, host);
        for (const domain of %s) {
            assert.equal(route(domain), 'PROXY 127.0.0.1:17890');
            assert.equal(route('WWW.' + domain.toUpperCase() + '.'), 'PROXY 127.0.0.1:17890');
            assert.equal(route('not' + domain), 'DIRECT');
            assert.equal(route(domain + '.example.test'), 'DIRECT');
        }
        assert.equal(route('office'), 'SOCKS localhost:1234');
        """ % json.dumps(serve.domains())
        subprocess.run(["node", "-"], input=script, text=True, check=True)

    def test_login_callback_stays_local(self):
        raw = b'function FindProxyForURL(url, host) { return "SOCKS localhost:1234"; }'
        script = serve.compose(raw).decode() + """
        const assert = require('assert');
        const route = host => FindProxyForURL('http://' + host + ':1455/auth/callback', host);
        for (const host of ['localhost', 'LOCALHOST.', '127.0.0.1', '::1', '[::1]']) {
            assert.equal(route(host), 'DIRECT');
        }
        for (const host of ['localhost.example.test', '127.0.0.1.example.test', 'office']) {
            assert.equal(route(host), 'SOCKS localhost:1234');
        }
        """
        subprocess.run(["node", "-"], input=script, text=True, check=True)

    def test_syntax(self):
        validator = str(self.base / "validator")
        subprocess.run(["/usr/bin/swiftc", str(m.SOURCE / "reconnect.swift"), "-o", validator], check=True)
        for raw, valid in [(RAW, True), (RAW + b"{", False)]:
            result = subprocess.run([validator, "--syntax"], input=serve.compose(raw))
            self.assertEqual(result.returncode == 0, valid)
        with self.assertRaises(ValueError):
            serve.compose(b"<html></html>")

    def test_origin(self):
        self.assertEqual(m.identity(NEW), m.identity(URL))
        for other in [None, m.LOCAL, URL + "?x", URL.replace("https", "http"),
                      URL.replace("pac.example", "other.example"), URL + "/x",
                      URL.replace("pac.example", "user@pac.example"), URL + "new"]:
            self.assertNotEqual(m.identity(URL), m.identity(other))

    def test_network(self):
        for name in ("Wi-Fi", "USB 10/100/1000 LAN"):
            m.run.side_effect = [SimpleNamespace(stdout=s) for s in (
                "  PrimaryService : abc\n", " UserDefinedName : " + name,
                " ProxyAutoConfigEnable : 1\n ProxyAutoConfigURLString : " + URL,
                "URL: " + URL + "\nEnabled: Yes")]
            self.assertEqual(m.current(), (name, URL))

    def test_cache(self):
        serve.ACTIVE_URL.write_text(URL)
        server = SimpleNamespace(snapshot=(URL, b"previous"), refresh_lock=threading.Lock())
        with patch.object(serve, "fetch", side_effect=OSError("offline")):
            self.assertIsNone(serve.get_body(server, force=True))
            self.assertEqual(serve.get_body(server), b"previous")
            serve.ACTIVE_URL.write_text(NEW)
            self.assertIsNone(serve.get_body(server))
        with patch.object(serve, "fetch", return_value=(RAW, serve.compose(RAW))):
            self.assertEqual(serve.get_body(server), serve.compose(RAW))
            self.assertEqual(serve.load_cache(), server.snapshot)

    def test_reconnect(self):
        m.ROOT.mkdir()
        (m.ROOT / "company-url").write_text(URL)
        state = {"services": {}, "last": 0}
        with patch.object(m, "current") as current, patch.object(m, "connected") as connected, \
                patch.object(m, "switch") as switch:
            for url in (None, m.LOCAL, "https://other.example.test"):
                current.return_value = ("Wi-Fi", url)
                self.assertEqual(m.reconcile(state), 0)
            current.return_value = ("Ethernet", NEW)
            connected.return_value = False
            self.assertEqual(m.reconcile(state), 2)
            switch.assert_not_called()
            connected.return_value = True
            self.assertEqual(m.reconcile(state), 0)
            switch.assert_called_once_with("Ethernet", NEW, state)

    def test_failed_refresh_preserves_source(self):
        m.ROOT.mkdir()
        (m.ROOT / "company-url").write_text(URL)
        with patch.object(m, "core"), patch.object(m, "ready", side_effect=OSError):
            with self.assertRaises(OSError):
                m.switch("Ethernet", NEW, {"services": {}, "last": 0})
        self.assertEqual((m.ROOT / "active-company-url").read_text(), URL)
        m.run.assert_not_called()

    def test_existing_installation(self):
        m.ROOT.mkdir()
        with self.assertRaises(RuntimeError):
            m.install()

    def lifecycle(self, fail, manual=False):
        settings = {"Ethernet": (URL, True)}
        def command(*args, **kwargs):
            if args[0] == m.NETWORK:
                self.assertEqual(args[1], "-setautoproxyurl")
                settings[args[2]] = (args[3], True)
            elif args[0] == "/bin/launchctl":
                if args[1] == "print" and not m.AGENTS.exists():
                    return SimpleNamespace(returncode=113)
                if fail and args[1] == "bootstrap" and "reconnect" in args[-1]:
                    raise RuntimeError("simulated failure")
            else:
                self.fail(args[0])
            return SimpleNamespace(returncode=0)
        m.run.side_effect = command
        with patch.object(m, "current", return_value=("Ethernet", URL)), \
                patch.object(m, "setting", side_effect=settings.get), \
                patch.object(m, "connected", return_value=True), patch.object(m, "core"), \
                patch.object(m, "ready"), patch.object(m.socket, "socket"), \
                patch.object(m.subprocess, "run"), patch.object(serve, "fetch", return_value=(RAW, b"")):
            if fail:
                with self.assertRaisesRegex(RuntimeError, "simulated"):
                    m.install()
            else:
                m.install()
                self.assertEqual(settings["Ethernet"], (m.LOCAL, True))
                if manual:
                    settings["Ethernet"] = ("other", False)
                m.uninstall(json.loads(m.STATE.read_text()))
            self.assertEqual(settings["Ethernet"], ("other", False) if manual else (URL, True))
            self.assertFalse(m.ROOT.exists())
            self.assertEqual(list(m.AGENTS.iterdir()), [])

    def test_rollback(self):
        self.lifecycle(True)

    def test_uninstall(self):
        self.lifecycle(False)

    def test_manual_change(self):
        self.lifecycle(False, True)


if __name__ == "__main__":
    unittest.main()
