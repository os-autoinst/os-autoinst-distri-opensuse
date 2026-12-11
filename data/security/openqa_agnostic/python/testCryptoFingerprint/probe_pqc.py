#!/usr/bin/env python3
"""PQC default-negotiation probe.

Runs loopback handshakes between crypto stacks with *default* settings and
records the key-exchange group / KEX each pair ends up with. A pair counts
only when the handshake finished: both sides sent their Finished message
(TLS) or SSH2_MSG_NEWKEYS (SSH). Otherwise the row records no group, only
the one that was selected, and the output of both sides.

On a host it first moves itself into a private user+network namespace (only
`lo`, unreachable from outside), so servers that bind 0.0.0.0 (gnutls-serv)
are harmless. Inside a container pass --no-netns.

    python3 -I probe_pqc.py [-o pqc_matrix.json] [--md pqc_matrix.md] [--no-netns]
"""

import argparse
import fcntl
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
TIMEOUT = 15
sys.path.insert(0, HERE)  # -I drops the script directory from sys.path
from collect import fips_env, fips_mode, ok, read  # noqa: E402


# ---------------------------------------------------------------- isolation

def enter_private_netns():
    """unshare(USER|NET), map our uid onto itself, bring lo up. No exec in between,
    so we still hold CAP_NET_ADMIN in the new namespaces; children run as our uid."""
    uid, gid = os.getuid(), os.getgid()
    os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNET)
    with open("/proc/self/setgroups", "w") as f:
        f.write("deny")
    with open("/proc/self/uid_map", "w") as f:
        f.write(f"{uid} {uid} 1")
    with open("/proc/self/gid_map", "w") as f:
        f.write(f"{gid} {gid} 1")
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ifr = struct.pack("16sH22x", b"lo", 0)
    flags = struct.unpack("16sH22x", fcntl.ioctl(s, 0x8913, ifr))[1]  # SIOCGIFFLAGS
    fcntl.ioctl(s, 0x8914, struct.pack("16sH22x", b"lo", flags | 0x1))  # SIOCSIFFLAGS, IFF_UP
    s.close()
    ifaces = sorted(name for _, name in socket.if_nameindex())  # sysfs shows the mounter's netns
    if ifaces != ["lo"]:
        sys.exit(f"netns isolation failed, interfaces: {ifaces}")


# ---------------------------------------------------------------- helpers

def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def wait_port(port, timeout=TIMEOUT):
    end = time.time() + timeout
    while time.time() < end:
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.5).close()
            return True
        except OSError:
            time.sleep(0.1)
    return False


def wait_log(path, pattern, timeout=TIMEOUT):
    end = time.time() + timeout
    while time.time() < end:
        try:
            with open(path, errors="replace") as f:
                if re.search(pattern, f.read()):
                    return True
        except OSError:
            pass
        time.sleep(0.1)
    return False


class Server:
    """Background process with stdin kept open and output in a log file."""

    def __init__(self, cmd, tmp, name, env=None):
        self.log = os.path.join(tmp, f"{name}.log")
        self.fh = open(self.log, "w")
        self.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=self.fh, stderr=subprocess.STDOUT,
                                  env=env)

    def output(self):
        if not self.fh.closed:
            self.fh.flush()
        with open(self.log, errors="replace") as f:
            return f.read()

    def stop(self):
        if self.p.poll() is None:
            self.p.terminate()
            try:
                self.p.wait(5)
            except subprocess.TimeoutExpired:
                self.p.kill()
        self.fh.close()


def client(cmd, stdin_data="", env=None, timeout=TIMEOUT):
    try:
        p = subprocess.run(cmd, input=stdin_data, capture_output=True, text=True, timeout=timeout, env=env)
        # A negative status is a signal: a crashing client must not look like a refused handshake
        return p.stdout + p.stderr + (f"\n[client exit status {p.returncode}]" if p.returncode else "")
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"") + (e.stderr or b"")
        return (out.decode(errors="replace") if isinstance(out, bytes) else out) + "\n[client timeout]"
    except FileNotFoundError:
        return f"[missing {cmd[0]}]"


