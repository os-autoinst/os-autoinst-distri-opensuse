#!/usr/bin/env python3
"""Crypto fingerprint collector (schema v1).

Writes a sorted, diff-friendly JSON describing the crypto surface of the
running system: OpenSSL algorithms per provider, OpenSSH and GnuTLS
algorithm lists and effective defaults, /proc/crypto, the algorithms the
kernel disabled for FIPS, crypto-policies back-ends, and the declared TLS
group defaults of Postfix and stunnel. See README.md for the schema.

Stdlib only. A missing tool is recorded as {"missing": ...}; a collector
that fails is recorded as {"error": ...}, and the others still run.

    python3 -I collect.py [-o fingerprint.json]
    python3 -I collect.py --print-mode
"""

import argparse
import glob
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile

SCHEMA = 1
# meta.packages lists every installed package built from these source packages.
# Library package names carry the soname (libgnutls30, libssh4); source names don't
SOURCE_PACKAGES = {
    "crypto-policies", "curl", "gnutls", "go", "gpg2", "kernel-default", "leancrypto",
    "libgcrypt", "liboqs", "libssh", "mozilla-nss", "openssh", "openssl-3", "oqs-provider",
    "postfix", "strongswan", "stunnel",
}
OPENSSL_CATEGORIES = [
    "digest", "cipher", "kdf", "mac", "public-key", "kem", "signature", "key-exchange",
    "asymcipher",
]
# The variables that turn on the FIPS mode of one library, and which values do it
# (checked with each library on Tumbleweed, Leap 16.0 and SLE 15 SP7). OpenSSL and
# libgcrypt only test that the variable is set: OPENSSL_FORCE_FIPS_MODE=0 turns FIPS on.
# GnuTLS reads the first character: 1 is strict, 3 is lax, 4 only logs, and 2 runs the
# self-tests without FIPS mode. NSS accepts 1, y, yes, true, on and fips, in any case
FIPS_ENV_RULES = {
    "OPENSSL_FORCE_FIPS_MODE": lambda value: True,
    "GNUTLS_FORCE_FIPS_MODE": lambda value: value[:1] in ("1", "3", "4"),
    "LIBGCRYPT_FORCE_FIPS_MODE": lambda value: True,
    "NSS_FIPS": lambda value: value[:1] in ("1", "y", "Y") or value.lower() in ("fips", "true", "on"),
}
FIPS_ENV_VARS = list(FIPS_ENV_RULES)


def tool(name, sbin_dirs=("/usr/sbin", "/sbin")):
    """The path of a program, or None. A normal user has no sbin directory in PATH."""
    return shutil.which(name) or next((p for p in (os.path.join(d, name) for d in sbin_dirs)
                                       if os.access(p, os.X_OK)), None)


def run(cmd, timeout=30, merge_stderr=False):
    """Run cmd and return its stdout (with merge_stderr: stdout and stderr), or a
    dict that says why it could not run: missing, timeout, or rc with the
    start and the end of the error output."""
    exe = cmd[0] if os.path.isabs(cmd[0]) and os.path.exists(cmd[0]) else tool(cmd[0])
    if exe is None:
        return {"missing": cmd[0]}
    try:
        p = subprocess.run([exe] + cmd[1:], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT if merge_stderr else subprocess.PIPE,
                           text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"timeout": " ".join(cmd)}
    if p.returncode != 0:
        err = (p.stdout if merge_stderr else p.stderr).strip()
        if len(err) > 800:
            err = err[:400] + " ... " + err[-400:]
        return {"rc": p.returncode, "cmd": " ".join(cmd), "stderr": err}
    return p.stdout


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError as e:
        return {"error": f"{path}: {e.strerror}"}


def ok(x):
    return isinstance(x, str)


def fips_env(environ=None):
    """The FIPS variables of the environment that turn on the FIPS mode of their library."""
    environ = os.environ if environ is None else environ
    return [v for v, turns_on in FIPS_ENV_RULES.items() if v in environ and turns_on(environ[v])]


