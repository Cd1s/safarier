#!/usr/bin/env python3
"""Start a packaged Safarier.app on this Mac and check what decides whether it is usable here.

    smoke-test-package.py Safarier.zip

Tests run from a debug build made on the same machine. Users run a release build made on another macOS version, so this
unpacks the ZIP and uses only what is inside:

1. the signature is valid and the bundled helpers start;
2. `probe` works with the default privacy features and with all of them;
3. an environment with a proxy, and one with a proxy chain (which needs the bundled sing-box), load a page whose name
   only the proxy can resolve;
4. with the proxy down the page does not load, and nothing reaches the server directly;
5. the browser window opens and shows the page.

Every capability report is printed: private WebKit interfaces that this system lacks show up there.
"""
import http.server
import json
import os
import re
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

TITLE = "Safarier package smoke test"
SITE = "smoke.safarier.test"
MUST_BE_ACTIVE = ("dataIsolation", "localNetworkGuard")
MUST_BE_ACTIVE_WITH_PROXY = ("proxy", "proxyBypassGuard")

requests = []
proxied = []


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        body = f"<!doctype html><meta charset=utf-8><title>{TITLE}</title><h1>{TITLE}</h1>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass


class Socks(socketserver.BaseRequestHandler):
    """SOCKS5 without a password. It knows one name, and otherwise reaches only this Mac."""

    def exactly(self, count):
        data = b""
        while len(data) < count:
            part = self.request.recv(count - len(data))
            if not part:
                raise ConnectionError("closed")
            data += part
        return data

    def handle(self):
        try:
            self.exactly(self.exactly(2)[1])
            self.request.sendall(b"\x05\x00")
            _, command, _, kind = self.exactly(4)
            if kind == 1:
                host = socket.inet_ntoa(self.exactly(4))
            elif kind == 3:
                host = self.exactly(self.exactly(1)[0]).decode()
            else:
                host = socket.inet_ntop(socket.AF_INET6, self.exactly(16))
            port = int.from_bytes(self.exactly(2), "big")
            proxied.append(host)
            if command != 1 or host not in (SITE, "127.0.0.1"):
                self.request.sendall(b"\x05\x02\x00\x01" + bytes(6))
                return
            with socket.create_connection(("127.0.0.1", port), timeout=20) as upstream:
                self.request.sendall(b"\x05\x00\x00\x01" + bytes(6))
                back = threading.Thread(target=self.copy, args=(upstream, self.request), daemon=True)
                back.start()
                self.copy(self.request, upstream)
                back.join(20)
        except OSError:
            pass

    @staticmethod
    def copy(source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def serve(handler):
    server = Server(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def step(text):
    print(f"\n== {text}", flush=True)


def fail(text):
    print(f"::error::package smoke test: {text}", flush=True)
    sys.exit(1)


class App:
    def __init__(self, bundle, home):
        self.binary = os.path.join(bundle, "Contents/MacOS/Safarier")
        self.home = home
        self.environment = dict(os.environ, SAFARIER_HOME=home)

    def run(self, *arguments, timeout=120, check=True):
        result = subprocess.run([self.binary, *arguments], env=self.environment, capture_output=True, text=True, timeout=timeout)
        if check and result.returncode != 0:
            print(result.stdout, result.stderr, sep="\n")
            fail(f"`safarier {arguments[0]}` exited with {result.returncode}")
        return result

    def create(self, *arguments):
        """The last line of `profile create` and `proxy add` is the new identifier."""
        lines = self.run(*arguments).stdout.split()
        if not lines or not re.fullmatch(r"[0-9A-Fa-f-]{36}", lines[-1]):
            fail(f"no identifier from `safarier {' '.join(arguments[:2])}`: {lines[-3:]}")
        return lines[-1]

    def log(self, profile):
        try:
            with open(os.path.join(self.home, "logs", f"{profile}.log"), encoding="utf-8", errors="replace") as handle:
                return handle.read()[-6000:]
        except OSError as error:
            return f"(no log: {error})"

    def probe(self, label, profile, *arguments, required=MUST_BE_ACTIVE):
        step(f"probe: {label}")
        result = self.run("probe", profile, *arguments, check=False)
        if result.returncode != 0:
            print(result.stdout[-4000:], result.stderr[-4000:], sep="\n")
            fail(f"{label}: probe exited with {result.returncode}")
        report, _ = json.JSONDecoder().raw_decode(result.stdout[result.stdout.index("{"):])
        print("environment:", json.dumps(report["environment"], ensure_ascii=False))
        for name, state in sorted(report["capabilities"].items()):
            print(f"  {name}: {state['state']}  {state['detail'] or ''}")
        for line in report["spi"]["diagnostics"]:
            print(f"  [spi] {line}")
        for name in required:
            if report["capabilities"][name]["state"] != "active":
                fail(f"{label}: {name} is {report['capabilities'][name]['state']}")


def main():
    # A short path: the control socket of an environment lives below it, and socket paths are limited to 104 bytes.
    work = tempfile.mkdtemp(prefix="sfr-", dir="/tmp")
    try:
        check(sys.argv[1], work)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    step("passed")


def check(archive, work):
    step("package")
    subprocess.run(["sw_vers"], check=True)
    subprocess.run(["ditto", "-x", "-k", archive, work], check=True)
    bundle = os.path.join(work, "Safarier.app")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    subprocess.run(["vtool", "-show-build", os.path.join(bundle, "Contents/MacOS/Safarier")], check=True)
    subprocess.run([os.path.join(bundle, "Contents/Helpers/sing-box"), "version"], check=True)
    subprocess.run([os.path.join(bundle, "Contents/Helpers/mieru"), "version"], check=True)

    app = App(bundle, os.path.join(work, "home"))
    site, entry, exit_ = serve(Site), serve(Socks), serve(Socks)
    url = f"http://{SITE}:{site.server_address[1]}/"

    direct = app.create("profile", "create", "--name", "direct", "--mode", "ephemeral")
    app.probe("default features", direct)
    app.probe("all features", direct, "--spi", "all")

    def proxy(name, server, *arguments):
        port = str(server.server_address[1])
        return app.create("proxy", "add", "--name", name, "--kind", "socks5", "--host", "127.0.0.1", "--port", port, *arguments)

    # A fixed language and time zone: following the proxy would ask an outside service where its exit is.
    fixed = ("--mode", "ephemeral", "--lang", "en-US,en", "--tz", "America/Los_Angeles")
    first = proxy("entry", entry)
    chain = proxy("exit", exit_, "--upstream-proxy", first)
    single = app.create("profile", "create", "--name", "proxied", *fixed, "--proxy", first)
    chained = app.create("profile", "create", "--name", "chained", *fixed, "--proxy", chain)
    for label, profile in (("proxy", single), ("proxy chain through sing-box", chained)):
        requests.clear()
        proxied.clear()
        app.probe(label, profile, "--url", url, required=MUST_BE_ACTIVE + MUST_BE_ACTIVE_WITH_PROXY)
        if SITE not in proxied or not requests:
            fail(f"{label}: the page did not come through the proxy (proxy saw {proxied}, server saw {requests})")

    step("browser window")
    started = app.run("launch", single, "--url", url, "--background").stdout
    print(started.strip())
    pid = int(re.search(r"pid (\d+)", started)[1])
    try:
        deadline = time.time() + 60
        while True:
            snapshot = app.run("agent", "snapshot", single, check=False)
            if TITLE in snapshot.stdout:
                print(snapshot.stdout.strip())
                break
            if time.time() > deadline:
                print(snapshot.stdout, snapshot.stderr, app.log(single), sep="\n")
                fail("the browser window did not show the page")
            time.sleep(1)
    finally:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            print(app.log(single))
            fail("the browser process ended by itself")
    time.sleep(3)

    step("proxy down")
    for server in (entry, exit_):
        server.shutdown()
        server.server_close()
    requests.clear()
    result = app.run("probe", single, "--url", url, check=False)
    print(f"probe exited with {result.returncode}")
    if result.returncode != 3 or requests:
        print(result.stdout[-3000:], result.stderr[-3000:], sep="\n")
        fail(f"with the proxy down the page load must fail (server saw {requests})")


if __name__ == "__main__":
    main()