def have(*cmds):
    return all(shutil.which(c) or os.path.exists(c) for c in cmds)


def nss_tool(name):
    """openSUSE ships tstclnt/selfserv in /usr/lib64/nss, outside PATH."""
    for cand in (shutil.which(name), f"/usr/libexec/nss/{name}", f"/usr/lib64/nss/{name}", f"/usr/lib/nss/{name}"):
        if cand and os.path.exists(cand):
            return cand
    return None


# ---------------------------------------------------------------- parsers

# An OpenSSL whose trace has no name for a group prints UNKNOWN: name it by its code point
GROUP_CODES = {512: "MLKEM512", 513: "MLKEM768", 514: "MLKEM1024", 4587: "SecP256r1MLKEM768",
               4588: "X25519MLKEM768", 4589: "SecP384r1MLKEM1024",
               25497: "X25519Kyber768Draft00", 25498: "SecP256r1Kyber768Draft00"}
# "X25519MLKEM768 (4588)", "ecdh_x25519 (29)" and "secp256r1 (P-256) (23)"
GROUP_LINE = re.compile(r"^(\S+)(?: \([^)]*\))? \((\d+)\)$")


def group_name(name, code):
    if name == "UNKNOWN":
        return GROUP_CODES.get(int(code), f"UNKNOWN({code})")
    return name


def parse_openssl_trace(text):
    """Parse `openssl s_server|s_client -trace` output: client offers and server choice.

    The trace of one side shows the records that it received and sent. The
    handshake is complete when it shows a ServerHello (a HelloRetryRequest is
    one too) and the Finished message of both sides. Before TLS 1.3 the group
    is in the ServerKeyExchange message."""
    res = {"client_hellos": 0, "server_hellos": 0, "key_shares_offered": [], "supported_groups": [],
           "chosen": None, "tls12": False}
    section, ext, direction, finished = None, None, None, set()
    for line in text.splitlines():
        s = line.strip()
        if s.startswith("Received TLS Record"):
            direction = "in"
            continue
        if s.startswith("Sent TLS Record"):
            direction = "out"
            continue
        if s.startswith("ClientHello, Length"):
            section, ext = "ch", None
            res["client_hellos"] += 1
            if res["client_hellos"] > 1:  # after HelloRetryRequest: keep the retry's shares
                res["initial_key_shares"] = res["key_shares_offered"]
                res["key_shares_offered"] = []
            continue
        if s.startswith("ServerHello, Length"):
            section, ext = "sh", None
            res["server_hellos"] += 1
            continue
        if s.startswith("ServerKeyExchange, Length"):
            section, ext = "ske", None
            res["tls12"] = True
            continue
        if re.match(r"^(EncryptedExtensions|Certificate|Finished|NewSessionTicket|ServerHelloDone|ClientKeyExchange)", s):
            if s.startswith("Finished, Length"):
                finished.add(direction)
            section = None
            continue
        m = re.match(r"extension_type=(\w+)\(\d+\)", s)
        if m:
            ext = m.group(1)
            continue
        m = re.match(r"NamedGroup: (.+)$", s)
        g = GROUP_LINE.match(m.group(1)) if m else None
        if g and section == "ch" and ext == "key_share":
            res["key_shares_offered"].append(group_name(*g.groups()))
        elif g and section == "sh" and ext == "key_share":
            res["chosen"] = group_name(*g.groups())
        elif section == "ch" and ext == "supported_groups" and res["client_hellos"] == 1:
            g = GROUP_LINE.match(s)
            if g:
                res["supported_groups"].append(group_name(*g.groups()))
        elif section == "ske":
            m = re.match(r"named_curve: (.+)$", s)
            g = GROUP_LINE.match(m.group(1)) if m else None
            if g:
                res["chosen"] = group_name(*g.groups())
    res["hrr"] = res["client_hellos"] > 1
    res["completed"] = res["server_hellos"] > 0 and finished == {"in", "out"}
    return res


