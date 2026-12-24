#!/usr/bin/env python3
"""Start a packaged Safarier.app on this Mac and check what decides whether it is usable here.

    smoke-test-package.py Safarier.zip

Tests run from a debug build made on the same machine and without an app bundle. Users run a release build made on another
macOS version, and macOS treats a bundled app differently. So this unpacks the ZIP into a folder with a space in its name and
uses only what is inside:

1. signatures, bundled helpers, translations and icon;
2. `probe` with the default privacy features and with all of them;
3. an http page without a proxy, through a proxy, and through a proxy chain (which needs the bundled sing-box);
4. an http subscription;
5. two environments open at the same time: the page is shown, a userscript reaches an http host and a local port, and a page
   that asks for location and speech recognition gets neither and does not end the app;
6. with the proxy down the page does not load, and nothing reaches the server directly;
7. in CI, with the system's proxy settings changed: an environment without a proxy uses them for its pages and for the lookup
   of its exit alike;
8. the manager starts and keeps running.

Without a proxy the name direct.safarier.test must lead to 127.0.0.1 (/etc/hosts). Outside CI those steps are skipped if it
does not.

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
DIRECT = "direct.safarier.test"
MUST_BE_ACTIVE = ("dataIsolation", "localNetworkGuard")
MUST_BE_ACTIVE_WITH_PROXY = ("proxy", "proxyBypassGuard")

PAGE = f"<!doctype html><meta charset=utf-8><title>{TITLE}</title><h1>{TITLE}</h1>"
NODE = "trojan://password@127.0.0.1:443#Smoke"
# Reports what the page got for each question, or "silent" when there is no answer.
PERMISSIONS = """<!doctype html><meta charset=utf-8><title>permissions</title><script>
const report = (name, text) => fetch('/answer/' + name + '/' + encodeURIComponent(text));
const once = (name, ask) => {
  let done = false;
  const answer = text => { if (!done) { done = true; report(name, text); } };
  setTimeout(answer, 8000, 'silent');
  try { ask(answer); } catch (error) { answer('threw ' + error.name); }
};
once('location', answer => navigator.geolocation.getCurrentPosition(() => answer('granted'), error => answer('error ' + error.code)));
once('speech', answer => {
  const speech = new webkitSpeechRecognition();
  speech.onerror = event => answer('error ' + event.error);
  speech.onstart = () => answer('granted');
  speech.start();
});
</script>"""
USERSCRIPT = """// ==UserScript==
// @name Smoke
// @namespace smoke
// @version 1.0
// @match *://smoke.safarier.test/*
// @grant GM_xmlhttpRequest
// @connect smoke.safarier.test
// @connect 127.0.0.1
// ==/UserScript==
GM_xmlhttpRequest({ method: 'GET', url: location.origin + '/userscript-host' });
GM_xmlhttpRequest({ method: 'GET', url: 'http://127.0.0.1:' + location.port + '/userscript-local' });
"""

requests = []
proxied = []


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        body = PERMISSIONS if self.path == "/permissions" else NODE if self.path == "/subscription" else PAGE
        body = body.encode()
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


class Failure(Exception):
    pass


failures = []


def fail(text):
    raise Failure(text)


def attempt(action, *arguments, **options):
    """One failed step does not hide what the others would show."""
    try:
        action(*arguments, **options)
    except (Failure, subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError) as error:
        failures.append(str(error))
        print(f"::error::package smoke test: {error}", flush=True)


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
            error = re.search(r'"error" : "(.*)"', result.stdout)
            print(error[1] if error else result.stdout[-3000:], result.stderr[-3000:], sep="\n")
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
        attempt(check, sys.argv[1], work)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    step(f"{len(failures)} steps failed" if failures else "passed")
    sys.exit(1 if failures else 0)


def check(archive, work):
    step("package")
    subprocess.run(["sw_vers"], check=True)
    folder = os.path.join(work, "App folder")
    subprocess.run(["ditto", "-x", "-k", archive, folder], check=True)
    bundle = os.path.join(folder, "Safarier.app")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    subprocess.run(["vtool", "-show-build", os.path.join(bundle, "Contents/MacOS/Safarier")], check=True)
    for helper in ("sing-box", "mieru"):
        path = os.path.join(bundle, "Contents/Helpers", helper)
        subprocess.run(["codesign", "--verify", "--strict", path], check=True)
        subprocess.run([path, "version"], check=True)
    for language in ("en", "ru", "tr", "zh-Hans"):
        strings = os.path.join(bundle, "Contents/Resources", f"{language}.lproj", "Localizable.strings")
        subprocess.run(["plutil", "-lint", strings], check=True)
    if not os.path.isfile(os.path.join(bundle, "Contents/Resources/AppIcon.icns")):
        fail("the app has no icon")

    app = App(bundle, os.path.join(work, "home"))
    site, entry, exit_ = serve(Site), serve(Socks), serve(Socks)
    port = site.server_address[1]
    url = f"http://{SITE}:{port}/"

    direct = app.create("profile", "create", "--name", "direct", "--mode", "ephemeral")
    attempt(app.probe, "default features", direct)
    attempt(app.probe, "all features", direct, "--spi", "all")
    if resolves_here(DIRECT):
        attempt(app.probe, "http page without a proxy", direct, "--url", f"http://{DIRECT}:{port}/")
        attempt(subscription, app, f"http://{DIRECT}:{port}/subscription")
    elif os.environ.get("CI"):
        attempt(fail, f"{DIRECT} does not lead to this machine: add it to /etc/hosts")
    else:
        step(f"skipped the http page and the subscription without a proxy: {DIRECT} is not in /etc/hosts")

    def proxy(name, server, *arguments):
        address = ("--host", "127.0.0.1", "--port", str(server.server_address[1]))
        return app.create("proxy", "add", "--name", name, "--kind", "socks5", *address, *arguments)

    # A fixed language and time zone: following the proxy would ask an outside service where its exit is.
    fixed = ("--mode", "ephemeral", "--lang", "en-US,en", "--tz", "America/Los_Angeles")
    first = proxy("entry", entry)
    chain = proxy("exit", exit_, "--upstream-proxy", first)
    single = app.create("profile", "create", "--name", "proxied", *fixed, "--proxy", first)
    chained = app.create("profile", "create", "--name", "chained", *fixed, "--proxy", chain)
    attempt(through_proxy, app, "proxy", single, url)
    attempt(through_proxy, app, "proxy chain through sing-box", chained, url)
    # The second environment may use the local network, for the userscript and for the page on 127.0.0.1.
    scripted = app.create("profile", "create", "--name", "scripted", *fixed, "--proxy", first, "--allow-local-network",
                          "--url", url, "--url", f"http://127.0.0.1:{port}/permissions")
    attempt(windows, app, single, scripted, url)
    for server in (entry, exit_):
        server.shutdown()
        server.server_close()
    attempt(proxy_down, app, single, url)
    if os.environ.get("CI"):
        attempt(system_proxy, app, url)
    else:
        step("skipped the system proxy: this would change the network settings of this Mac")
    attempt(manager, app)


def resolves_here(name):
    try:
        return socket.gethostbyname(name) == "127.0.0.1"
    except OSError:
        return False


def subscription(app, url):
    step("http subscription")
    output = app.run("sub", "add", "--name", "smoke", "--url", url).stdout.strip()
    print(output)
    if "(1 nodes)" not in output:
        fail("the subscription did not give its node")


def through_proxy(app, label, profile, url):
    requests.clear()
    proxied.clear()
    app.probe(label, profile, "--url", url, required=MUST_BE_ACTIVE + MUST_BE_ACTIVE_WITH_PROXY)
    if SITE not in proxied or not requests:
        fail(f"{label}: the page did not come through the proxy (proxy saw {proxied}, server saw {requests})")


def wait_until(condition, seconds):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if condition():
            return True
        time.sleep(0.5)
    return False


def windows(app, single, scripted, url):
    step("two environments at the same time")
    script = os.path.join(app.home, "smoke.user.js")
    with open(script, "w", encoding="utf-8") as handle:
        handle.write(USERSCRIPT)
    app.run("script", "add", script, "--profile", scripted)
    requests.clear()
    running = {}
    problems = []
    try:
        for profile, arguments in ((single, ("--url", url)), (scripted, ())):
            started = app.run("launch", profile, *arguments, "--background").stdout
            print(started.strip())
            running[profile] = int(re.search(r"pid (\d+)", started)[1])

        def shown(profile):
            return TITLE in app.run("agent", "snapshot", profile, "--tab", "1", check=False).stdout

        for name, profile in (("first", single), ("second", scripted)):
            if not wait_until(lambda: shown(profile), 30):
                problems.append(f"the {name} environment did not show the page")
        for path in ("/userscript-host", "/userscript-local"):
            if not wait_until(lambda: path in requests, 10):
                problems.append(f"no userscript request for {path}")
        # Background tabs load when they are selected.
        app.run("agent", "focus", scripted, "--tab", "2", check=False)
        for question in ("location", "speech"):
            answers = lambda: [path for path in requests if path.startswith(f"/answer/{question}/")]
            if not wait_until(answers, 15):
                problems.append(f"the page did not report about {question}")
                continue
            print(answers()[0])
            if "granted" in answers()[0]:
                problems.append(f"{question} was granted without a question")
    finally:
        for profile, pid in running.items():
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                problems.append("a browser process ended by itself")
        time.sleep(2)
        if problems:
            for profile in running:
                print(app.log(profile))
    if problems:
        fail("; ".join(problems))


def manager(app):
    step("manager")
    process = subprocess.Popen([app.binary], env=app.environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        output, _ = process.communicate(timeout=8)
    except subprocess.TimeoutExpired:
        process.terminate()
        process.communicate(timeout=20)
        print("still running after 8 seconds")
        return
    fail(f"the manager ended by itself with {process.returncode}: {output[-2000:]}")


def proxy_down(app, profile, url):
    step("proxy down")
    requests.clear()
    result = app.run("probe", profile, "--url", url, check=False)
    # A page that never loads proves nothing if it fails for another reason.
    error = re.search(r'"error" : "(.*)"', result.stdout)
    print(f"probe exited with {result.returncode}: {error and error[1]}")
    if result.returncode != 3 or requests or "-1022" in result.stdout:
        print(result.stdout[-3000:], result.stderr[-3000:], sep="\n")
        fail(f"with the proxy down the page load must fail for that reason (server saw {requests})")


def system_proxy(app, url):
    """Many VPN apps only set a system proxy. If the lookup went another way than the pages, "Follow Exit IP" would give the
    environment the time zone of another place."""
    step("direct environment behind a system proxy")
    listing = subprocess.run(["networksetup", "-listallnetworkservices"], capture_output=True, text=True, check=True).stdout
    services = [name for name in listing.splitlines()[1:] if not name.startswith("*")]
    server = serve(Socks)
    profile = app.create("profile", "create", "--name", "exit", "--mode", "ephemeral", "--tz", "proxy")
    requests.clear()
    proxied.clear()
    try:
        for name in services:
            subprocess.run(["sudo", "networksetup", "-setsocksfirewallproxy", name, "127.0.0.1", str(server.server_address[1])], check=True)
        time.sleep(1)
        app.probe("system proxy", profile, "--url", url)
    finally:
        for name in services:
            subprocess.run(["sudo", "networksetup", "-setsocksfirewallproxystate", name, "off"], check=True)
    print("the system proxy was asked for", sorted(set(proxied)))
    if SITE not in proxied or not requests:
        fail("the page did not come through the system proxy")
    if "ipwho.is" not in proxied:
        fail("the exit was looked up around the system proxy")


if __name__ == "__main__":
    main()