def fips_mode(environ=None):
    """The FIPS mode of the running system: kernel, env or off. This is the one
    definition: the pytest suite and probe_pqc.py import it, and the openQA module
    runs collect.py --print-mode."""
    enabled = read("/proc/sys/crypto/fips_enabled")
    if ok(enabled) and enabled.strip() == "1":
        return "kernel"
    return "env" if fips_env(environ) else "off"


# ---------------------------------------------------------------- meta

GNUTLS_FIPS = re.compile(r"library is (NOT )?in FIPS140-\d mode")
# Python in a child process: libgcrypt in FIPS mode runs self-tests at start, and the
# library calls abort() when one fails. GCRYCTL_FIPS_MODE_P (55) returns an error
# code as the true value
LIBGCRYPT_FIPS = """
import ctypes
try:
    lib = ctypes.CDLL("libgcrypt.so.20")
except OSError:
    print("missing")
else:
    lib.gcry_check_version.restype = ctypes.c_char_p
    lib.gcry_check_version(None)
    lib.gcry_control.restype = ctypes.c_uint
    print("fips" if lib.gcry_control(55, 0) else "off")
"""


def message(res):
    """The text of a command that tells its answer with the exit status too, or None."""
    if ok(res):
        return res
    return res.get("stderr") if isinstance(res, dict) and "rc" in res else None


def openssl_in_fips():
    # No tool of OpenSSL 3 says whether the default properties are fips=yes. With them
    # the FIPS provider is the one that answers, and it has no MD5
    res = run(["openssl", "dgst", "-md5", os.devnull], merge_stderr=True)
    if ok(res):
        return False
    return True if "unsupported" in (message(res) or "") else res


def gnutls_in_fips():
    res = run(["gnutls-cli", "--fips140-mode"], merge_stderr=True)  # it exits 1 when FIPS is off
    m = GNUTLS_FIPS.search(message(res) or "")
    return (not m.group(1)) if m else (res if not ok(res) else {"error": f"unexpected output: {res[:100]}"})


def libgcrypt_in_fips():
    res = run([sys.executable, "-I", "-c", LIBGCRYPT_FIPS])
    answer = res.strip() if ok(res) else None
    if answer == "missing":
        return {"missing": "libgcrypt.so.20"}
    if answer in ("fips", "off"):
        return answer == "fips"
    return res if not ok(res) else {"error": f"unexpected output: {res[:100]}"}


def nss_in_fips():
    if tool("certutil") is None or tool("modutil") is None:
        return {"missing": "modutil"}
    with tempfile.TemporaryDirectory() as tmp:
        db = f"sql:{tmp}"
        res = run(["certutil", "-N", "-d", db, "--empty-password"], merge_stderr=True)
        if not ok(res):
            return res
        res = run(["modutil", "-dbdir", db, "-chkfips", "true"], merge_stderr=True)  # exits 11 when FIPS is off
    text = message(res) or ""
    for answer, state in (("FIPS mode enabled", True), ("FIPS mode disabled", False)):
        if answer in text:
            return state
    return res if not ok(res) else {"error": f"unexpected output: {res[:100]}"}


def collect_fips_libraries():
    """Ask each library whether it is in FIPS mode: true, false, or why it could not say.
    The kernel flag, the environment and the crypto policy decide the mode, and a library
    can ignore all of them."""
    return {"openssl": openssl_in_fips(), "gnutls": gnutls_in_fips(), "libgcrypt": libgcrypt_in_fips(),
            "nss": nss_in_fips()}