def parse_ssh_kex(text):
    """The key exchange of `sshd -d` or `ssh -v` output.

    Returns (found, kex, completed). found: there is a "kex: algorithm" line.
    kex: its last value, None for "(no match)" (no common algorithm).
    completed: both sides then sent SSH2_MSG_NEWKEYS."""
    lines = text.splitlines()
    at = [i for i, line in enumerate(lines) if "kex: algorithm: " in line]
    if not at:
        return False, None, False
    value = re.sub(r" \[preauth\]$", "", lines[at[-1]].split("kex: algorithm: ", 1)[1].strip())
    if value == "(no match)":
        return True, None, False
    rest = "\n".join(lines[at[-1]:])
    return True, value, "SSH2_MSG_NEWKEYS sent" in rest and "SSH2_MSG_NEWKEYS received" in rest


def parse_gnutls_cli(text):
    m = re.search(r"- Description: \(([^)]*)\)-\(([^)]*)\)", text)
    if m:
        return m.group(2)
    return None


# ---------------------------------------------------------------- probes

def trace_detail(t, keys=("key_shares_offered", "supported_groups", "hrr", "initial_key_shares", "tls12")):
    return {k: t[k] for k in keys if k in t and (t[k] or k == "hrr")}


def join_notes(*notes):
    return "; ".join(n for n in notes if n) or None


