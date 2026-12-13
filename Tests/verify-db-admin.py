"""Run the shared DB administration acceptance checks with offline fixtures on macOS."""

import errno
import fcntl
import argparse
from datetime import datetime
from contextlib import closing
from html.parser import HTMLParser
import gzip
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import select
import shutil
import socket
import stat
import statistics
import threading
import subprocess
import tempfile
import time
import sys
from urllib.parse import urlencode, urlsplit

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "Tests/ScopeVerification"))
from cli_diagnostics import assert_clean, report_cli_failure

BREW = Path("/opt/homebrew")
EXCLUDED = {80, 443, 3306, 8080, 8888, 8889, 9000, 11111, 18079, 18080, 18378, 18379,
            54305, 62423, 63698, 61349, 63153, 63233, 53459}


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def ports(address, count, excluded=()):
    held = []
    try:
        while len(held) < count:
            with closing(socket.socket()) as listener:
                port = 49152 + secrets.randbelow(16384)
                if port in EXCLUDED.union(excluded):
                    continue
                try:
                    listener.bind((address, port))
                except OSError as error:
                    if error.errno == errno.EADDRINUSE:
                        continue
                    raise
                listener.listen()
                if listener.getsockname()[1] not in EXCLUDED.union(excluded):
                    held.append(listener.dup())
        return [listener.getsockname()[1] for listener in held]
    finally:
        for listener in held:
            listener.close()


class Form(HTMLParser):
    def __init__(self, html):
        super().__init__()
        self.inputs = {}
        self.feed(html)

    def handle_starttag(self, tag, attrs):
        if tag != "input":
            return
        attrs = dict(attrs)
        if attrs.get("type") == "hidden" and attrs.get("name"):
            self.inputs[attrs["name"]] = attrs.get("value", "")


def request(port, path, *, address="127.0.0.1", params=None, cookies=None, host=None):
    headers = {}
    if host:
        headers["Host"] = host
    if cookies:
        headers["Cookie"] = "; ".join(f"{key}={value}" for key, value in cookies.items())
    if params is not None:
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    with closing(http.client.HTTPConnection(address, port, timeout=6)) as connection:
        connection.request("POST" if params is not None else "GET", path,
                           urlencode(params) if params is not None else None, headers)
        response = connection.getresponse()
        if cookies is not None:
            for key, value in response.getheaders():
                if key.lower() == "set-cookie":
                    name, _, data = value.split(";", 1)[0].partition("=")
                    cookies[name] = data
        return response.status, response.read().decode("utf-8", "replace"), response.getheader("Location")


def follow(port, response, cookies):
    for _ in range(4):
        code, _, destination = response
        if code not in (301, 302, 303) or not destination:
            return response
        location = urlsplit(destination)
        check(location.hostname in (None, "127.0.0.1", "localhost") and location.port in (None, port),
              "Unexpected redirect host or port")
        response = request(port, (location.path or "/") + ("?" + location.query if location.query else ""),
                           cookies=cookies)
    raise RuntimeError("Excess redirects")


def make_prefix(root):
    prefix = root / "brew"
    opt = prefix / "opt"
    opt.mkdir(parents=True)
    for formula in ("mariadb@11.8", "httpd", "openssl@3"):
        (opt / formula).symlink_to((BREW / "opt" / formula).resolve(strict=True), target_is_directory=True)
    (prefix / "etc").mkdir()
    (prefix / "etc/httpd").symlink_to((BREW / "etc/httpd").resolve(strict=True), target_is_directory=True)
    return prefix


def write_prefix(local, prefix):
    local_config = local / "config/local.json"
    settings = json.loads(local_config.read_text())
    settings["brewPrefix"] = prefix.as_uri()
    local_config.write_text(json.dumps(settings))