def collect_meta():
    osr = read("/etc/os-release")
    os_release = {}
    if ok(osr):
        for line in osr.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                os_release[k] = v.strip('"')
    fips_enabled = read("/proc/sys/crypto/fips_enabled")
    fips_enabled = fips_enabled.strip() if ok(fips_enabled) else None
    cmdline = read("/proc/cmdline")
    env = {v: os.environ[v] for v in FIPS_ENV_VARS if v in os.environ}
    rpm = run(["rpm", "-qa", "--qf", "%{NAME} %{VERSION}-%{RELEASE} %{SOURCERPM}\\n"], timeout=120)
    packages = rpm
    if ok(rpm):
        versions = {}
        for line in rpm.splitlines():
            parts = line.split()
            # <source>-<version>-<release>.src.rpm (kernels: .nosrc.rpm); gpg-pubkey has (none)
            if len(parts) == 3 and parts[2].rsplit("-", 2)[0] in SOURCE_PACKAGES:
                versions.setdefault(parts[0], []).append(parts[1])
        # Several versions are installed side by side for the kernel
        packages = {name: " ".join(sorted(v)) for name, v in versions.items()}
    return {
        "schema": SCHEMA,
        "os": {k: os_release.get(k) for k in ("ID", "VERSION_ID", "PRETTY_NAME")},
        "kernel": platform.release(),
        "arch": platform.machine(),
        "fips": {
            "mode": fips_mode(),
            "kernel_fips_enabled": fips_enabled,
            "cmdline_fips": bool(ok(cmdline) and re.search(r"\bfips=1\b", cmdline)),
            "env": env,
            "libraries": collect_fips_libraries(),
        },
        "packages": packages,
    }


# ---------------------------------------------------------------- openssl

ALG_LINE = re.compile(r"^\s*(?:IDs:\s*)?(?:\{\s*(?P<set>[^}]*)\}|(?P<one>\S+))\s*@\s*(?P<prov>\S+)(?P<rest>.*)$")
OID = re.compile(r"^[0-9]+(\.[0-9]+)+$")
PROVIDER_LINE = re.compile(r"^  (\S+)\s*$")
PROVIDER_PROPERTY = re.compile(r"^    (name|status):\s*(.*?)\s*$")


def alg_name(aliases):
    names = [a.strip() for a in aliases.split(",") if a.strip() and not OID.match(a.strip())]
    return "/".join(sorted(set(names))) if names else aliases.strip()


def parse_providers(text):
    """Return the name and status of each provider in "openssl list -providers".

    A provider name has an indent of two spaces, its properties have an
    indent of four spaces. Keep only name and status, and keep the first
    value: with -verbose, OpenSSL also shows the parameter types at six
    spaces, with the same keys. A line with less indent ends the provider."""
    providers, cur = {}, None
    for line in text.splitlines():
        m = PROVIDER_LINE.match(line)
        if m:
            cur = providers.setdefault(m.group(1), {})
        elif not line.startswith("    "):
            cur = None
        elif cur is not None and (m := PROVIDER_PROPERTY.match(line)):
            cur.setdefault(m.group(1), m.group(2))
    return providers


def colon_list(res, what):
    """The items of a colon separated list from openssl. An empty list is an error."""
    if not ok(res):
        return res
    items = [x for x in res.strip().split(":") if x]
    return items or {"error": f"no {what} in the output"}


def collect_openssl():
    if tool("openssl") is None:
        return {"missing": "openssl"}
    ver = run(["openssl", "version"])
    out = {"version": ver.strip() if ok(ver) else ver}
    # No -verbose: it adds only the build info and the parameter types
    prov = run(["openssl", "list", "-providers"])
    if ok(prov):
        prov = parse_providers(prov) or {"error": "no provider in the output of openssl list -providers"}
    out["providers"] = prov
    # algorithms: what is available from any provider, which is what the diff
    # looks at. In FIPS mode the default provider stays loaded, but it lists only
    # what the default properties (fips=yes) can fetch: the same algorithms as the
    # fips provider. A per-provider view would show them twice.
    algs, by_prov = {}, {}
    for cat in OPENSSL_CATEGORIES:
        res = run(["openssl", "list", f"-{cat}-algorithms"])
        if not ok(res):
            algs[cat] = by_prov[cat] = res
            continue
        per_prov = {}
        for line in res.splitlines():
            m = ALG_LINE.match(line)
            if not m:
                continue
            name = alg_name(m.group("set") or m.group("one"))
            per_prov.setdefault(m.group("prov"), set()).add(name)
        algs[cat] = sorted(set().union(*per_prov.values())) if per_prov else []
        by_prov[cat] = {p: sorted(v) for p, v in sorted(per_prov.items())}
    out["algorithms"] = algs
    out["algorithms_by_provider"] = by_prov
    sigalgs = colon_list(run(["openssl", "list", "-tls-signature-algorithms"]), "signature algorithms")
    # FIPS mode lists some algorithms twice
    out["tls_signature_algorithms"] = sorted(set(sigalgs)) if isinstance(sigalgs, list) else sigalgs
    for flag, key in (("-tls1_3", "tls13_groups"), ("-tls1_2", "tls12_groups")):
        out[key] = colon_list(run(["openssl", "list", "-tls-groups", flag]), "groups")  # OpenSSL order
    # The TLS cipher suites that the crypto policy and the FIPS mode leave, in the order of
    # preference. -s lists only the ones that the library supports with this configuration
    out["ciphers"] = {key: colon_list(run(["openssl", "ciphers", "-s", flag]), "cipher suites")
                      for flag, key in (("-tls1_3", "tls13"), ("-tls1_2", "tls12"))}
    return out


