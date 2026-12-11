"""Unit tests for the parsers, with real command output from fixtures.json.

The tests need no root, no crypto tools and no FIPS mode:

    python3 -m pytest parsers_test.py
"""

import json
import os
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import collect  # noqa: E402

with open(os.path.join(HERE, "fixtures.json"), encoding="utf-8") as _f:
    FIXTURES = json.load(_f)


def fixture(key):
    """Return the output of one command as text."""
    return "\n".join(FIXTURES[key]) + "\n"


FIPS_PROVIDERS = {
    "base": {"name": "OpenSSL Base Provider", "status": "active"},
    "default": {"name": "OpenSSL Default Provider", "status": "active"},
    "fips": {"name": "SUSE Linux Enterprise - OpenSSL FIPS Provider", "status": "active"},
}


def test_parse_providers_fips_off():
    assert collect.parse_providers(fixture("openssl list -providers | TW, FIPS off")) == {
        "default": {"name": "OpenSSL Default Provider", "status": "active"}}


def test_parse_providers_fips_kernel():
    assert collect.parse_providers(fixture("openssl list -providers | Leap 16.0, FIPS kernel")) == FIPS_PROVIDERS


def test_parse_providers_verbose():
    # -verbose repeats name, version and status as parameter types, six spaces deep
    assert collect.parse_providers(fixture("openssl list -providers -verbose | TW, FIPS env")) == FIPS_PROVIDERS


def keyed_line(key, case_insensitive_text):
    """The comma separated value of the line that starts with key (ssh -G is lower case, sshd -T is not)."""
    line = next(ln for ln in case_insensitive_text.splitlines() if ln.lower().startswith(key + " "))
    return [x for x in line.split(" ", 1)[1].split(",") if x]


def test_parse_ssh_effective():
    ssh_g = fixture("ssh -G | TW, FIPS off")
    client = collect.parse_ssh_effective(ssh_g, collect.CLIENT_KEYS)
    assert set(client) == set(collect.CLIENT_KEYS)
    for key in collect.CLIENT_KEYS:
        assert client[key] and client[key] == keyed_line(key, ssh_g), key  # the preference order is kept
    # sshd -T prints KexAlgorithms, ssh -G prints kexalgorithms
    sshd_t = fixture("sshd -T | TW, FIPS off")
    server = collect.parse_ssh_effective(sshd_t, collect.SERVER_KEYS)
    assert set(server) == set(collect.SERVER_KEYS)
    assert server["kexalgorithms"] == keyed_line("kexalgorithms", sshd_t)


def test_parse_ssh_effective_without_lists():
    assert "error" in collect.parse_ssh_effective("host 127.0.0.1\nport 22\n", collect.CLIENT_KEYS)
    assert "error" in collect.parse_ssh_effective("", collect.SERVER_KEYS)


def test_colon_list():
    # The order of the groups is OpenSSL's preference order: it is kept
    groups = collect.colon_list(fixture("openssl list -tls-groups -tls1_3 | TW, FIPS env"), "groups")
    assert groups[:3] == ["secp256r1", "secp384r1", "secp521r1"] and groups[-1] == "SecP384r1MLKEM1024"
    assert len(groups) == 17
    # FIPS mode lists three signature algorithms twice (collect_openssl removes the duplicates)
    sigalgs = collect.colon_list(fixture("openssl list -tls-signature-algorithms | TW, FIPS env"), "signature algorithms")
    assert sorted(x for x in set(sigalgs) if sigalgs.count(x) > 1) == ["mldsa44", "mldsa65", "mldsa87"]
    # failures stay visible
    assert collect.colon_list("\n", "groups") == {"error": "no groups in the output"}
    assert collect.colon_list({"rc": 1}, "groups") == {"rc": 1}


def disabled_names(log):
    """The names in the 'disabled due to FIPS' lines, found without the regular expression of the collector."""
    return {ln.split()[1] for ln in log.splitlines() if ln.startswith("alg: ") and ln.endswith("is disabled due to FIPS")}


def test_parse_kernel_log():
    log = fixture("journalctl -k -b -o cat | Leap 16.0, FIPS kernel")
    disabled = collect.parse_kernel_log(log)
    assert disabled == sorted(disabled) and set(disabled) == disabled_names(log)
    assert len(disabled) == 40
    assert {"ecb(cipher_null)", "ecb(aes)", "sha1", "md5", "hmac(sha1)"} <= set(disabled)
    # the self-test lines of the same log ("alg: hmac(sha256) ... passed") are not disabled algorithms
    assert "alg: " in log and not [x for x in disabled if "passed" in x or " " in x]