class Probe:
    def __init__(self, tmp):
        self.tmp = tmp
        self.results = []
        self.cert = os.path.join(tmp, "cert.pem")
        self.key = os.path.join(tmp, "key.pem")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-nodes", "-keyout", self.key, "-out", self.cert, "-subj", "/CN=localhost",
                        "-days", "1"], check=True, capture_output=True)
        self.hostkey = os.path.join(tmp, "ssh_hostkey")
        subprocess.run(["ssh-keygen", "-q", "-t", "ecdsa", "-b", "256", "-N", "", "-f", self.hostkey],
                       check=True)
        self.noconf = os.path.join(tmp, "empty.cnf")
        open(self.noconf, "w").close()

    def record(self, proto, client_name, server_name, observer, negotiated, note=None, detail=None,
               client_out="", server_out="", completed=True):
        """One row of the matrix. `negotiated` is None when the probe failed. A group or KEX
        that was selected without a finished handshake is not a result."""
        if negotiated is not None and not completed:
            note = f"the handshake did not finish after {negotiated} was selected" + (f"; {note}" if note else "")
            detail = dict(detail or {}, selected=negotiated)
            negotiated = None
        r = {"proto": proto, "client": client_name, "server": server_name, "observer": observer,
             "negotiated": negotiated, "pqc": is_pqc(negotiated)}
        if note:
            r["note"] = note
        if detail:
            r["detail"] = detail
        if negotiated is None:
            r["client_tail"] = client_out[-1500:]
            r["server_tail"] = server_out[-1500:]
        self.results.append(r)
        print(f"  {proto:4} {client_name:38} -> {server_name:32} {negotiated or 'FAILED'}", file=sys.stderr)

    # --- TLS: openssl s_server as observer for arbitrary clients
    def tls_vs_openssl_server(self, client_name, mkcmd, env=None, www=False, note=None):
        port = free_port()
        cmd = ["openssl", "s_server", "-accept", f"127.0.0.1:{port}", "-cert", self.cert, "-key", self.key,
               "-naccept", "1", "-trace"] + (["-www"] if www else [])
        srv = Server(cmd, self.tmp, f"s_server_{port}")
        try:
            if not wait_log(srv.log, r"ACCEPT"):
                return self.record("tls", client_name, "openssl s_server", "server", None,
                                   note="s_server did not start", server_out=srv.output())
            out = client(mkcmd(port), stdin_data="", env=env)
            time.sleep(0.3)
        finally:
            srv.stop()
        t = parse_openssl_trace(srv.output())
        self.record("tls", client_name, "openssl s_server", "s_server -trace", t["chosen"],
                    note=join_notes(note, "TLS 1.2" if t["tls12"] else None), detail=trace_detail(t),
                    client_out=out, server_out=srv.output(), completed=t["completed"])

    # --- TLS: openssl s_client as observer against arbitrary servers
    def tls_openssl_client_vs(self, server_name, port, srv, env=None, note=None):
        out = client(["openssl", "s_client", "-connect", f"127.0.0.1:{port}", "-trace"], stdin_data="", env=env)
        t = parse_openssl_trace(out)
        self.record("tls", "openssl s_client", server_name, "s_client -trace", t["chosen"],
                    note=join_notes(note, "TLS 1.2" if t["tls12"] else None),
                    detail=trace_detail(t, ("key_shares_offered", "hrr", "tls12")),
                    client_out=out, server_out=srv.output(), completed=t["completed"])

    def openssl_pair(self):
        self.tls_vs_openssl_server("openssl s_client",
                                   lambda p: ["openssl", "s_client", "-connect", f"127.0.0.1:{p}"])
        env = dict(os.environ, OPENSSL_CONF=self.noconf)
        self.tls_vs_openssl_server("openssl s_client [no system policy]",
                                   lambda p: ["openssl", "s_client", "-connect", f"127.0.0.1:{p}"],
                                   env=env, note="control: OPENSSL_CONF=empty, both ends' policy still differs")

    def curl_client(self):
        if not have("curl"):
            return self.record("tls", "curl", "openssl s_server", "-", None, note="curl not installed")
        self.tls_vs_openssl_server("curl (https)",
                                   lambda p: ["curl", "-sk", "--max-time", "5", f"https://127.0.0.1:{p}/"],
                                   www=True)

    def python_client(self):
        code = ("import ssl,socket,sys;c=ssl.create_default_context();c.check_hostname=False;"
                "c.verify_mode=ssl.CERT_NONE;s=c.wrap_socket(socket.create_connection(('127.0.0.1',"
                "int(sys.argv[1]))));print(s.version());s.close()")
        self.tls_vs_openssl_server("python3 ssl (default context)",
                                   lambda p: [sys.executable, "-I", "-c", code, str(p)])

    def gnutls(self):
        if not have("gnutls-cli", "gnutls-serv"):
            return self.record("tls", "gnutls-cli", "gnutls-serv", "-", None, note="gnutls tools not installed")
        def cli(p, extra=()):
            return ["gnutls-cli", "--insecure", "-p", str(p), *extra, "127.0.0.1"]
        port = free_port()
        srv = Server(["gnutls-serv", "--x509certfile", self.cert, "--x509keyfile", self.key, "-p", str(port)],
                     self.tmp, f"gnutls_serv_{port}")
        try:
            if not wait_port(port):
                self.record("tls", "gnutls-cli", "gnutls-serv", "-", None, note="gnutls-serv did not start",
                            server_out=srv.output())
            else:
                out = client(cli(port))
                self.record("tls", "gnutls-cli", "gnutls-serv", "gnutls-cli", parse_gnutls_cli(out),
                            client_out=out, server_out=srv.output())
                out = client(cli(port, ("--priority", "NORMAL")))
                self.record("tls", "gnutls-cli [--priority NORMAL]", "gnutls-serv", "gnutls-cli",
                            parse_gnutls_cli(out), note="apps that hard-code NORMAL instead of @SYSTEM",
                            client_out=out, server_out=srv.output())
                self.tls_openssl_client_vs("gnutls-serv", port, srv)
        finally:
            srv.stop()
        self.tls_vs_openssl_server("gnutls-cli", lambda p: cli(p))

    def nss(self):
        tstclnt, selfserv = nss_tool("tstclnt"), nss_tool("selfserv")
        if not (selfserv or tstclnt) or not have("certutil"):
            return self.record("tls", "openssl s_client", "nss selfserv", "-", None,
                               note="mozilla-nss-tools not installed")
        # The key is created inside the NSS database: a PKCS#12 import needs a
        # PKCS12KDF MAC, which OpenSSL refuses in FIPS mode. A database in FIPS
        # mode also needs a password with several character classes.
        db = f"sql:{os.path.join(self.tmp, 'nssdb')}"
        os.makedirs(db[4:], exist_ok=True)
        password = "Probe-Pqc-2026"
        pwfile = os.path.join(self.tmp, "nss_pw")
        noise = os.path.join(self.tmp, "nss_noise")
        with open(pwfile, "w") as f:
            f.write(password + "\n")
        with open(noise, "wb") as f:
            f.write(os.urandom(64))
        for cmd in (["certutil", "-N", "-d", db, "-f", pwfile],
                    ["certutil", "-S", "-d", db, "-f", pwfile, "-z", noise, "-n", "srv", "-s", "CN=localhost",
                     "-x", "-t", "CT,,", "-k", "ec", "-q", "nistp256", "-v", "12"]):
            p = subprocess.run(cmd, capture_output=True, text=True)
            if p.returncode != 0:
                return self.record("tls", "openssl s_client", "nss selfserv", "-", None,
                                   note=f"NSS database setup failed: {' '.join(cmd[:2])}",
                                   client_out=p.stdout + p.stderr)
        if tstclnt:
            self.tls_vs_openssl_server("nss tstclnt",
                                       lambda p: [tstclnt, "-h", "127.0.0.1", "-p", str(p), "-d", db,
                                                  "-w", password, "-o", "-Q"])
        else:
            self.record("tls", "nss tstclnt", "openssl s_server", "-", None,
                        note="tstclnt not shipped by mozilla-nss-tools: NSS client side unmeasured")
        if selfserv:
            port = free_port()
            srv = Server([selfserv, "-p", str(port), "-d", db, "-n", "srv", "-w", password, "-i",
                          os.path.join(self.tmp, "selfserv.pid")], self.tmp, f"selfserv_{port}")
            try:
                if wait_port(port):
                    self.tls_openssl_client_vs("nss selfserv", port, srv)
                else:
                    self.record("tls", "openssl s_client", "nss selfserv", "-", None, note="selfserv did not start",
                                server_out=srv.output())
            finally:
                srv.stop()

    def stunnel(self):
        if not have("stunnel"):
            return self.record("tls", "stunnel (client mode)", "openssl s_server", "-", None,
                               note="stunnel not installed")
        # server mode: TLS on port, forwards to a dead backend (handshake happens first)
        port, back = free_port(), free_port()
        cfg = os.path.join(self.tmp, "stunnel_srv.conf")
        with open(cfg, "w") as f:
            f.write(f"foreground = yes\npid =\n[s]\naccept = 127.0.0.1:{port}\nconnect = 127.0.0.1:{back}\n"
                    f"cert = {self.cert}\nkey = {self.key}\n")
        srv = Server(["stunnel", cfg], self.tmp, f"stunnel_srv_{port}")
        try:
            if wait_port(port):
                self.tls_openssl_client_vs("stunnel (server mode)", port, srv)
            else:
                self.record("tls", "openssl s_client", "stunnel (server mode)", "-", None,
                            note="stunnel did not start", server_out=srv.output())
        finally:
            srv.stop()

        # client mode: plain local port -> stunnel -> TLS to s_server observer
        def mk(p):
            lport = free_port()
            ccfg = os.path.join(self.tmp, f"stunnel_cli_{p}.conf")
            with open(ccfg, "w") as f:
                f.write(f"foreground = yes\npid =\n[c]\nclient = yes\naccept = 127.0.0.1:{lport}\n"
                        f"connect = 127.0.0.1:{p}\n")
            script = (f"stunnel {ccfg} & S=$!; for i in $(seq 50); do (echo > /dev/tcp/127.0.0.1/{lport}) "
                      f"2>/dev/null && break; sleep 0.1; done; sleep 1; kill $S")
            return ["bash", "-c", script]
        self.tls_vs_openssl_server("stunnel (client mode)", mk)

    def go(self):
        if not have("go"):
            return self.record("tls", "go crypto/tls", "go crypto/tls", "-", None, note="go not installed")
        src = os.path.join(HERE, "gotls.go")
        exe = os.path.join(self.tmp, "gotls")
        env = dict(os.environ, GOTOOLCHAIN="local", GOPROXY="off", GOFLAGS="-mod=mod",
                   GOCACHE=os.path.join(self.tmp, "gocache"), HOME=self.tmp)
        b = subprocess.run(["go", "build", "-o", exe, src], capture_output=True, text=True, env=env)
        if b.returncode != 0:
            return self.record("tls", "go crypto/tls", "go crypto/tls", "-", None, note="go build failed",
                               client_out=b.stdout + b.stderr)
        ver = subprocess.run(["go", "version"], capture_output=True, text=True, env=env).stdout.strip()
        out = client([exe, "pair", self.cert, self.key])
        m = re.search(r"curve=(\S+)", out)
        self.record("tls", "go crypto/tls", "go crypto/tls", "go ConnectionState", m.group(1) if m else None,
                    note=ver, client_out=out)
        self.tls_vs_openssl_server("go crypto/tls", lambda p: [exe, "client", f"127.0.0.1:{p}"], note=ver)

    # --- SSH: sshd -d as observer for arbitrary clients
    def ssh(self):
        sshd = shutil.which("sshd") or "/usr/sbin/sshd"
        if not have("ssh", sshd):
            return self.record("ssh", "ssh", "sshd", "-", None, note="openssh not installed")
        sys_cfg = next((c for c in ("/etc/ssh/ssh_config", "/usr/etc/ssh/ssh_config") if os.path.exists(c)), None)
        # -F keeps ~/.ssh/config out. Without a system config there is no policy
        # include to test, and the pair behaves like the -F none control
        sys_cfg_args = ["-F", sys_cfg] if sys_cfg else ["-F", "none"]
        ssh_base = ["ssh", "-v", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
                    "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=5"]
        clients = [
            ("openssh ssh", lambda p: ssh_base + sys_cfg_args + ["-p", str(p), "127.0.0.1", "true"], None),
            ("openssh ssh [-F none: upstream defaults]",
             lambda p: ssh_base + ["-F", "none", "-p", str(p), "127.0.0.1", "true"],
             "control: no client config, so no crypto-policies include"),
        ]
        if have("curl") and "sftp" in subprocess.run(["curl", "-V"], capture_output=True, text=True).stdout:
            clients.append(("curl sftp (libssh)",
                            lambda p: ["curl", "-sSkv", "--max-time", "5", f"sftp://nobody@127.0.0.1:{p}/"], None))
        if sshd_vendor_config_readable():
            cfg_args, src = [], "system sshd_config"
        else:
            cfg = os.path.join(self.tmp, "sshd_policy_only.conf")
            with open(cfg, "w") as f:
                f.write("Include /etc/crypto-policies/back-ends/opensshserver.config\n")
            cfg_args, src = ["-f", cfg], "policy back-end only (unprivileged, vendor config unreadable)"
        noauth = []
        for opt in ("PubkeyAuthentication", "PasswordAuthentication", "KbdInteractiveAuthentication",
                    "GSSAPIAuthentication", "HostbasedAuthentication"):
            noauth += ["-o", f"{opt}=no"]
        for name, mk, note in clients:
            port = free_port()
            srv = Server([sshd, "-d", "-e", "-p", str(port), "-o", "ListenAddress=127.0.0.1", "-o", "PidFile=none",
                          "-h", self.hostkey] + noauth + cfg_args, self.tmp, f"sshd_{port}")
            try:
                if not wait_log(srv.log, rf"Server listening on 127\.0\.0\.1 port {port}"):
                    self.record("ssh", name, "sshd", "-", None, note=f"sshd did not start ({src})",
                                server_out=srv.output())
                    continue
                out = client(mk(port))
                time.sleep(0.3)
            finally:
                srv.stop()
            found, kex, completed = parse_ssh_kex(srv.output())
            if not found:  # the client log may show a negotiation that sshd did not log
                found, kex, completed = parse_ssh_kex(out)
            note = join_notes(note, f"sshd config: {src}",
                              "sshd and ssh have no common key exchange: (no match)" if found and kex is None else None)
            self.record("ssh", name, "sshd", "sshd -d", kex, note=note, client_out=out, server_out=srv.output(),
                        completed=completed)