# ---------------------------------------------------------------- openssh

def sshd_test_config(tmp):
    """sshd -T as non-root cannot read the 0600/0640 vendor config on TW/SLE 16:
    fall back to the (world-readable) crypto-policies back-end only."""
    hostkey = os.path.join(tmp, "hostkey")
    res = run(["ssh-keygen", "-q", "-t", "ecdsa", "-b", "256", "-N", "", "-f", hostkey])
    if not ok(res):
        return None, res
    if os.geteuid() == 0:
        return ["-h", hostkey], "system"
    cfg = os.path.join(tmp, "sshd_config")
    with open(cfg, "w", encoding="utf-8") as f:
        f.write("Include /etc/crypto-policies/back-ends/opensshserver.config\n")
    return ["-f", cfg, "-h", hostkey], "policy-backend-only (unprivileged)"


CLIENT_KEYS = ("kexalgorithms", "ciphers", "macs", "hostkeyalgorithms", "pubkeyacceptedalgorithms",
               "casignaturealgorithms")
SERVER_KEYS = ("kexalgorithms", "ciphers", "macs", "hostkeyalgorithms", "pubkeyacceptedalgorithms")


def parse_ssh_effective(text, keys):
    """The algorithm lists of "ssh -G" or "sshd -T", in preference order."""
    found = {}
    for line in text.splitlines():
        k, _, v = line.partition(" ")
        if k.lower() in keys:
            found[k.lower()] = [x for x in v.split(",") if x]
    return found or {"error": "no algorithm lists in the output"}


def collect_ssh():
    if tool("ssh") is None:
        return {"missing": "ssh"}
    ver = run(["ssh", "-V"], merge_stderr=True)  # ssh -V prints to stderr
    out = {"version": ver.strip() if ok(ver) else ver}
    q = {}
    for what in ("kex", "cipher", "mac", "key", "sig"):
        res = run(["ssh", "-Q", what])
        q[what] = sorted(res.split()) if ok(res) else res
    out["supported"] = q
    # -F keeps ~/.ssh/config out; SUSE moved the vendor file to /usr/etc
    sys_cfg = next((c for c in ("/etc/ssh/ssh_config", "/usr/etc/ssh/ssh_config") if os.path.exists(c)), None)
    g = run(["ssh", "-G", "-F", sys_cfg, "127.0.0.1"]) if sys_cfg else {"missing": "ssh_config"}
    out["client_effective"] = parse_ssh_effective(g, CLIENT_KEYS) if ok(g) else g
    sshd = tool("sshd")
    if sshd:
        with tempfile.TemporaryDirectory() as tmp:
            extra, source = sshd_test_config(tmp)
            if extra is None:
                out["server_effective"] = source  # why ssh-keygen failed
                return out
            out["server_config_source"] = source
            t = run([sshd, "-T", "-o", "PidFile=none"] + extra)
            out["server_effective"] = parse_ssh_effective(t, SERVER_KEYS) if ok(t) else t
    else:
        out["server_effective"] = {"missing": "sshd"}
    return out


# ---------------------------------------------------------------- gnutls

GNUTLS_SECTIONS = ("Protocols", "Ciphers", "MACs", "Key Exchange Algorithms", "Groups", "PK-signatures",
                   "Public Key Systems", "Compression", "Certificate types", "Digests")
GNUTLS_NAMES = {name.lower(): name for name in GNUTLS_SECTIONS}