def test_parse_kernel_log_without_boot_start():
    # An unreadable or rotated journal gives no lines: that is not "nothing is disabled"
    assert "error" in collect.parse_kernel_log("")
    assert "error" in collect.parse_kernel_log("alg: md5 (md5-generic) is disabled due to FIPS\n")


def test_run_failure_shapes():
    py = sys.executable
    assert collect.run(["no-such-tool-xyz"]) == {"missing": "no-such-tool-xyz"}
    failed = collect.run([py, "-c", "import sys; sys.stderr.write('a' * 400 + 'MIDDLE' + 'z' * 400); sys.exit(3)"])
    assert failed["rc"] == 3 and failed["stderr"].startswith("aaa") and failed["stderr"].endswith("zzz")
    assert len(failed["stderr"]) < 900  # the start and the end are kept
    assert collect.run([py, "-c", "import time; time.sleep(5)"], timeout=1) == {"timeout": f"{py} -c import time; time.sleep(5)"}
    # stderr is dropped, unless it is asked for (ssh -V and stunnel -version print there)
    to_stderr = [py, "-c", "import sys; sys.stderr.write('banner')"]
    assert collect.run(to_stderr) == ""
    assert collect.run(to_stderr, merge_stderr=True) == "banner"
    # stdin is closed: a command that waits for input gets end-of-file
    assert collect.run([py, "-c", "import sys; print(repr(sys.stdin.read()))"]) == "''\n"


def test_tool_looks_in_sbin(tmp_path, monkeypatch):
    # A normal user has no /usr/sbin in PATH: stunnel, sshd and postconf live there
    fake = tmp_path / "sbin" / "faketool"
    fake.parent.mkdir()
    fake.write_text("#!/bin/sh\necho found\n")
    fake.chmod(0o755)
    monkeypatch.setenv("PATH", "/nonexistent")
    assert collect.tool("faketool") is None
    assert collect.tool("faketool", sbin_dirs=(str(fake.parent),)) == str(fake)
    assert collect.run(["faketool"]) == {"missing": "faketool"}
    assert collect.tool("sh", sbin_dirs=()) is None  # not in the PATH above


def test_parse_providers_edge_cases():
    # Trailing blank, empty value, repeated key, and a line that ends the provider
    text = ("Providers:\n  default \n    name: \n    status: inactive\n    status: active\n"
            "WARNING: unexpected line\n    name: not a property of default\n")
    assert collect.parse_providers(text) == {"default": {"name": "", "status": "inactive"}}


GNUTLS_ALL = "gnutls-cli --list | TW, FIPS off"
GNUTLS_SYSTEM = "gnutls-cli --priority @SYSTEM --list | TW, FIPS off"
GNUTLS_NORMAL = "gnutls-cli --priority NORMAL --list | TW, FIPS off"


def test_parse_gnutls_list_all():
    # --list prints "Key exchange algorithms" (lower case), --priority prints "Key Exchange Algorithms"
    text = fixture(GNUTLS_ALL)
    assert "Key exchange algorithms:" in text and "Key Exchange Algorithms:" not in text
    sections = collect.parse_gnutls_list(text)
    assert set(sections) == set(collect.GNUTLS_SECTIONS)
    assert all(sections[name] for name in sections)
    assert sections["Key Exchange Algorithms"][:3] == ["ECDHE-RSA", "ECDHE-ECDSA", "RSA"]
    assert sections["Compression"][0] == "COMP-NULL"


def test_parse_gnutls_list_priority():
    for key, first in ((GNUTLS_SYSTEM, "VERS-TLS1.3"), (GNUTLS_NORMAL, "VERS-TLS1.3")):
        text = fixture(key)
        assert "Key Exchange Algorithms:" in text
        sections = collect.parse_gnutls_list(text)
        assert list(sections) == ["Protocols", "Ciphers", "MACs", "Key Exchange Algorithms", "Groups", "PK-signatures"]
        assert sections["Protocols"][0] == first
    # The priority order is kept: @SYSTEM prefers the hybrid groups
    assert collect.parse_gnutls_list(fixture(GNUTLS_SYSTEM))["Groups"][0] == "GROUP-X25519-MLKEM768"
    # The table of cipher suites that comes first is not a section
    assert "Cipher suites" not in collect.parse_gnutls_list(fixture(GNUTLS_NORMAL))