class Scenario:
    def __init__(self, options, root):
        self.options = options
        self.root = root
        self.local = root / "l"
        self.shared = root / "s"
        self.shared.mkdir()
        self.cli = options.cli.resolve(strict=True)
        self.env = dict(os.environ, LOCALWEB_PREFERENCES_FILE=str(root / "preferences.json"),
                        LOCALWEB_LANGUAGE="en", HOMEBREW_NO_AUTO_UPDATE="1", HOMEBREW_NO_ANALYTICS="1",
                        PYTHONDONTWRITEBYTECODE="1")
        self.runtime = self.local / "run/db-admin"
        self.admin_port = None
        self.wordpress = "wp"
        self.passwords = {}
        self.test_secrets = []
        self.canary = secrets.token_hex(16)
        self.cli_pids = []
        self.started_at = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    def new_password(self):
        value = self.canary + secrets.token_urlsafe(24)
        self.test_secrets.append(value)
        return value

    def assert_clean(self, data):
        assert_clean(data, self.test_secrets)

    def target(self, site):
        return "stack"

    def set_password(self, site, *, fail=False):
        password = self.new_password()
        result = self.lws("db-admin", "set-password", "--target", self.target(site),
                          "--password-stdin", stdin=password + "\n", fail=fail)
        if not fail:
            self.passwords[site] = password
        return result

    def lws(self, *words, fail=False, timeout=100, stdin=None):
        expected = fail if isinstance(fail, tuple) else ()
        if fail is True and words[0] == "db-admin":
            target = words[words.index("--target") + 1] if "--target" in words else "stack"
            state = json.loads(self.lws("db-admin", "db-status", "--target", target, "--json"))
            action = words[1]
            if action in ("db-start", "db-stop"):
                expected = (state.get("startBlock" if action == "db-start" else "stopBlock"),)
            elif action == "set-password":
                expected = (state.get("connectionBlock"),)
            elif action == "open":
                status = self.admin_status(self.wordpress)
                expected = (state.get("reason") or status.get("phpMyAdminBlock"),)
        if fail:
            expected = tuple(reason for reason in expected if reason)
            check(expected, f"Missing expected refusal reason for {words[:2]}")
        with subprocess.Popen([self.cli, "--home", self.local, *map(str, words)], env=self.env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
            self.cli_pids.append(child.pid)
            try:
                stdout, stderr = child.communicate(stdin, timeout=timeout)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate()
                raise
            self.assert_clean((stdout + stderr).encode())
            if child.returncode != (1 if fail else 0) or (fail and not any(reason in stderr for reason in expected)):
                report_cli_failure(self.cli, self.local, self.env, stderr, self.assert_clean)
                if fail:
                    self.assert_clean(repr(expected).encode())
                    print(f"Expected refusal: {expected}", file=sys.stderr, flush=True)
                raise RuntimeError(f"localweb {words[:2]} unexpected result (exit {child.returncode})")
            if fail:
                check(stderr.strip().startswith("localweb: "), f"Missing CLI diagnostic for {words[:2]}")
            return stderr.strip() if fail else stdout.strip()

    def admin_status(self, site):
        return json.loads(self.lws("db-admin", "status", "--target", self.target(site), "--json"))

    def observe_while_locked(self):
        with (self.local / ".lock").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            started = time.monotonic()
            result = json.loads(self.lws("db-admin", "db-status", "--observe", "--json", timeout=2))
            check(result.get("state") == "busy" and time.monotonic() - started < 1, "Observer waited for lock")
        print("PASS busy observation returned within one second", flush=True)

    def observation_inventory(self):
        entries = {}
        for root in (self.local, self.shared):
            for path in (root, *root.rglob("*")):
                info = path.lstat()
                relative = path.relative_to(self.root)
                entries[relative] = (stat.S_IFMT(info.st_mode), info.st_size, info.st_mtime_ns)
        return entries

    def observation_services(self):
        # Match fixture arguments and include children which overwrite their process title.
        lines = subprocess.check_output(["/bin/ps", "-axo", "pid=,ppid=,comm=,args="], text=True).splitlines()
        # Use pid/ppid and argv for membership, then sample executable names separately.
        # Supervisor health checks spawn short-lived SQL/lsof clients during normal idle time.
        rows = [line.split(maxsplit=2) for line in lines if len(line.split(maxsplit=2)) == 3]
        owned = {pid for pid, _, args in rows
                 if str(self.local) + "/" in args or str(self.local) + " " in args}
        while True:
            children = {pid for pid, parent, _ in rows if parent in owned}
            if children <= owned:
                break
            owned.update(children)
        commands = subprocess.check_output(["/bin/ps", "-axo", "pid=,comm="], text=True).splitlines()
        services = set()
        for line in commands:
            pid, name = line.strip().split(maxsplit=1)
            if pid in owned and Path(name).name in ("mariadbd", "mysqld", "httpd", "php-fpm"):
                services.add((pid, Path(name).name))
        return services

    def observe_repeatedly(self, site, state, *, reason=None, web=False):
        target = "stack"
        data = self.local
        sock = self.local / "run/mariadb.sock"
        def grants():
            if state == "running":
                rows = [self.sql(sock, "mysql", f"SELECT * FROM {table} ORDER BY Host, User" +
                                 (", Db" if table == "db" else "") + ";") for table in ("user", "db")]
                return hashlib.sha256(json.dumps(rows).encode()).digest()
            # Offline comparison avoids starting MariaDB merely to query it.
            return {p.name: hashlib.sha256(p.read_bytes()).digest() for p in (data / "mariadb/mysql").iterdir()
                    if p.is_file() and p.name.split(".")[0] in ("global_priv", "db", "user")}
        before_grants = grants()
        check(bool(before_grants), "No privilege tables to compare")
        services = self.observation_services()
        before = self.observation_inventory()
        logs = {path: hashlib.sha256((self.root / path).read_bytes()).digest() for path, meta in before.items()
                if meta[0] == stat.S_IFREG and path.suffix == ".log"}
        for _ in range(20):
            result = json.loads(self.lws("db-admin", "db-status", "--observe", "--target", target, "--json"))
            permission = result["permissions"]
            check(permission["state"] == state, "Unexpected observed state")
            check(result["instanceRunning"] == web, "Unexpected observed phpMyAdmin state")
            for allowed, block in (("canStart", "startBlock"), ("canStop", "stopBlock")):
                check(permission[allowed] == (permission.get(block) is None), "Inconsistent database action reason")
            check(bool(result.get("closePHPMyAdminBlock")) != web, "Inconsistent phpMyAdmin close reason")
            if web:
                check("phpMyAdmin" in permission["users"] and site in permission["users"] and
                      not result.get("phpMyAdminBlock"), "Missing active site or phpMyAdmin permission")
            if state == "running" and not web:
                check(bool({"DB 管理の保持", "DB administration hold"}.intersection(permission["users"])),
                      "Missing administration hold")
            if reason:
                check(permission.get("reason") in reason, "Missing observation refusal reason")
        after = self.observation_inventory()
        check(before.keys() == after.keys(), "Observation added or removed fixture entries")
        for path, meta in before.items():
            if after[path] == meta:
                continue
            if path in logs and after[path][0] == meta[0] and after[path][1] > meta[1]:
                with (self.root / path).open("rb") as log:
                    if hashlib.sha256(log.read(meta[1])).digest() == logs[path]:
                        continue
            raise RuntimeError(f"Observation changed {path}")
        check(before_grants == grants(), "Observation changed database privileges")
        after_services = self.observation_services()
        check(services == after_services, f"Service process delta={services ^ after_services}")
        print(f"PASS 20 unchanged observations {target} {state} web={web} "
              f"entries={len(before)} servicePIDs={len(services)}", flush=True)

    def sql(self, path, schema, statement):
        check(path.is_socket() and path.is_relative_to(self.local),
              "SQL socket is outside the synthetic instance")
        result = subprocess.run([BREW / "opt/mariadb@11.8/bin/mariadb", "--no-defaults", "--protocol=socket",
                                 f"--socket={path}", f"--user={pwd.getpwuid(os.getuid()).pw_name}",
                                 "--batch", "--skip-column-names", schema],
                                input=statement, capture_output=True, text=True, timeout=10, env=self.env)
        check(result.returncode == 0, "Fixture SQL failed")
        return result.stdout.strip()

    def login(self, port, username, password, schema, table):
        cookies = {}
        status, html, _ = request(port, "/", cookies=cookies)
        form = Form(html).inputs
        check(status == 200 and "pma_username" in html and "token" in form, "phpMyAdmin login unavailable")
        form.update(pma_username=username, pma_password=password)
        status, html, _ = follow(port, request(port, "/index.php?route=/", params=form, cookies=cookies), cookies)
        check(status == 200 and "pma_username" not in html, "phpMyAdmin login failed")
        page = request(port, "/index.php?" + urlencode({"route": "/database/structure", "db": schema}),
                       cookies=cookies)
        status, html, _ = follow(port, page, cookies)
        check(status == 200 and table in html, "phpMyAdmin did not show the target table")
        return cookies, html

    def reject_login(self, port, username, password):
        cookies = {}
        status, page, _ = request(port, "/", cookies=cookies)
        form = Form(page).inputs
        check(status == 200 and "token" in form, "Login form missing")
        form.update(pma_username=username, pma_password=password)
        _, page, _ = follow(port, request(port, "/index.php?route=/", params=form, cookies=cookies), cookies)
        check("pma_username" in page, "Unexpected successful login")

    def scan_files(self):
        overlap = max(map(len, self.test_secrets))
        for directory in (self.local, self.shared):
            for path in directory.rglob("*"):
                if path.is_symlink() or not path.is_file():
                    continue
                with path.open("rb") as handle:
                    tail = b""
                    while block := handle.read(1024 * 1024):
                        self.assert_clean(tail + block)
                        tail = block[-overlap:]

    def schema_access(self, site, allowed, forbidden, info=None):
        if info is None:
            info = self.admin_status(site)["connection"]
        # The verification client receives credentials on stdin. Its queries return only booleans.
        php = BREW / "opt/php@8.3/bin/php"
        code = """
        mysqli_report(MYSQLI_REPORT_OFF);
        [$socket,$user,$pass,$allowed,$denied] = json_decode(stream_get_contents(STDIN), true);
        $db = mysqli_connect("localhost",$user,$pass,null,0,$socket);
        if (!$db) exit(1);
        $visible = array_column(mysqli_fetch_all(mysqli_query($db,"SHOW DATABASES")),0);
        foreach ($allowed as $schema) if (!in_array($schema,$visible,true) || !mysqli_select_db($db,$schema)) exit(2);
        foreach ($denied as $schema) if (in_array($schema,$visible,true) || mysqli_select_db($db,$schema)) exit(3);
        """
        socket_path = Path(urlsplit(info["socket"]).path)
        data = json.dumps([str(socket_path), info["username"], self.passwords[site], allowed, forbidden])
        result = subprocess.run([php, "-n", "-r", code], input=data, text=True, capture_output=True, timeout=10)
        self.assert_clean((result.stderr + result.stdout).encode())
        check(result.returncode == 0, "Unexpected SQL schema access")

    def protect_snapshot(self):
        path = self.local / "run/mariadb.sock"
        accounts = json.loads((self.local / "config/accounts.json").read_text())
        protected = ["root", "lw_admin", "lw_monitor", pwd.getpwuid(os.getuid()).pw_name,
                     *["lw_" + site for site in accounts["sites"]]]
        result = [self.sql(path, "mysql", "SELECT Host,User,Priv FROM global_priv WHERE User != '_lws_db_admin' ORDER BY Host,User;")]
        result += [self.sql(path, "mysql", f"SHOW GRANTS FOR '{user}'@'localhost';") for user in protected]
        configs = [self.local / "config/accounts.json", *sorted((self.local / "config").glob("db-*.php"))]
        return self.stack_fingerprint(), [hashlib.sha256(p.read_bytes()).digest() for p in configs], result

    def exercise_failure(self):
        # Observe only the synthetic client, with a prefix entirely inside this run.
        prefix = self.root / "observe"
        opt = prefix / "opt"
        opt.mkdir(parents=True)
        for name in ("httpd", "php", "php@8.3", "php@8.5", "php@8.6", "phpmyadmin", "openssl@3"):
            (opt / name).symlink_to(BREW / "opt" / name)
        (prefix / "etc").symlink_to(BREW / "etc")
        real = BREW / "opt/mariadb@11.8"
        maria = opt / "mariadb@11.8"
        (maria / "bin").mkdir(parents=True)
        for item in real.iterdir():
            if item.name != "bin":
                (maria / item.name).symlink_to(item)
        for item in (real / "bin").iterdir():
            if item.name != "mariadb":
                (maria / "bin" / item.name).symlink_to(item)
        control = prefix / "mode"
        seen = prefix / "observed"
        wrapper = maria / "bin/mariadb"
        wrapper.write_text(f"""#!{sys.executable}
import os, subprocess, sys
from pathlib import Path
data = sys.stdin.buffer.read()
needle = {self.canary.encode()!r}
args = subprocess.check_output(['/bin/ps', '-p', str(os.getpid()) + ',' + str(os.getppid()), '-o', 'command='])
if any(needle in part for part in [args,data,*map(os.fsencode,sys.argv),*os.environb.values()]):
    Path({str(seen)!r}).write_text('leak')
    sys.exit(2)
mode = Path({str(control)!r}).read_text()
if mode == 'unresponsive' and data.startswith(b'SELECT @@datadir'):
    sys.stderr.write('ERROR 2002 (HY000): fixture unavailable\\n')
    sys.exit(1)
if b'CREATE OR REPLACE USER' in data:
    if not Path({str(seen)!r}).exists(): Path({str(seen)!r}).write_text('observed')
    if mode == 'fail grant':
        data = data.split(b'\\n',1)[0] + b'\\nGRANT INVALID_FIXTURE_PRIVILEGE;'
sys.exit(subprocess.run([{str(real/"bin/mariadb")!r},*sys.argv[1:]],input=data).returncode)
""")
        wrapper.chmod(0o700)
        write_prefix(self.local, prefix)
        try:
            control.write_text("normal")
            baseline = self.protect_snapshot()
            control.write_text("fail grant")
            self.set_password(self.wordpress, fail=("socket and grant schema privileges", "スキーマ権限の付与"))
            check(self.protect_snapshot() == baseline, "Failed setup modified protected accounts, site files or PIDs")
            check(not self.admin_status(self.wordpress)["connection"]["configured"], "Partial account was usable")
            check("set-password" in self.lws("db-admin", "open", fail=True), "Partial setup accepted open")
            control.write_text("unresponsive")
            for error in [self.lws("db-admin", "open", fail=True), self.set_password(self.wordpress, fail=True)]:
                check(any(text in error for text in ("could not be reached", "応答しない")), "Unresponsive error not distinguished")
            control.write_text("normal")
            self.set_password(self.wordpress)
            check(self.protect_snapshot() == baseline and seen.read_text() == "observed",
                  "Recovery changed protected state or leaked a credential")
            print("PASS interrupted provisioning, recovery, unresponsive instance, observed ps arguments, client environment and SQL stdin", flush=True)
        finally:
            write_prefix(self.local, BREW)

    def write_stopped_site_marker(self):
        credentials = [str(self.local / "run/mariadb.sock"), self.passwords[self.wordpress]]
        query = """
        mysqli_report(MYSQLI_REPORT_OFF);
        [$socket,$pass] = json_decode(stream_get_contents(STDIN), true);
        $db = mysqli_connect("localhost","_lws_db_admin",$pass,"lw_second",0,$socket);
        if (!$db || !mysqli_query($db,"CREATE TABLE lws_acceptance (n INT PRIMARY KEY)")
                 || !mysqli_query($db,"INSERT INTO lws_acceptance VALUES (1840)")) exit(1);
        """
        result = subprocess.run([BREW / "opt/php@8.3/bin/php", "-n", "-r", query], input=json.dumps(credentials),
                                capture_output=True, text=True, timeout=10, env=self.env)
        self.assert_clean((result.stdout + result.stderr).encode())
        check(result.returncode == 0, "The DB administrator could not update the stopped site's schema")

    def exercise_accounts(self):
        site = self.wordpress
        admin = self.admin_status(site)["connection"]["username"]
        sock = self.local / "run/mariadb.sock"
        def account_count():
            return self.sql(sock, "mysql", f"SELECT COUNT(*) FROM mysql.global_priv WHERE User='{admin}' AND Host='localhost'")
        check(account_count() == "0" and not self.admin_status(site)["connection"]["configured"], "Expected fresh account")
        check("set-password" in self.lws("db-admin", "open", fail=True), "Unset open lacked setup instructions")
        check(not (self.runtime / "www/config.inc.php").exists() and not list((self.runtime / "run").glob("*.pid")),
              "Unset target created a runtime")
        with closing(socket.socket()) as probe:
            check(probe.connect_ex(("127.0.0.1", self.admin_port)) != 0, "Unset target had a listener")
        registration = self.local / "state/.db-admin-directory.json"
        registration.unlink()
        data_inode = (self.local / "mariadb").stat().st_ino
        self.set_password(site)
        check(registration.is_file(), "Legacy running DB did not establish trust")
        self.lws("stop")
        self.lws("start", site)
        check((self.local / "mariadb").stat().st_ino == data_inode and
              self.sql(sock, "lw_wp", "SHOW TABLES LIKE 'wp_options'") == "wp_options",
              "Legacy DB restart lost the original data")
        print("PASS legacy running DB registered before administration and restarted with its data", flush=True)
        check(account_count() == "1", "Setup did not create the account")
        port = urlsplit(self.lws("db-admin", "open")).port
        old_password = self.passwords[site]
        old_cookies, _ = self.login(port, admin, old_password, "lw_wp", "wp_options")
        # Replace only the public socket name. An authenticated session must still
        # talk to its original listener and send no connection to this new vnode.
        moved = sock.with_name("original.sock")
        sock.rename(moved)
        try:
            with closing(socket.socket(socket.AF_UNIX)) as replacement:
                replacement.bind(str(sock))
                replacement.listen(1)
                page = request(port, "/index.php?" + urlencode({"route": "/database/structure", "db": "lw_wp"}),
                               cookies=old_cookies)
                check("wp_options" in follow(port, page, old_cookies)[1], "Original DB session lost its socket pin")
                check(not select.select([replacement], [], [], 0)[0], "Old session reached the replacement DB socket")
        finally:
            sock.unlink(missing_ok=True)
            moved.rename(sock)
        print("PASS authenticated session remained bound to original socket after listener replacement", flush=True)
        accounts = json.loads((self.local / "config/accounts.json").read_text())
        for name, password in [("lw_wp", accounts["sites"][site]), ("lw_admin", accounts["admin"]),
                               ("lw_monitor", accounts["monitor"]), ("root", old_password),
                               (pwd.getpwuid(os.getuid()).pw_name, old_password)]:
            self.reject_login(port, name, password)
        self.set_password(site)
        port = urlsplit(self.lws("db-admin", "open")).port
        self.reject_login(port, admin, old_password)
        check("pma_username" in follow(port, request(port, "/", cookies=old_cookies), old_cookies)[1],
              "Old session survived password change")
        self.login(port, admin, self.passwords[site], "lw_wp", "wp_options")
        self.scan_files()  # Include the live config and authenticated PHP sessions before cleanup.
        # Model an interrupted write to a child record in this synthetic instance.
        # Keep the independent receipt, native PID and socket so explicit release can verify ownership.
        child_record = self.runtime / "run/php-fpm.json"
        original_child = child_record.read_bytes()
        child_record.unlink()
        try:
            state = json.loads(self.lws("db-admin", "db-status", "--json"))
            check(state["state"] == "unverified" and not state["canStop"], "Partial Web evidence permitted DB stop")
            self.lws("db-admin", "stop")
        finally:
            if (self.runtime / "run/instance.json").exists() and not child_record.exists():
                child_record.write_bytes(original_child)
        check(not (self.runtime / "run/instance.json").exists(), "Explicit Web release retained its verified receipt")
        self.lws("db-admin", "open")
        print("PASS incomplete Web record refused DB stop and explicit release verified the recorded child", flush=True)
        self.sql(sock, "lw_wp", "CREATE DATABASE outside_fixture")
        forbidden = ["mysql", "sys", "performance_schema", "outside_fixture"]
        self.schema_access(site, ["lw_wp", "lw_second"], forbidden)
        registry = self.shared / "sites.json"
        registered = registry.read_bytes()
        connection = self.admin_status(site)["connection"]
        try:
            registry.write_text(json.dumps([row for row in json.loads(registered) if row["id"] != "second"]))
            self.schema_access(site, ["lw_wp", "lw_second"], forbidden, connection)
            self.observe_repeatedly(site, "running", web=True)
            self.schema_access(site, ["lw_wp", "lw_second"], forbidden, connection)
            self.lws("db-admin", "db-status", "--json")
            self.schema_access(site, ["lw_wp"], forbidden + ["lw_second"], connection)
            self.lws("db-admin", "open")
            self.schema_access(site, ["lw_wp"], forbidden + ["lw_second"])
        finally:
            registry.write_bytes(registered)
        self.lws("db-admin", "open")
        self.schema_access(site, ["lw_wp", "lw_second"], forbidden)
        print("PASS unset refusal, password rotation, cookie invalidation, schema reconciliation and account isolation", flush=True)

    def stack_fingerprint(self):
        def summarize(result):
            return {item["service"]: item.get("pid") for item in result["services"] if item.get("pid")}
        states = summarize(json.loads(self.lws("status", "--json")))
        configs = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                   for p in (self.local / "config").glob("*.conf")}
        return states, configs, (self.shared / "sites.json").read_bytes()

    def check_runtime(self, port, version, fpm, site, table):
        current = self.admin_status(site)
        selected = next(item for item in current["phpOptions"] if item["series"] == current["selectedPHP"])
        check(selected["compatibility"] == "verified" and selected["version"] == version, "Compatibility was not persisted")
        records = self.runtime / "run"
        master = json.loads((records / "php-fpm.json").read_text())["process"]
        executable = Path(master["executable"])
        check(executable == fpm and executable == Path(urlsplit(selected["fpm"]).path).resolve(), "Different FPM executable selected")
        self.check_live(master["pid"], executable)
        apache = json.loads((records / "apache.json").read_text())["process"]["pid"]
        listening = subprocess.run(["/usr/sbin/lsof", "-anP", "-p", str(apache), "-iTCP", "-sTCP:LISTEN"],
                                   check=True, capture_output=True, text=True).stdout
        check(f"TCP 127.0.0.1:{port} (LISTEN)" in listening and "TCP *:" not in listening, "Apache DB administration is not loopback-only")
        check(request(port, "/", host="unexpected.invalid")[0] == 421, "Unexpected Host was allowed")
        for route in ("/setup/", "/libraries/", "/vendor/", "/sql/", "/examples/", "/config.inc.php", "/.hidden"):
            check(request(port, route)[0] == 403, f"Protected path was not denied: {route}")
        account = current["connection"]["username"]
        cookies, page = self.login(port, account, self.passwords[site], "lw_" + site, table)
        warnings = sorted(set(re.findall(r"(?i)\b(?:warning|fatal error|deprecated|parse error)\b", page)))
        print(f"{site}\t{current['phpMyAdminVersion']}\t{executable}\t{version}\t200\t"
              f"login OK\t{table}\tpage={','.join(warnings) or 'none'}", flush=True)
        return cookies

    @staticmethod
    def check_live(pid, expected):
        lines = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "command="], check=True,
                               capture_output=True, text=True).stdout
        check("php-fpm" in lines or expected.name in lines, "FPM PID is not running")

    @staticmethod
    def report_php_log(path, *, offset=0, label):
        pattern = re.compile(r"(?i)\b(?:warning|fatal error|deprecated|parse error)\b")
        if not path.exists():
            print(f"  {label} {path.name}: no log", flush=True)
            return
        with path.open(errors="replace") as handle:
            handle.seek(offset if path.stat().st_size >= offset else 0)
            count = sum(1 for line in handle if pattern.search(line))
        print(f"  {label} {path.name}: {count} matching lines", flush=True)

    def matrix(self):
        for series in ("8.3", "8.5", "8.6"):
            self.lws("db-admin", "php", "--series", series)
            info = self.admin_status(self.wordpress)
            installation = next(row for row in info["phpOptions"] if row["series"] == series)
            fpm = Path(urlsplit(installation["fpm"]).path).resolve()
            probe = subprocess.run([fpm, "-n", "-v"], capture_output=True, text=True, check=True).stdout
            version = installation["version"]
            check(probe.startswith(f"PHP {version} ") and version.startswith(series + "."), "FPM series mismatch")
            logs = self.runtime / "logs"
            files = [logs / name for name in ("php.log", "php-fpm.log")]
            sizes = [path.stat().st_size if path.exists() else 0 for path in files]
            url = self.lws("db-admin", "open")
            port = urlsplit(url).port
            check(port == self.admin_port and urlsplit(url).hostname == "127.0.0.1", "Unexpected DB administration URL")
            self.check_runtime(port, version, fpm, self.wordpress, "wp_options")
            check(self.lws("db-admin", "open") == url, "Repeated open changed the URL")
            for path, offset in zip(files, sizes):
                self.report_php_log(path, offset=offset, label=f"PHP {series}")
        self.lws("db-admin", "stop")
        check(not self.admin_status(self.wordpress)["instanceRunning"], "DB administration did not stop")

    def preflight_failures(self, prefix):
        regular = self.stack_fingerprint()
        self.lws("db-admin", "php", "--series", "8.5")

        def reject(reason):
            self.lws("db-admin", "open", "--target", "stack", fail=True)
            status = self.admin_status(self.wordpress)
            check(status.get("blocked") == reason and not status["instanceRunning"], f"Expected {reason}")

        write_prefix(self.local, prefix)
        try:
            reject("distributionMissing")
            opt = prefix / "opt"
            package = opt / "phpmyadmin/share/phpmyadmin"
            package.mkdir(parents=True)
            (package / "index.php").write_text("<?php echo 'Synthetic non-login response';\n")
            (package / "RELEASE-DATE-99.1.0").touch()
            reject("requirementsUnavailable")
            manifest = package / "composer.json"
            manifest.write_text(json.dumps({"require": {"php": "^8.0"}}))
            reject("phpMissing")
            php = opt / "php@8.5"
            php.symlink_to((BREW / "opt/php@8.5").resolve(strict=True), target_is_directory=True)
            manifest.write_text(json.dumps({"require": {"php": "^8.0", "ext-lws-test-missing": "*"}}))
            reject("incompatible")
            manifest.write_text(json.dumps({"require": {"php": "^8.0"}}))
            self.lws("db-admin", "open", "--target", "stack", fail=("login page", "ログイン画面"))
            status = self.admin_status(self.wordpress)
            result = next(entry for entry in status["phpOptions"] if entry["series"] == "8.5")
            check(not status["instanceRunning"] and result["compatibility"] == "startupError" and result.get("lastError"),
                  "Login response failure was not recorded or cleaned up")
            check(not list((self.runtime / "run").glob("*.pid")), "A DB administration PID file remained")
        finally:
            write_prefix(self.local, BREW)
        check(self.stack_fingerprint() == regular,
              "A DB administration error affected site services")
        print("PASS missing distribution/PHP/requirements, incompatible PHP, login failure persistence and isolation", flush=True)

    def execute(self):
        # Check whether sandbox or network rules would prevent the tests before any service starts.
        site, health, self.admin_port = ports("127.0.0.1", 3)
        subprocess.run(["/bin/ps", "-p", str(os.getpid()), "-o", "pid="], check=True, capture_output=True)
        self.lws("init", "--shared-root", self.shared)
        self.lws("ports", "--site", site, "--health", health)
        (self.local / "config/db-admin.json").write_text(json.dumps({"port": self.admin_port, "results": []}))
        prefix = make_prefix(self.root)
        write_prefix(self.local, prefix)
        static = self.shared / "htdocs" / "static"
        static.mkdir()
        (static / "index.html").write_text("Synthetic static page")
        self.lws("site", "add", "--id", "static", "--path", "static", "--kind", "static")
        self.lws("start", "static")
        check("Synthetic static page" in request(site, "/static/")[1], "Static site needs optional DB admin software")
        self.lws("stop")
        write_prefix(self.local, BREW)
        body = self.shared / "htdocs" / self.wordpress
        body.mkdir()
        (body / "index.php").write_text("<?php echo 'Synthetic WordPress';\n")
        self.lws("site", "add", "--id", self.wordpress, "--path", self.wordpress, "--kind", "wordpress", "--php", "8.3", "--db")
        self.observe_while_locked()
        ready = self.admin_status(self.wordpress)
        check(ready["selectedPHP"] == "8.5" and ready["permissions"]["state"] == "stopped", "Unexpected initial choice or stopped DB state")
        self.lws("start", self.wordpress)
        self.sql(self.local / "run/mariadb.sock", "lw_wp", "CREATE TABLE wp_options (option_id INT PRIMARY KEY);")
        self.lws("site", "create", "--id", "second", "--kind", "php", "--php", "8.3", "--db")
        check("Synthetic WordPress" in request(site, "/wp/")[1], "Site page unavailable")
        self.exercise_accounts()
        self.exercise_failure()
        baseline = self.stack_fingerprint()
        self.matrix()
        check(self.stack_fingerprint() == baseline, "The regular stack changed when using DB administration")
        print("PASS DB administration PHP changes kept stack PIDs, Apache and FPM configurations, and site PHP", flush=True)
        self.preflight_failures(prefix)
        self.lws("save", self.wordpress)
        state = json.loads((self.local / "state" / (self.wordpress + ".json")).read_text())
        self.lws("stop")
        self.lws("restore", self.wordpress, "--generation", state["generation"])
        self.lws("start", self.wordpress)
        check(self.admin_status(self.wordpress)["connection"]["configured"], "Regular restore lost the account")
        port = urlsplit(self.lws("db-admin", "open")).port
        self.login(port, "_lws_db_admin", self.passwords[self.wordpress], "lw_wp", "wp_options")
        self.lws("db-admin", "stop")
        self.lws("stop")
        prefs = self.local / "config/db-admin.json"
        original = prefs.read_bytes()
        try:
            prefs.write_bytes(b"{")
            self.lws("db-admin", "status", fail=("format", "フォーマット", "形式", "JSON"))
            self.lws("start", self.wordpress)
            check("Synthetic WordPress" in request(site, "/wp/")[1], "Corrupt DB admin preferences blocked the site")
            self.lws("stop")
        finally:
            prefs.write_bytes(original)
        self.set_password(self.wordpress, fail=True)
        check(self.admin_status(self.wordpress)["blocked"] == "databaseStopped", "Stopped DB was not detected")
        trust = self.local / "state/.db-admin-directory.json"
        check(not self.observation_services(), "Expected the stack to be fully stopped")
        self.observe_repeatedly(self.wordpress, "stopped")
        saved = trust.read_bytes()
        trust.unlink()
        try:
            self.observe_repeatedly(self.wordpress, "unverified", reason=(
                "Start a site once to enable standalone database startup.",
                "一度サイトから起動すると、DB 単独の起動が使えるようになります。",
            ))
            self.lws("db-admin", "open", "--target", "stack", fail=True)
            check(not self.admin_status(self.wordpress)["instanceRunning"], "An unverified target launched the Web runtime")
            check(not (self.local / "run/mariadb.json").exists(), "An unverified target started MariaDB")
        finally:
            trust.write_bytes(saved)
            trust.chmod(0o600)
        self.lws("db-admin", "db-start")
        check(set(self.stack_fingerprint()[0]) == {"mariadb"} and not self.admin_status(self.wordpress)["instanceRunning"],
              "Explicit DB start launched other services")
        self.observe_repeatedly(self.wordpress, "running")
        self.lws("db-admin", "db-stop")
        self.lws("db-admin", "open", "--target", "stack")
        status = self.admin_status(self.wordpress)
        check(status["databaseRunning"] and status["instanceRunning"], "Verified open did not start DB and Web")
        check(set(self.stack_fingerprint()[0]) == {"mariadb"}, "Site services started with the managed DB")
        process = (self.local / "run/mariadb.json").read_bytes()
        self.lws("db-admin", "db-start")
        self.lws("db-admin", "db-start")
        self.lws("db-admin", "db-stop", fail=True)
        self.lws("restore", self.wordpress, "--generation", state["generation"], fail=("phpMyAdmin",))
        self.write_stopped_site_marker()
        self.lws("save", self.wordpress)
        self.lws("htdocs", "start")
        self.lws("db-admin", "stop")
        self.lws("stop")
        check((self.local / "run/mariadb.json").read_bytes() == process, "Ordinary stop replaced or stopped held MariaDB")
        self.lws("db-admin", "db-stop")
        check(not (self.local / "run/mariadb.json").exists(), "Explicit DB stop left MariaDB running")
        self.lws("save", "second")
        second = self.local / "state/second.json"
        generation = json.loads(second.read_bytes())["generation"]
        dump = self.shared / "db-dumps" / "second" / f"{generation}.sql.gz"
        with gzip.open(dump, "rb") as archived:
            check(b"(1840)" in archived.read(), "The stopped site's saved dump lacks the admin write")
        self.lws("save", "second")
        check(json.loads(second.read_bytes())["generation"] == generation, "Unchanged stopped site got a new generation")
        print("PASS stopped site admin write survived htdocs and DB stop, saved dump verified and generation reused", flush=True)
        if self.options.measure_observation:
            self.measure_observation_contention()
        self.scan_files()
        for start in range(0, len(self.cli_pids), 60):
            ids = ",".join(str(pid) for pid in self.cli_pids[start:start+60])
            predicate = 'subsystem == "org.localwebstack.app" AND processIdentifier IN {' + ids + '}'
            log = subprocess.run(["/usr/bin/log", "show", "--start", self.started_at, "--info", "--debug",
                                  "--predicate", predicate], capture_output=True, timeout=90)
            self.assert_clean(log.stdout + log.stderr)
            check(log.returncode == 0, "Could not inspect the synthetic CLI unified log")
        print("PASS regular restore retained credentials, stopped instance refused operations, no plaintext in files or CLI output", flush=True)

    def measure_observation_contention(self):
        from concurrent.futures import ThreadPoolExecutor
        def compare(label, destination, prepare, operation, verify):
            times = {False: [], True: []}
            counts = []
            busy_times = []
            for round_number in range(5):
                for observe in ((False, True) if round_number % 2 == 0 else (True, False)):
                    prepare()
                    started_poll = threading.Event()
                    finished = threading.Event()
                    def poll():
                        elapsed = []
                        while not finished.is_set():
                            started_poll.set()
                            began = time.monotonic()
                            result = json.loads(self.lws("db-admin", "db-status", "--target", destination, "--observe", "--json"))
                            elapsed.append((result.get("state") == "busy", time.monotonic() - began))
                            check("permissions" in result or result.get("state") == "busy", "Invalid observer response")
                            # Poll throughout the operation without busy-spawning CLI processes.
                            finished.wait(0.1)
                        return elapsed
                    with ThreadPoolExecutor(max_workers=1) as pool:
                        worker = pool.submit(poll) if observe else None
                        if worker:
                            check(started_poll.wait(2), "Observer did not start")
                        began = time.monotonic()
                        try:
                            operation()
                            times[observe].append(time.monotonic() - began)
                        finally:
                            finished.set()
                        if worker:
                            elapsed = worker.result()
                            check(elapsed, "Observation loop did not sample the operation")
                            counts.append(len(elapsed))
                            busy_times.extend(seconds for busy, seconds in elapsed if busy)
                    verify()
            for mode, values in times.items():
                print(f"TIMING {label} observe={mode} seconds={values} median={statistics.median(values):.3f}", flush=True)
            print(f"PASS {label} identical operation outcomes; concurrent sample counts {counts}; "
                  f"busy replies={len(busy_times)} max={max(busy_times, default=0):.3f}s", flush=True)

        state_file = self.local / "state" / (self.wordpress + ".json")
        self.lws("start", self.wordpress)
        self.lws("save", "--keep-running", self.wordpress)
        generation = json.loads(state_file.read_bytes())["generation"]
        def check_generation():
            check(json.loads(state_file.read_bytes())["generation"] == generation, "Unexpected generation after operation")
        compare("save", "stack", lambda: None, lambda: self.lws("save", "--keep-running", self.wordpress), check_generation)
        self.lws("stop")
        compare("restore", "stack", lambda: None,
                lambda: self.lws("restore", self.wordpress, "--generation", generation), check_generation)
    def cleanup(self):
        if not (self.local / "config/local.json").exists():
            return
        errors = []
        for action in [("db-admin", "stop"), ("stop",)]:
            try:
                self.lws(*action)
            except (RuntimeError, subprocess.SubprocessError) as error:
                errors.append(str(error))
        if (self.local / "state/.db-admin-hold.json").exists():
            self.lws("db-admin", "db-stop")
        check(not errors, "Cleanup failed: " + "; ".join(errors))


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--lan-address", type=ipaddress.IPv4Address, help="This Mac's own LAN IPv4")
    parser.add_argument("--measure-observation", action="store_true", help="Measure five paired operation timings")
    options = parser.parse_args()
    scratch = Path(tempfile.mkdtemp(prefix="ad-", dir=os.environ.get("LOCALWEB_SERVICE_TEST_DIR", "/private/tmp")))
    scenario = Scenario(options, scratch)
    try:
        scenario.execute()
    except Exception:
        for name in ("php.log", "php-fpm.log"):
            scenario.report_php_log(scenario.runtime / "logs" / name, label="failure before cleanup")
        raise
    finally:
        try:
            scenario.cleanup()
        except RuntimeError:
            print(f"Cleanup records retained at {scratch}", flush=True)
            raise
        shutil.rmtree(scratch)


if __name__ == "__main__":
    main()