def parse_gnutls_list(text):
    """The sections of "gnutls-cli --list". The case of a title depends on the options:
    --list prints "Key exchange algorithms", --priority prints "Key Exchange Algorithms".
    The sections keep the names above, as the approvals use them."""
    sections = {}
    for line in text.splitlines():
        title, colon, rest = line.partition(":")
        name = GNUTLS_NAMES.get(title.strip().lower()) if colon else None
        if name:
            sections[name] = [v.strip() for v in rest.split(",") if v.strip()]  # keep priority order
    return sections


def gnutls_sections(args, unordered=False):
    res = run(["gnutls-cli"] + args)
    if not ok(res):
        return res
    sections = parse_gnutls_list(res)
    if not sections:
        return {"error": "no section in the output of gnutls-cli --list"}
    # "--list" has no priority order, and it repeats some entries (RSA, three signatures)
    return {k: sorted(set(v)) for k, v in sections.items()} if unordered else sections


def collect_gnutls():
    if tool("gnutls-cli") is None:
        return {"missing": "gnutls-cli"}
    ver = run(["gnutls-cli", "--version"])
    out = {"version": ver.splitlines()[0] if ok(ver) and ver.strip() else ver}
    for key, prio in (("system", "@SYSTEM"), ("normal", "NORMAL")):
        out[key] = gnutls_sections(["--priority", prio, "--list"])
    out["all"] = gnutls_sections(["--list"], unordered=True)
    return out


# ---------------------------------------------------------------- gnupg

def collect_gnupg():
    gpg = shutil.which("gpg2") or shutil.which("gpg")
    if not gpg:
        return {"missing": "gpg"}
    res = run([gpg, "--version"])
    if not ok(res):
        return res
    out = {"version": res.splitlines()[0]}
    joined = re.sub(r",\n\s+", ", ", res)
    for line in joined.splitlines():
        m = re.match(r"^(Pubkey|Cipher|Hash|AEAD|Compression):\s*(.*)$", line)
        if m:
            out[m.group(1).lower()] = sorted(v.strip() for v in m.group(2).split(","))
    return out


# ---------------------------------------------------------------- kernel

def collect_proc_crypto():
    text = read("/proc/crypto")
    if not ok(text):
        return text
    entries = {}
    for block in text.strip().split("\n\n"):
        d = {}
        for line in block.splitlines():
            k, _, v = line.partition(":")
            d[k.strip()] = v.strip()
        if "name" not in d:
            continue
        key = f"{d['name']} [{d.get('driver', '?')}]"
        # refcnt changes with use; everything else describes the algorithm
        entries[key] = {k: v for k, v in d.items() if k not in ("name", "driver", "refcnt")}
    return dict(sorted(entries.items()))


FIPS_DISABLED = re.compile(r"alg: (\S+) \(.*\) is disabled due to FIPS")
BOOT_BANNER = "Linux version"  # the first message of every boot


def parse_kernel_log(log):
    """The algorithms that the kernel log reports as disabled due to FIPS:
    'alg: ecb(cipher_null) (ecb-cipher_null) is disabled due to FIPS'. A log that
    has lost the start of the boot cannot say that none is disabled."""
    if BOOT_BANNER not in log:
        return {"error": "the kernel log of this boot is not readable or has lost its start"}
    return sorted({m.group(1) for m in map(FIPS_DISABLED.search, log.splitlines()) if m})


def collect_kernel_fips_disabled():
    enabled = read("/proc/sys/crypto/fips_enabled")
    if not (ok(enabled) and enabled.strip() == "1"):
        return []  # only the FIPS kernel disables algorithms
    # journalctl exits 0 without output when the user may not read the journal
    log = run(["journalctl", "-k", "-b", "-o", "cat", "--no-pager", "-q"], timeout=60)
    if not ok(log) or BOOT_BANNER not in log:
        log = run(["dmesg"])
    return parse_kernel_log(log) if ok(log) else log


# ---------------------------------------------------------------- crypto-policies