def sshd_vendor_config_readable():
    """Whether sshd can read the vendor config and its drop-ins. Unprivileged it
    cannot on SLE 16 and Tumbleweed, where they are 0600/0640."""
    vendor = next((c for c in ("/etc/ssh/sshd_config", "/usr/etc/ssh/sshd_config") if os.path.exists(c)), None)
    if vendor is None or not os.access(vendor, os.R_OK):
        return False
    if os.geteuid() == 0:
        return True
    dropins = "/usr/etc/ssh/sshd_config.d"
    return not os.path.isdir(dropins) or all(os.access(os.path.join(dropins, x), os.R_OK)
                                             for x in os.listdir(dropins))


PQC_RE = re.compile(r"mlkem|ml-kem|kyber|sntrup|frodo|hqc|bike", re.I)


def is_pqc(name):
    return bool(name and PQC_RE.search(name))


def markdown(results, meta):
    lines = [f"# PQC default negotiation: {meta}", "",
             "| proto | client | server | negotiated | PQC | note |", "|---|---|---|---|---|---|"]
    for r in results:
        pqc = "yes" if r["pqc"] else ("**no**" if r["negotiated"] else "n/a")
        lines.append(f"| {r['proto']} | {r['client']} | {r['server']} | `{r['negotiated']}` | {pqc} | "
                     f"{r.get('note', '')} |")
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--output", default="pqc_matrix.json")
    ap.add_argument("--md", default=None)
    ap.add_argument("--no-netns", action="store_true", help="skip namespace isolation (containers)")
    args = ap.parse_args()
    osr = {}
    with open("/etc/os-release") as f:
        for line in f:
            if "=" in line:
                k, v = line.rstrip().split("=", 1)
                osr[k] = v.strip('"')
    enabled = read("/proc/sys/crypto/fips_enabled")
    fips = enabled.strip() if ok(enabled) else "n/a"
    policy = (subprocess.run(["update-crypto-policies", "--show"], capture_output=True, text=True).stdout.strip()
              if shutil.which("update-crypto-policies") else "n/a (crypto-policies-scripts missing)")
    curl_v = subprocess.run(["curl", "-V"], capture_output=True, text=True).stdout if have("curl") else ""
    meta = {"os": osr.get("PRETTY_NAME"), "version": osr.get("VERSION_ID"), "mode": fips_mode(), "fips_enabled": fips,
            "policy": policy, "euid": os.geteuid(), "netns": not args.no_netns,
            "curl": curl_v.splitlines()[0] if curl_v else None,
            "curl_protocols": next((ln for ln in curl_v.splitlines() if ln.startswith("Protocols:")), None)}
    with tempfile.TemporaryDirectory(prefix="pqcprobe.") as tmp:
        pr = Probe(tmp)
        # SSH runs before isolation: inside the user namespace root is unmapped, root-owned
        # ssh configs look like nobody's and ssh rejects them. sshd binds 127.0.0.1 only and
        # has every auth method disabled, so nothing can log in.
        steps = [pr.ssh, "netns", pr.openssl_pair, pr.curl_client, pr.python_client, pr.gnutls, pr.nss,
                 pr.stunnel, pr.go]
        for step in steps:
            if step == "netns":
                if not args.no_netns:
                    enter_private_netns()
                continue
            try:
                step()
            except Exception as e:  # one broken probe must not hide the others
                pr.record("?", step.__name__, "?", "-", None, note=f"probe error: {e!r}")
        doc = {"meta": meta, "results": pr.results}
    env = fips_env()
    meta["fips_env"] = env
    with open(args.output, "w") as f:
        json.dump(doc, f, indent=1)
        f.write("\n")
    fips_txt = f"mode={meta['mode']}, fips_enabled={fips}" + (f", FIPS env: {' '.join(env)}" if env else "")
    label = f"{meta['os']} {meta['version'] or ''} ({fips_txt}, policy={policy})"
    if args.md:
        with open(args.md, "w") as f:
            f.write(markdown(pr.results, label))
    print(f"wrote {args.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