def test_gnutls_sections(monkeypatch):
    text = fixture(GNUTLS_ALL)
    monkeypatch.setattr(collect, "run", lambda cmd, **kw: text)
    ordered = collect.gnutls_sections(["--list"])
    unordered = collect.gnutls_sections(["--list"], unordered=True)
    assert set(ordered) == set(unordered)
    for name, values in unordered.items():
        assert values == sorted(set(ordered[name])), name
    # --list repeats some entries: RSA in the public key systems, three signatures
    assert len(ordered["Public Key Systems"]) - len(unordered["Public Key Systems"]) == 1
    assert len(ordered["PK-signatures"]) - len(unordered["PK-signatures"]) == 3
    # a failure and an output without sections stay visible
    monkeypatch.setattr(collect, "run", lambda cmd, **kw: {"rc": 1})
    assert collect.gnutls_sections(["--list"]) == {"rc": 1}
    monkeypatch.setattr(collect, "run", lambda cmd, **kw: "GnuTLS 3.8\n")
    assert "error" in collect.gnutls_sections(["--list"])


def test_parse_postconf():
    # -x expands the template of smtp_tls_security_level for the compatibility level in use
    new = collect.parse_postconf(fixture("postconf -x | Leap 16.0, compatibility_level 3.11"))
    old = collect.parse_postconf(fixture("postconf -x | Leap 16.0, compatibility_level 3.6"))
    assert set(new) == set(old) == set(collect.POSTFIX_PARAMS)
    assert new["smtp_tls_security_level"] == "may" and old["smtp_tls_security_level"] == ""
    assert new["tls_eecdh_auto_curves"] == "?X25519MLKEM768:DEFAULT" and new["tls_ffdhe_auto_groups"] == ""
    # without -x, every level prints the same template: that value would not show a change
    raw = collect.parse_postconf(fixture("postconf | Leap 16.0, compatibility_level 3.6"))
    assert raw["smtp_tls_security_level"].startswith("${{$compatibility_level}")


def test_collect_postfix_asks_for_expanded_values(monkeypatch):
    calls = []

    def fake_run(cmd, **kw):
        calls.append(cmd)
        return fixture("postconf -x | Leap 16.0, compatibility_level 3.11")

    monkeypatch.setattr(collect, "tool", lambda name, **kw: "/usr/sbin/" + name)
    monkeypatch.setattr(collect, "run", fake_run)
    out = collect.collect_postfix()
    assert [c[:2] for c in calls] == [["postconf", "-d"], ["postconf", "-x"]]
    assert all(c[2:] == collect.POSTFIX_PARAMS for c in calls)
    assert set(out) == {"defaults", "effective"} and out["effective"]["smtp_tls_security_level"] == "may"
    # postconf that prints no parameter is an error, not an empty record
    monkeypatch.setattr(collect, "run", lambda cmd, **kw: "postconf: warning: something\n")
    assert all("error" in v for v in collect.collect_postfix().values())
    monkeypatch.setattr(collect, "tool", lambda name, **kw: None)
    assert collect.collect_postfix() == {"missing": "postconf"}


STUNNEL_CIPHERSUITES = "TLS_AES_256_GCM_SHA384:TLS_AES_128_GCM_SHA256:TLS_CHACHA20_POLY1305_SHA256 (with TLSv1.3)"


def test_parse_stunnel_version_without_fips_provider():
    # Leap 16.0 without the FIPS provider: no fips option, and no variants to choose from
    out = collect.parse_stunnel_version(fixture("stunnel -version | Leap 16.0, no FIPS provider"))
    assert out == {"ciphers": ["PROFILE=SYSTEM"], "ciphersuites": [STUNNEL_CIPHERSUITES],
                   "curves": ["X25519:P-256:X448:P-521:P-384"], "options": ["NO_SSLv2", "NO_SSLv3"]}


def test_parse_stunnel_version_fips_no():
    # The "fips = yes" variants are listed too: keep only the one for the value of fips
    out = collect.parse_stunnel_version(fixture("stunnel -version | TW, FIPS provider, fips = no"))
    assert out["fips"] == "no"
    assert out["curves"] == ["X25519MLKEM768:X25519:P-256:X448:P-521:P-384"]
    assert out["ciphers"] == ["PROFILE=SYSTEM"] and out["ciphersuites"] == [STUNNEL_CIPHERSUITES]


def test_parse_stunnel_version_fips_yes():
    out = collect.parse_stunnel_version(fixture("stunnel -version | Leap 16.1, FIPS env, fips = yes"))
    assert out["fips"] == "yes"
    assert out["curves"] == ["P-256:P-521:P-384"]  # no X25519MLKEM768: bsc#1292862
    assert out["ciphers"] == ["PROFILE=SYSTEM"] and out["options"] == ["NO_SSLv2", "NO_SSLv3"]
    assert not [v for values in out.values() for v in values if "fips =" in v]