def collect_crypto_policies():
    out = {}
    show = run(["update-crypto-policies", "--show"])
    out["policy"] = show.strip() if ok(show) else show
    backends = {}
    for path in sorted(glob.glob("/etc/crypto-policies/back-ends/*")):
        name = os.path.basename(path)
        content = read(path)
        if not ok(content):
            backends[name] = content
            continue
        backends[name] = {
            "target": os.path.realpath(path),
            "sha256": hashlib.sha256(content.encode()).hexdigest(),
            "lines": [line.strip() for line in content.splitlines()
                      if line.strip() and not line.strip().startswith("#")],
        }
    out["backends"] = backends
    return out


# ---------------------------------------------------------------- apps with their own defaults

POSTFIX_PARAMS = ["tls_eecdh_auto_curves", "tls_ffdhe_auto_groups", "tls_config_file", "tls_config_name",
                  "smtpd_tls_eecdh_grade", "smtpd_tls_security_level", "smtp_tls_security_level"]


def parse_postconf(text):
    """The "name = value" lines of postconf."""
    vals = {}
    for line in text.splitlines():
        m = re.match(r"^(\S+)\s*=\s*(.*)$", line)
        if m:
            vals[m.group(1)] = m.group(2).strip()
    return vals


def collect_postfix():
    if tool("postconf") is None:
        return {"missing": "postconf"}
    out = {}
    # -d prints the built-in defaults as templates. -x expands $name and ${...} in
    # the values in use: the default of smtp_tls_security_level depends on
    # compatibility_level, and without -x every level prints the same template
    for key, flag in (("defaults", "-d"), ("effective", "-x")):
        res = run(["postconf", flag] + POSTFIX_PARAMS)
        out[key] = (parse_postconf(res) or {"error": "no parameter in the output of postconf"}) if ok(res) else res
    return out


STUNNEL_OPTION = re.compile(r"^\s*(\w+)\s*=\s*(.*?)\s*$")
FIPS_VARIANT = re.compile(r'^(.*) \(with "fips = (yes|no)"\)$')
STUNNEL_KEYS = re.compile(r"curves|ciphers|ciphersuites|options|sslVersion\w*")


def parse_stunnel_version(text):
    """The options of "stunnel -version" that matter, and the value of the global
    option fips. With the FIPS provider installed, stunnel prints a line for
    fips = yes and another for fips = no: keep the one that applies. Without the
    provider there is no fips option and the lines have no suffix."""
    opts = {}
    for line in text.splitlines():
        m = STUNNEL_OPTION.match(line)
        if m:
            opts.setdefault(m.group(1), []).append(m.group(2))
    fips = opts.get("fips", [None])[0]
    out = {"fips": fips} if fips else {}
    for key, values in opts.items():
        if STUNNEL_KEYS.fullmatch(key):
            applies = []
            for v in values:
                m = FIPS_VARIANT.match(v)
                if not m:
                    applies.append(v)
                elif m.group(2) == (fips or "no"):
                    applies.append(m.group(1))
            out[key] = applies
    return out


def collect_stunnel():
    if tool("stunnel") is None:
        return {"missing": "stunnel"}
    res = run(["stunnel", "-version"], merge_stderr=True)  # it prints to stderr
    if not ok(res):
        return res
    return parse_stunnel_version(res) or {"error": "no option in the output of stunnel -version"}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--output", default="fingerprint.json")
    ap.add_argument("--print-mode", action="store_true", help="print the FIPS mode (kernel, env, off) and exit")
    args = ap.parse_args()
    if args.print_mode:
        print(fips_mode())
        return
    collectors = {
        "meta": collect_meta,
        "openssl": collect_openssl,
        "openssh": collect_ssh,
        "gnutls": collect_gnutls,
        "gnupg": collect_gnupg,
        "proc_crypto": collect_proc_crypto,
        "kernel_fips_disabled": collect_kernel_fips_disabled,
        "crypto_policies": collect_crypto_policies,
        "postfix": collect_postfix,
        "stunnel": collect_stunnel,
    }
    fp = {}
    for section, collect in collectors.items():
        try:
            fp[section] = collect()
        except Exception as e:  # one broken collector must not lose the others
            fp[section] = {"error": repr(e)}
    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(fp, f, indent=1, sort_keys=True)
        f.write("\n")
    print(f"wrote {args.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