def test_collect_stunnel_reads_stderr(monkeypatch):
    seen = []

    def fake_run(cmd, **kw):
        seen.append((cmd, kw))
        return fixture("stunnel -version | Leap 16.1, FIPS env, fips = yes")

    monkeypatch.setattr(collect, "tool", lambda name, **kw: "/usr/sbin/" + name)
    monkeypatch.setattr(collect, "run", fake_run)
    assert collect.collect_stunnel()["fips"] == "yes"
    assert seen == [(["stunnel", "-version"], {"merge_stderr": True})]
    monkeypatch.setattr(collect, "run", lambda cmd, **kw: "stunnel 5.0\n")
    assert "error" in collect.collect_stunnel()
    monkeypatch.setattr(collect, "run", lambda cmd, **kw: {"rc": 1})
    assert collect.collect_stunnel() == {"rc": 1}
    monkeypatch.setattr(collect, "tool", lambda name, **kw: None)
    assert collect.collect_stunnel() == {"missing": "stunnel"}


# What each library did with each value of its variable, as measured with the library itself
# (gnutls-cli --fips140-mode, gcry_control(GCRYCTL_FIPS_MODE_P), modutil -chkfips true,
# openssl list -providers) on Tumbleweed, Leap 16.0 and SLE 15 SP7
FIPS_ENV_VALUES = [
    ("OPENSSL_FORCE_FIPS_MODE", ["0", "1", "", "no", "off", "yes"], []),
    ("LIBGCRYPT_FORCE_FIPS_MODE", ["0", "1", "", "no"], []),
    ("GNUTLS_FORCE_FIPS_MODE", ["1", "3", "4", "1x"], ["0", "2", "5", "", "01", " 1", "yes"]),
    ("NSS_FIPS", ["1", "y", "Y", "yes", "fips", "FIPS", "true", "True", "on", "1x"],
     ["0", "2", "", "n", "no", "off"]),
]


@pytest.mark.parametrize("name, value, turns_on", [
    (name, value, value in on) for name, on, off in FIPS_ENV_VALUES for value in on + off])
def test_fips_env_value(name, value, turns_on):
    assert collect.fips_env({name: value}) == ([name] if turns_on else [])


def test_fips_env_variables_have_a_rule():
    # a new variable in FIPS_ENV_RULES needs rows in the table above
    assert list(collect.FIPS_ENV_RULES) == collect.FIPS_ENV_VARS
    assert set(collect.FIPS_ENV_VARS) == {name for name, _, _ in FIPS_ENV_VALUES}


def test_fips_env_ignores_other_variables_and_keeps_rule_order():
    environ = {"PATH": "/usr/bin", "FIPS": "1", "NSS_FIPS": "1", "OPENSSL_FORCE_FIPS_MODE": "1",
               "GNUTLS_FORCE_FIPS_MODE": "2"}
    assert collect.fips_env(environ) == ["OPENSSL_FORCE_FIPS_MODE", "NSS_FIPS"]
    assert collect.fips_env({}) == []


def test_fips_mode(monkeypatch):
    def proc(content):
        monkeypatch.setattr(collect, "read", lambda path: content)

    proc("1\n")
    assert collect.fips_mode({}) == "kernel"
    assert collect.fips_mode({"OPENSSL_FORCE_FIPS_MODE": "1"}) == "kernel"  # the kernel wins
    proc("0\n")
    assert collect.fips_mode({}) == "off"
    assert collect.fips_mode({"OPENSSL_FORCE_FIPS_MODE": "1"}) == "env"
    assert collect.fips_mode({"GNUTLS_FORCE_FIPS_MODE": "2"}) == "off"  # not a FIPS value
    proc({"error": "/proc/sys/crypto/fips_enabled: No such file or directory"})
    assert collect.fips_mode({}) == "off"
    assert collect.fips_mode({"LIBGCRYPT_FORCE_FIPS_MODE": ""}) == "env"  # set is enough for libgcrypt


def test_fips_mode_reads_the_real_environment(monkeypatch):
    monkeypatch.setattr(collect, "read", lambda path: "0\n")
    for name in collect.FIPS_ENV_VARS:
        monkeypatch.delenv(name, raising=False)
    assert collect.fips_mode() == "off"
    monkeypatch.setenv("NSS_FIPS", "on")
    assert collect.fips_mode() == "env"


def test_probe_uses_the_same_fips_mode():
    import probe_pqc
    assert probe_pqc.fips_mode is collect.fips_mode and probe_pqc.fips_env is collect.fips_env
