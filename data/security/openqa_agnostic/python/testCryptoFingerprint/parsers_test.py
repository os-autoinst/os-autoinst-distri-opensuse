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
import diff  # noqa: E402
import expectations  # noqa: E402
import probe_pqc  # noqa: E402
import validate  # noqa: E402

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
    assert probe_pqc.fips_mode is collect.fips_mode and probe_pqc.fips_env is collect.fips_env


# ---------------------------------------------------------------- the PQC probe

def trace(key):
    return probe_pqc.parse_openssl_trace(fixture(key))


def test_trace_hybrid_group_and_all_groups_of_the_client():
    t = trace("openssl s_server -trace | TW, default client (X25519MLKEM768)")
    assert t["chosen"] == "X25519MLKEM768" and t["completed"] and not t["hrr"] and not t["tls12"]
    assert t["key_shares_offered"] == ["X25519MLKEM768", "ecdh_x25519"]
    # The NIST curves have a second name in brackets in the trace: they were dropped
    assert t["supported_groups"][:3] == ["X25519MLKEM768", "SecP256r1MLKEM768", "SecP384r1MLKEM1024"]
    assert {"secp256r1", "secp384r1", "secp521r1"} <= set(t["supported_groups"])


def test_trace_client_that_offers_only_a_nist_curve():
    t = trace("openssl s_server -trace | TW, client offers only P-256")
    assert t["supported_groups"] == t["key_shares_offered"] == [t["chosen"]] == ["secp256r1"]
    assert t["completed"] and not probe_pqc.is_pqc(t["chosen"])


def test_trace_group_that_the_trace_table_cannot_name():
    # OpenSSL 3.5 prints UNKNOWN (4589) for SecP384r1MLKEM1024: the group was recorded as UNKNOWN
    t = trace("openssl s_server -trace | TW, client offers SecP384r1MLKEM1024")
    assert t["chosen"] == "SecP384r1MLKEM1024" and probe_pqc.is_pqc(t["chosen"])
    assert t["key_shares_offered"] == t["supported_groups"] == ["SecP384r1MLKEM1024"]


@pytest.mark.parametrize("line, name", [
    ("X25519MLKEM768 (4588)", "X25519MLKEM768"),
    ("secp256r1 (P-256) (23)", "secp256r1"),
    ("ecdh_x25519 (29)", "ecdh_x25519"),
    ("UNKNOWN (4589)", "SecP384r1MLKEM1024"),
    ("UNKNOWN (513)", "MLKEM768"),
    ("UNKNOWN (65000)", "UNKNOWN(65000)"),
])
def test_group_line(line, name):
    assert probe_pqc.group_name(*probe_pqc.GROUP_LINE.match(line).groups()) == name


@pytest.mark.parametrize("line", ["mldsa44 (0x0904)", "uncompressed (0) x", "no number", "X25519MLKEM768 (4588) extra"])
def test_group_line_refuses_other_lines(line):
    assert probe_pqc.GROUP_LINE.match(line) is None


def test_trace_hello_retry_request():
    t = trace("openssl s_server -trace | TW, HelloRetryRequest to P-384")
    assert t["hrr"] and t["server_hellos"] == 2 and t["completed"]
    assert t["initial_key_shares"] == ["X25519MLKEM768", "ecdh_x25519"]
    assert t["key_shares_offered"] == [t["chosen"]] == ["secp384r1"]


def test_trace_tls12_names_the_curve_of_the_server_key_exchange():
    # It was recorded as a failed probe, without a group
    t = trace("openssl s_server -trace | TW, TLS 1.2 client")
    assert t["tls12"] and t["chosen"] == "ecdh_x25519" and t["completed"]
    assert t["key_shares_offered"] == []


@pytest.mark.parametrize("key", [
    "openssl s_server -trace | TW, client rejects the certificate",
    "openssl s_client -trace | TW, client rejects the certificate",
])
def test_trace_without_both_finished_messages_is_not_complete(key):
    # The server selected X25519MLKEM768, but the client stopped at the certificate: not a result
    t = trace(key)
    assert t["chosen"] == "X25519MLKEM768" and t["completed"] is False


def test_trace_of_the_client_is_complete_too():
    t = trace("openssl s_client -trace | TW, TLS 1.3 (X25519MLKEM768)")
    assert t["chosen"] == "X25519MLKEM768" and t["completed"]


def test_trace_without_a_server_hello_is_not_complete():
    lines = [ln for ln in fixture("openssl s_server -trace | TW, default client (X25519MLKEM768)").splitlines()
             if "ServerHello" not in ln]
    t = probe_pqc.parse_openssl_trace("\n".join(lines))
    assert t["completed"] is False and t["chosen"] is None
    assert probe_pqc.parse_openssl_trace("")["completed"] is False


@pytest.mark.parametrize("key, expected", [
    ("sshd -d | TW, mlkem768x25519-sha256", (True, "mlkem768x25519-sha256", True)),
    ("ssh -v | TW, mlkem768x25519-sha256", (True, "mlkem768x25519-sha256", True)),
    # "(no match)" was read as the key exchange "(no", and then listed as a known gap
    ("sshd -d | TW, no common key exchange", (True, None, False)),
    ("ssh -v | TW, no common key exchange", (True, None, False)),
    ("sshd -d | TW, client gone before SSH2_MSG_NEWKEYS (the log cut there)",
     (True, "mlkem768x25519-sha256", False)),
])
def test_parse_ssh_kex(key, expected):
    assert probe_pqc.parse_ssh_kex(fixture(key)) == expected


def test_parse_ssh_kex_needs_newkeys_in_both_directions():
    kex = "debug1: kex: algorithm: mlkem768x25519-sha256\n"
    assert probe_pqc.parse_ssh_kex(kex + "debug1: SSH2_MSG_NEWKEYS received\n") == (True, "mlkem768x25519-sha256", False)
    assert probe_pqc.parse_ssh_kex(kex + "debug1: SSH2_MSG_NEWKEYS sent\n") == (True, "mlkem768x25519-sha256", False)


def test_parse_ssh_kex_without_a_negotiation():
    assert probe_pqc.parse_ssh_kex("") == (False, None, False)
    assert probe_pqc.parse_ssh_kex("debug1: Connection closed\n") == (False, None, False)


def test_parse_ssh_kex_uses_the_last_negotiation():
    text = ("debug1: kex: algorithm: curve25519-sha256 [preauth]\ndebug1: SSH2_MSG_NEWKEYS sent [preauth]\n"
            "debug1: SSH2_MSG_NEWKEYS received [preauth]\n"
            "debug1: kex: algorithm: mlkem768x25519-sha256 [preauth]\n")
    # The NEWKEYS lines before the last negotiation do not count for it
    assert probe_pqc.parse_ssh_kex(text) == (True, "mlkem768x25519-sha256", False)


def new_probe():
    pr = probe_pqc.Probe.__new__(probe_pqc.Probe)  # no certificates: only the bookkeeping is tested
    pr.results = []
    return pr


NSS_CLIENT = ("tls", "nss tstclnt", "openssl s_server")
NSS_SERVER = ("tls", "openssl s_client", "nss selfserv")


def test_pairs_are_listed_once_and_in_the_steps():
    assert len(probe_pqc.PAIRS) == len(set(probe_pqc.PAIRS))
    assert sorted(probe_pqc.STEP_PAIRS) == sorted(s for s in probe_pqc.STEP_ORDER if s != "netns")
    assert probe_pqc.PAIRS[0] == "ssh: openssh ssh -> sshd"
    assert "tls: openssl s_client -> stunnel (server mode)" in probe_pqc.PAIRS


def test_record_refuses_a_pair_that_is_not_listed():
    with pytest.raises(ValueError, match="unknown pair"):
        new_probe().record("tls", "openssl s_client", "stunel (server mode)", "-", "X25519MLKEM768")


def test_record_does_not_accept_a_group_without_a_finished_handshake():
    pr = new_probe()
    pr.record(*NSS_CLIENT, "s_server -trace", "X25519MLKEM768", note="n", completed=False,
              client_out="client says", server_out="server says")
    r = pr.results[0]
    assert r["negotiated"] is None and r["pqc"] is False and r["detail"] == {"selected": "X25519MLKEM768"}
    assert r["note"] == "the handshake did not finish after X25519MLKEM768 was selected; n"
    assert (r["client_tail"], r["server_tail"]) == ("client says", "server says")


def test_record_keeps_the_end_of_both_outputs_of_a_failure_only():
    pr = new_probe()
    pr.record(*NSS_CLIENT, "-", None, client_out="c" * 2000 + "END", server_out="s" * 2000 + "END")
    pr.record(*NSS_SERVER, "-", "X25519MLKEM768", client_out="x", server_out="y")
    pr.skip("go", "no go")
    failed, good, skipped = pr.results[0], pr.results[1], pr.results[2]
    assert failed["client_tail"].endswith("END") and len(failed["client_tail"]) == 1500
    assert failed["server_tail"].endswith("END") and len(failed["server_tail"]) == 1500
    assert "client_tail" not in good and "server_tail" not in good
    assert skipped["skipped"] == "no go" and "client_tail" not in skipped


def test_skip_and_fail_take_only_the_pairs_without_a_row():
    pr = new_probe()
    pr.skip("nss", "tstclnt is missing", client="nss tstclnt")
    assert pr.open_pairs("nss") == [NSS_SERVER]
    pr.fail("nss", "database setup failed", client_out="why")
    assert [(r["client"], r.get("skipped"), r.get("note")) for r in pr.results] == [
        ("nss tstclnt", "tstclnt is missing", None), ("openssl s_client", None, "database setup failed")]
    assert pr.open_pairs("nss") == []


def test_a_step_without_a_row_for_a_pair_gets_a_failed_row():
    # A refactor that stops probing a pair, or a tool that is not installed, was a green skip
    pr = new_probe()
    pr.record(*NSS_CLIENT, "s_server -trace", "X25519MLKEM768")
    pr.finish("nss")
    assert len(pr.results) == 2
    assert pr.results[1]["negotiated"] is None and "skipped" not in pr.results[1]
    assert pr.results[1]["note"] == "the nss step recorded no result"
    pr = new_probe()
    pr.finish("stunnel", RuntimeError("boom"))
    assert [r["note"] for r in pr.results] == ["the stunnel step recorded no result: probe error RuntimeError('boom')"] * 2


def test_markdown_tells_failures_from_skips_and_results():
    pr = new_probe()
    pr.record(*NSS_CLIENT, "s_server -trace", "X25519MLKEM768")
    pr.record(*NSS_SERVER, "-", None, note="selfserv did not start")
    pr.skip("go", "go is not installed")
    rows = probe_pqc.markdown(pr.results, "label").splitlines()[4:]
    assert rows[0].endswith("| `X25519MLKEM768` | yes |  |")
    assert rows[1].endswith("| - | **failed** | selfserv did not start |")
    assert rows[2].endswith("| - | skipped | go is not installed |")


def fake_go(tmp_path, monkeypatch, version, build_rc=0):
    """A `go` in PATH that prints its version, and logs the environment and directory of go build."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    log = tmp_path / "go.log"
    go = bindir / "go"
    go.write_text(f"""#!/bin/sh
case "$1" in
  version) echo "go version {version} linux/amd64" ;;
  mod) echo "go mod $2" >> {log} ;;
  build) echo "build in $(pwd): GODEBUG=$GODEBUG GOFIPS140=$GOFIPS140 GOTOOLCHAIN=$GOTOOLCHAIN GOWORK=$GOWORK GOFLAGS=$GOFLAGS" >> {log}
         ls >> {log}
         echo "build says no" >&2
         exit {build_rc} ;;
esac
""")
    go.chmod(0o755)
    monkeypatch.setenv("PATH", f"{bindir}:{os.environ['PATH']}")
    monkeypatch.setenv("GODEBUG", "tlsmlkem=0")
    monkeypatch.setenv("GOFIPS140", "latest")
    return log


def test_go_older_than_1_25_is_skipped(tmp_path, monkeypatch):
    # ConnectionState.CurveID does not exist: the build failed, and both Go pairs with it
    fake_go(tmp_path, monkeypatch, "go1.24.3")
    pr = new_probe()
    pr.tmp = str(tmp_path)
    pr.go()
    assert [r["skipped"] for r in pr.results] == ["go version go1.24.3 linux/amd64: ConnectionState.CurveID needs Go 1.25"] * 2
    assert pr.open_pairs("go") == []


def test_go_is_built_in_a_module_of_its_own_without_the_environment_of_the_caller(tmp_path, monkeypatch):
    log = fake_go(tmp_path, monkeypatch, "go1.26.1", build_rc=1)
    pr = new_probe()
    pr.tmp = str(tmp_path)
    pr.go()
    lines = log.read_text().splitlines()
    assert lines[0] == "go mod init"
    build = lines[1]
    # Not in the suite directory (a go.mod above it sets the GODEBUG defaults), and no GODEBUG or GOFIPS140
    assert build.startswith(f"build in {tmp_path}/gotls: GODEBUG= GOFIPS140= GOTOOLCHAIN=local GOWORK=off GOFLAGS=")
    assert lines[2] == "main.go"
    assert [(r["client"], r["negotiated"]) for r in pr.results] == [("go crypto/tls", None)] * 2
    assert "go build failed: go version go1.26.1 linux/amd64" == pr.results[0]["note"]
    assert "build says no" in pr.results[0]["client_tail"]


def test_go_program_runs_without_the_godebug_of_the_caller(tmp_path, monkeypatch):
    # GODEBUG=tlsmlkem=0 is read when the program runs: the go pair then negotiated a classical group
    bindir = tmp_path / "bin"
    bindir.mkdir()
    log = tmp_path / "run.log"
    go = bindir / "go"
    go.write_text(f"""#!/bin/sh
case "$1" in
  version) echo "go version go1.26.1 linux/amd64" ;;
  mod) ;;
  build) printf '#!/bin/sh\\necho "GODEBUG=$GODEBUG GOFIPS140=$GOFIPS140" >> {log}\\necho "version=TLS 1.3 curve=X25519MLKEM768"\\n' > "$3"
         chmod +x "$3" ;;
esac
""")
    go.chmod(0o755)
    monkeypatch.setenv("PATH", f"{bindir}:{os.environ['PATH']}")
    monkeypatch.setenv("GODEBUG", "tlsmlkem=0")
    monkeypatch.setenv("GOFIPS140", "latest")
    pr = new_probe()
    pr.tmp, pr.cert, pr.key = str(tmp_path), "cert.pem", "key.pem"
    second = []
    pr.tls_vs_openssl_server = lambda name, mkcmd, env=None, **kw: second.append((name, env))
    pr.go()
    assert pr.results[0]["negotiated"] == "X25519MLKEM768"
    assert log.read_text() == "GODEBUG= GOFIPS140=\n"
    assert second[0][0] == "go crypto/tls"
    assert "GODEBUG" not in second[0][1] and "GOFIPS140" not in second[0][1]


def test_wait_for_a_dead_server_does_not_run_to_the_timeout(tmp_path):
    import subprocess
    import time
    dead = subprocess.Popen(["true"])
    dead.wait()
    start = time.time()
    assert probe_pqc.wait_log(str(tmp_path / "log"), "ACCEPT", timeout=30, proc=dead) is False
    assert probe_pqc.wait_port(1, timeout=30, proc=dead) is False
    assert time.time() - start < 5


def test_wait_for_the_log_of_a_server_that_exited_after_writing_it(tmp_path):
    import subprocess
    log = tmp_path / "log"
    log.write_text("ACCEPT\n")
    dead = subprocess.Popen(["true"])
    dead.wait()
    assert probe_pqc.wait_log(str(log), "ACCEPT", timeout=30, proc=dead) is True


# ---------------------------------------------------------------- the expectations

def row(negotiated):
    return {"negotiated": negotiated, "pqc": probe_pqc.is_pqc(negotiated)}


@pytest.mark.parametrize("mode, negotiated, expected", [
    ("off", "X25519MLKEM768", True),
    ("off", "sntrup761x25519-sha512", True),
    ("off", "ecdh_x25519", False),
    ("off", None, False),
    ("kernel", "SecP256r1MLKEM768", True),
    ("kernel", "HYBRID-SECP256R1-MLKEM768", True),
    ("kernel", "mlkem768x25519-sha256", True),
    # Post-quantum, and not approved: a FIPS mode that falls back to the default order of ssh
    ("kernel", "sntrup761x25519-sha512", False),
    ("env", "X25519Kyber768Draft00", False),
    ("kernel", "ecdh-sha2-nistp256", False),
    ("env", None, False),
])
def test_pqc_expected(mode, negotiated, expected):
    assert expectations.pqc_expected(mode, row(negotiated)) is expected


@pytest.mark.parametrize("version, key", [
    ("16.0", "16.0"), ("16.0", "16"), ("16.0", "*"), ("20261206", "*"), ("20261206", "20261206"),
])
def test_known_gap_matches(version, key):
    assert expectations.known_gap({key: "gap"}, version) == "gap"


@pytest.mark.parametrize("version, key", [("16.0", "1"), ("16.0", "16.01"), ("16.1", "16.0"), ("16", "16.0"), ("16.0", "6.0")])
def test_known_gap_does_not_match(version, key):
    # 1 matched 16.0 and 16.1: the version was compared as text
    assert expectations.known_gap({key: "gap"}, version) is None


def test_known_gap_prefers_a_version_to_the_wildcard():
    gaps = {"*": "any", "16.0": "sixteen"}
    assert expectations.known_gap(gaps, "16.0") == "sixteen"
    assert expectations.known_gap(gaps, "16.1") == "any"
    assert expectations.known_gap({}, "16.0") is None


def test_known_gap_prefers_the_most_specific_key_in_any_order():
    # The first key in the file won, so "16" shadowed "16.0"
    for gaps in ({"16": "sixteen", "16.0": "sixteen.0", "*": "any"}, {"*": "any", "16.0": "sixteen.0", "16": "sixteen"}):
        assert expectations.known_gap(gaps, "16.0") == "sixteen.0"
        assert expectations.known_gap(gaps, "16.1") == "sixteen"
        assert expectations.known_gap(gaps, "15.7") == "any"


def test_applicable_failures_by_machine_and_version():
    everywhere, s390x = {"match": "a", "reason": "r"}, {"match": "b", "reason": "r", "arch": ["s390x"]}
    assert expectations.applicable_failures([everywhere, s390x], "s390x", "16.1") == [everywhere, s390x]
    assert expectations.applicable_failures([everywhere, s390x], "x86_64", "16.1") == [everywhere]
    # A version key matches itself and its minor versions only: 16 matches 16.2, 15.7 does not match 15.70
    curl = {"match": "c", "reason": "r", "arch": ["s390x"], "version": ["16", "15.7"]}
    for version in ("16", "16.0", "16.1", "16.2", "15.7"):
        assert expectations.applicable_failures([curl], "s390x", version) == [curl]
    for version in ("160", "15.6", "15.70"):
        assert expectations.applicable_failures([curl], "s390x", version) == []
    assert expectations.applicable_failures([curl], "x86_64", "16.1") == []


def test_explain_losses():
    gcm = {"algorithms": ["gcm(aes)", "rfc4106(gcm(aes))"], "reason": "bsc#1"}
    ccm = {"algorithms": ["ccm(aes)"], "reason": "bsc#2"}
    # An internal __name counts as name, and each reason is given once
    lost = ["__gcm(aes)", "__rfc4106(gcm(aes))", "gcm(aes)", "rfc4106(gcm(aes))"]
    assert expectations.explain_losses(lost, [gcm, ccm]) == ([], ["bsc#1"])
    assert expectations.explain_losses(["ccm(aes)", "gcm(aes)"], [gcm, ccm]) == ([], ["bsc#2", "bsc#1"])
    # A name that no entry lists stays unexplained, also next to a known one
    assert expectations.explain_losses(["gcm(aes)", "xts(aes)"], [gcm]) == (["xts(aes)"], ["bsc#1"])
    assert expectations.explain_losses(["gcm(aes)"], []) == (["gcm(aes)"], [])
    assert expectations.explain_losses([], [gcm]) == ([], [])


def expected_doc():
    return {"modes": {"kernel": {
        "expect_pqc": ["tls: curl (https) -> openssl s_server", "ssh: openssh ssh -> sshd"],
        "known_gaps": {"ssh: openssh ssh -> sshd": {"*": {"negotiated": ["ecdh-sha2-nistp256"], "reason": "bsc#1"}}}}},
        "known_probe_failures": {"ssh: curl sftp (libssh) -> sshd": [
            {"match": "port", "reason": "bsc#2", "arch": ["s390x"]}]},
        "known_kernel_losses": [{"algorithms": ["gcm(aes)"], "reason": "bsc#3", "arch": ["ppc64le"], "version": ["16"]}]}


def test_expected_json_of_the_repository_is_consistent():
    with open(os.path.join(HERE, "expected.json"), encoding="utf-8") as f:
        doc = json.load(f)
    assert expectations.expected_problems(doc, probe_pqc.PAIRS) == []
    # The FIPS modes need an expectation for each of the pairs that they can run
    assert set(doc["modes"]) == {"off", "kernel"}
    for mode in doc["modes"].values():
        assert set(mode["expect_pqc"]) <= set(probe_pqc.PAIRS)


def test_expected_problems_of_a_good_document():
    assert expectations.expected_problems(expected_doc(), probe_pqc.PAIRS) == []


def mutate(change):
    doc = expected_doc()
    change(doc)
    return expectations.expected_problems(doc, probe_pqc.PAIRS)


def gap(doc):
    return doc["modes"]["kernel"]["known_gaps"]["ssh: openssh ssh -> sshd"]["*"]


@pytest.mark.parametrize("change, message", [
    (lambda d: d["modes"]["kernel"]["expect_pqc"].append("tls: curl (https) -> openssl s_server"), "listed twice"),
    (lambda d: d["modes"]["kernel"]["expect_pqc"].append("tls: curl -> openssl s_server"), "not a pair of the probe"),
    (lambda d: d["modes"]["kernel"]["known_gaps"].update({"ssh: nothing -> sshd": {"*": gap(d)}}), "not a pair of the probe"),
    (lambda d: d["modes"]["kernel"]["expect_pqc"].remove("ssh: openssh ssh -> sshd"), "not in expect_pqc"),
    (lambda d: d["modes"]["kernel"]["known_gaps"]["ssh: openssh ssh -> sshd"].update({"16.x": gap(d)}), "such as 16.0, or *"),
    (lambda d: gap(d).update(extra=1), "exactly the keys negotiated and reason"),
    (lambda d: gap(d).pop("negotiated"), "exactly the keys negotiated and reason"),
    (lambda d: gap(d).update(negotiated=[]), "list of the classical results"),
    (lambda d: gap(d).update(negotiated="ecdh-sha2-nistp256"), "list of the classical results"),
    (lambda d: gap(d).update(negotiated=["mlkem768x25519-sha256"]), "a post-quantum result is not a gap"),
    (lambda d: gap(d).update(reason=" "), "the reason needs a reference"),
    (lambda d: gap(d).update(reason="the FIPS policy has no ML-KEM"), "the reason needs a reference"),
    (lambda d: gap(d).update(reason="see bsc#"), "the reason needs a reference"),
    (lambda d: d["known_probe_failures"].update({"ssh: nothing -> sshd": []}), "not a pair of the probe"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(match="("), "not a regular expression"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(arch=["s390"]), "arch is a list of"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(arch=[]), "arch is a list of"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(version=[]), "version is a list of"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(version=["*"]), "version is a list of"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(version="16.1"), "version is a list of"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(version=["16.x"]), "version is a list of"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].pop("reason"), "needs the keys match and reason"),
    (lambda d: d["known_probe_failures"]["ssh: curl sftp (libssh) -> sshd"][0].update(reason="big endian"), "the reason needs a reference"),
    (lambda d: d.update(known_kernel_losses={}), "known_kernel_losses: needs a list"),
    (lambda d: d["known_kernel_losses"][0].pop("algorithms"), "needs the keys algorithms and reason"),
    (lambda d: d["known_kernel_losses"][0].update(match="gcm"), "needs the keys algorithms and reason"),
    (lambda d: d["known_kernel_losses"][0].update(algorithms=[]), "algorithms is a list of"),
    (lambda d: d["known_kernel_losses"][0].update(algorithms="gcm(aes)"), "algorithms is a list of"),
    (lambda d: d["known_kernel_losses"][0].update(algorithms=["__gcm(aes)"]), "without the __ prefix"),
    (lambda d: d["known_kernel_losses"][0].update(reason="POWER10"), "the reason needs a reference"),
    (lambda d: d["known_kernel_losses"][0].update(arch=["ppc64"]), "arch is a list of"),
    (lambda d: d["known_kernel_losses"][0].update(version=["16.x"]), "version is a list of"),
    (lambda d: d["modes"].update({"env": {"expect_pqc": []}}), "needs expect_pqc"),
    (lambda d: d.update(modes={}), "no FIPS mode"),
], ids=["twice", "unknown-expectation", "unknown-gap-pair", "gap-without-expectation", "bad-version", "extra-key",
        "no-negotiated", "empty-negotiated", "text-negotiated", "pqc-gap", "blank-reason", "reason-without-bug",
        "reason-with-half-a-bug", "unknown-failure-pair", "bad-regex", "bad-arch", "empty-arch", "empty-version", "any-version", "text-version", "bad-version-id",
        "no-failure-reason", "failure-reason-without-bug", "losses-not-a-list", "loss-without-algorithms",
        "loss-extra-key", "loss-empty-algorithms", "loss-text-algorithms", "loss-internal-name",
        "loss-reason-without-bug", "loss-bad-arch", "loss-bad-version", "mode-without-gaps", "no-modes"])
def test_expected_problems(change, message):
    problems = mutate(change)
    assert problems and any(message in p for p in problems), problems


# ---------------------------------------------------------------- the shape of a fingerprint

def valid_fingerprint(mode):
    """A small fingerprint that fingerprint_problems accepts in the given FIPS mode."""
    kernel = mode == "kernel"
    providers = {"default": {"name": "OpenSSL Default Provider", "status": "active"}}
    if mode != "off":
        providers.update({k: v for k, v in FIPS_PROVIDERS.items() if k != "default"})
    entry = {"type": "cipher", "module": "kernel", "priority": "100", "selftest": "passed"}
    if kernel:
        entry["fips"] = "yes"
    gnutls_core = {name: ["A", "B"] for name in validate.GNUTLS_CORE}
    return {
        "meta": {"schema": collect.SCHEMA, "os": {"ID": "opensuse-leap"}, "kernel": "6.12.0", "arch": "x86_64",
                 "fips": {"mode": mode, "kernel_fips_enabled": "1" if kernel else "0", "cmdline_fips": kernel, "env": {},
                          "libraries": {lib: mode != "off" for lib in validate.FIPS_LIBRARIES}},
                 "packages": {"openssl-3": "3.5.0-1.1", "kernel-default": "6.12.0-1 6.12.1-1"}},
        "openssl": {
            "version": "OpenSSL 3.5.0", "providers": providers,
            "algorithms": {cat: [f"{cat}1", f"{cat}2"] for cat in collect.OPENSSL_CATEGORIES},
            "algorithms_by_provider": {cat: {"default": [f"{cat}1", f"{cat}2"]} for cat in collect.OPENSSL_CATEGORIES},
            "tls_signature_algorithms": ["ecdsa_secp256r1_sha256", "ed25519"],
            "ciphers": {"tls13": ["TLS_AES_256_GCM_SHA384", "TLS_AES_128_GCM_SHA256"],
                        "tls12": ["ECDHE-RSA-AES256-GCM-SHA384", "ECDHE-RSA-AES128-GCM-SHA256"]},
            "tls13_groups": ["secp256r1", "x25519"], "tls12_groups": ["secp256r1"]},
        "openssh": {
            "version": "OpenSSH_10.0", "server_config_source": "system",
            "supported": {k: ["a", "b"] for k in ("kex", "cipher", "mac", "key", "sig")},
            "client_effective": {k: ["b", "a"] for k in collect.CLIENT_KEYS},
            "server_effective": {k: ["b", "a"] for k in collect.SERVER_KEYS}},
        "gnutls": {"version": "gnutls-cli 3.8.10", "system": dict(gnutls_core), "normal": dict(gnutls_core),
                   "all": {**gnutls_core, "Digests": ["SHA1", "SHA256"]}},
        "gnupg": {"version": "gpg (GnuPG) 2.5", "pubkey": ["ELG", "RSA"], "cipher": ["AES", "AES256"],
                  "hash": ["SHA1", "SHA256"]},
        "proc_crypto": {"aes [aes-generic]": entry},
        "kernel_fips_disabled": ["md5"] if kernel else [],
        "crypto_policies": {"policy": "FIPS" if kernel else "DEFAULT",
                            "backends": {"gnutls.config": {"target": "/usr/share/x.txt", "sha256": "0" * 64,
                                                           "lines": ["+AES-256-GCM"]}}},
        "postfix": {k: {p: "" for p in collect.POSTFIX_PARAMS} for k in ("defaults", "effective")},
        "stunnel": {"fips": "yes" if mode != "off" else "no", "curves": ["X25519", "P-256"],
                    "ciphers": ["PROFILE=SYSTEM"]},
    }


@pytest.mark.parametrize("mode", ["off", "env", "kernel"])
def test_fingerprint_problems_accepts_a_sound_fingerprint(mode):
    assert validate.fingerprint_problems(valid_fingerprint(mode), mode) == []


def test_fingerprint_problems_accepts_tools_that_are_not_installed():
    fp = valid_fingerprint("off")
    for lib in ("gnutls", "libgcrypt", "nss"):
        fp["meta"]["fips"]["libraries"][lib] = {"missing": lib}
    for name in ("gnutls", "gnupg", "crypto_policies", "postfix", "stunnel"):
        fp[name] = {"missing": "tool"}
    fp["openssh"]["server_effective"] = {"missing": "sshd"}
    assert validate.fingerprint_problems(fp, "off") == []


def test_fingerprint_problems_accepts_a_system_without_the_policy_tool():
    # crypto-policies-scripts is installed by fips_setup, after the FIPS off run
    fp = valid_fingerprint("off")
    fp["crypto_policies"] = {"policy": {"missing": "update-crypto-policies"}, "backends": {}}
    assert validate.fingerprint_problems(fp, "off") == []
    fp["crypto_policies"]["policy"] = "DEFAULT"  # but a policy without back-ends is wrong
    assert validate.fingerprint_problems(fp, "off") == ["crypto_policies.backends: {}"]
    fp["crypto_policies"] = {"policy": {"rc": 1, "cmd": "update-crypto-policies --show", "stderr": ""},
                             "backends": valid_fingerprint("off")["crypto_policies"]["backends"]}
    assert len(validate.fingerprint_problems(fp, "off")) == 1


def with_change(mode, change):
    fp = valid_fingerprint(mode)
    change(fp)
    return fp


def set_path(*path, value):
    def change(fp):
        node = fp
        for key in path[:-1]:
            node = node[key]
        node[path[-1]] = value
    return change


def drop_path(*path):
    def change(fp):
        node = fp
        for key in path[:-1]:
            node = node[key]
        del node[path[-1]]
    return change


JUNK_PROVIDER = {"name": "pointer to a UTF8 encoded string (arbitrary size)", "status": "integer (arbitrary size)",
                 "buildinfo": "pointer to a UTF8 encoded string (arbitrary size)", "gettable provider parameters": ""}
RC_FAILURE = {"rc": 1, "cmd": "openssl list -kem-algorithms", "stderr": "error"}
BAD_FINGERPRINTS = [
    # (id, FIPS mode, change, the problem that must be reported)
    ("provider-parameter-types", "off", set_path("openssl", "providers", "default", value=JUNK_PROVIDER),
     "openssl.providers.default: keys"),
    ("provider-name-is-a-type", "off", set_path("openssl", "providers", "default", "name",
                                                value="pointer to a UTF8 encoded string (arbitrary size)"),
     "openssl.providers.default.name"),
    ("provider-inactive", "off", set_path("openssl", "providers", "default", "status", value="inactive"),
     "openssl.providers.default.status"),
    ("no-provider", "off", set_path("openssl", "providers", value={}), "openssl.providers: none"),
    ("no-default-provider-with-fips-off", "off",
     set_path("openssl", "providers", value={"base": FIPS_PROVIDERS["base"]}), "FIPS off needs default"),
    ("no-fips-provider-in-env-mode", "env", drop_path("openssl", "providers", "fips"), "needs fips"),
    ("no-fips-provider-in-kernel-mode", "kernel", drop_path("openssl", "providers", "fips"), "needs fips"),
    ("provider-of-algorithms-unknown", "off", set_path("openssl", "algorithms_by_provider", "kem", "fips",
                                                       value=["x"]), "are not in openssl.providers"),
    ("command-failed", "off", set_path("openssl", "algorithms_by_provider", "kem", value=RC_FAILURE),
     "openssl.algorithms_by_provider.kem: not collected"),
    ("command-failed-in-a-list", "off", set_path("openssh", "client_effective", value={"error": "no lists"}),
     "openssh.client_effective: not collected"),
    ("required-tool-missing", "off", set_path("openssl", value={"missing": "openssl"}), "openssl: not collected"),
    ("sshd-timeout", "off", set_path("openssh", "server_effective", value={"timeout": "sshd -T"}),
     "openssh.server_effective: not collected"),
    ("gnutls-no-key-exchange", "off", drop_path("gnutls", "all", "Key Exchange Algorithms"),
     "gnutls.all: keys"),
    ("gnutls-table-title", "off", set_path("gnutls", "normal", "Cipher suites", value=["x"]), "gnutls.normal: keys"),
    ("gnutls-all-unsorted", "off", set_path("gnutls", "all", "Ciphers", value=["B", "A"]), "gnutls.all.Ciphers: not sorted"),
    ("gnutls-empty-section", "off", set_path("gnutls", "system", "Groups", value=[]), "gnutls.system.Groups: empty"),
    ("ssh-key-missing", "off", drop_path("openssh", "server_effective", "macs"), "openssh.server_effective: keys"),
    ("ssh-list-with-blank", "off", set_path("openssh", "supported", "kex", value=["a", " "]),
     "openssh.supported.kex: not a list of non-empty strings"),
    ("ssh-supported-unsorted", "off", set_path("openssh", "supported", "kex", value=["b", "a"]),
     "openssh.supported.kex: not sorted"),
    ("ciphers-lost", "off", drop_path("openssl", "ciphers"), "openssl: lacks ['ciphers']"),
    ("ciphers-failed", "off", set_path("openssl", "ciphers", "tls12", value={"error": "no cipher suites in the output"}),
     "openssl.ciphers.tls12: not collected"),
    ("ciphers-unknown-protocol", "off", set_path("openssl", "ciphers", "tls11", value=["x"]), "openssl.ciphers: keys"),
    ("no-secp256r1", "off", set_path("openssl", "tls13_groups", value=["x25519"]), "no secp256r1"),
    ("empty-kem", "off", set_path("openssl", "algorithms", "kem", value=[]), "openssl.algorithms.kem: empty"),
    ("mode-differs", "env", set_path("meta", "fips", "mode", value="off"), "meta.fips.mode"),
    ("kernel-flag-differs", "off", set_path("meta", "fips", "kernel_fips_enabled", value="1"),
     "kernel_fips_enabled"),
    ("schema", "off", set_path("meta", "schema", value=2), "meta.schema"),
    ("library-state-lost", "off", drop_path("meta", "fips", "libraries"), "meta.fips: no libraries"),
    ("library-unknown", "off", set_path("meta", "fips", "libraries", "curl", value=False), "meta.fips.libraries: keys"),
    ("library-state-not-a-boolean", "off", set_path("meta", "fips", "libraries", "gnutls", value="no"),
     "meta.fips.libraries.gnutls: 'no'"),
    ("library-failed", "off", set_path("meta", "fips", "libraries", "openssl", value={"rc": 1, "cmd": "x", "stderr": ""}),
     "meta.fips.libraries.openssl: not collected"),
    ("library-without-a-required-tool", "off", set_path("meta", "fips", "libraries", "openssl", value={"missing": "openssl"}),
     "meta.fips.libraries.openssl: not collected"),
    ("packages-not-versions", "off", set_path("meta", "packages", "openssl-3", value="none"), "meta.packages"),
    ("proc-crypto-fips-field-outside-kernel-mode", "off",
     set_path("proc_crypto", "aes [aes-generic]", "fips", value="yes"), "fips field present"),
    ("proc-crypto-fips-field-missing-in-kernel-mode", "kernel",
     drop_path("proc_crypto", "aes [aes-generic]", "fips"), "fips field missing"),
    ("proc-crypto-key", "off", set_path("proc_crypto", "aes", value={}), "is not 'name [driver]'"),
    ("kernel-log-unreadable", "kernel", set_path("kernel_fips_disabled", value={"error": "no boot banner"}),
     "kernel_fips_disabled: not collected"),
    ("kernel-disabled-nothing", "kernel", set_path("kernel_fips_disabled", value=[]), "kernel_fips_disabled: empty"),
    ("disabled-outside-kernel-mode", "env", set_path("kernel_fips_disabled", value=["md5"]),
     "only the FIPS kernel disables algorithms"),
    ("policy-with-blank", "off", set_path("crypto_policies", "policy", value="DEFAULT:X Y"), "crypto_policies.policy"),
    ("backend-hash", "off", set_path("crypto_policies", "backends", "gnutls.config", "sha256", value="abc"), "sha256"),
    ("postfix-parameter-lost", "off", drop_path("postfix", "effective", "tls_config_name"), "postfix.effective: keys"),
    ("postfix-template", "off", set_path("postfix", "defaults", "tls_config_name", value=None), "not a string"),
    ("stunnel-fips-value", "off", set_path("stunnel", "fips", value="maybe"), "stunnel.fips"),
    ("stunnel-without-curves", "off", drop_path("stunnel", "curves"), "stunnel: lacks"),
    ("section-lost", "off", drop_path("proc_crypto"), "proc_crypto: no such section"),
]


@pytest.mark.parametrize("mode, change, problem", [b[1:] for b in BAD_FINGERPRINTS], ids=[b[0] for b in BAD_FINGERPRINTS])
def test_fingerprint_problems_finds(mode, change, problem):
    problems = validate.fingerprint_problems(with_change(mode, change), mode)
    assert any(problem in p for p in problems), f"{problem!r} not in {problems}"


def test_fingerprint_problems_names_one_problem_once():
    # A failed command is one problem, not one per check that needs its output
    problems = validate.fingerprint_problems(with_change("off", set_path("openssl", "providers", value={"rc": 1})), "off")
    assert problems == ["openssl.providers: not collected: {'rc': 1}"]


def test_fingerprint_problems_is_not_fooled_by_the_types():
    assert validate.fingerprint_problems([], "off") == ["the fingerprint is a list, not an object"]
    problems = validate.fingerprint_problems(with_change("off", set_path("gnutls", value=[1])), "off")
    assert problems == ["gnutls: not an object: [1]"]


# ---------------------------------------------------------------- the FIPS mode of each library

# Real output, from Tumbleweed (OpenSSL 3.5.3, GnuTLS 3.8.13) and Leap 16.0 (NSS 3.125)
OPENSSL_MD5_REFUSED = ("Error setting digest\n80B7F3E9DC7F0000:error:0308010C:digital envelope routines:"
                       "inner_evp_generic_fetch:unsupported:crypto/evp/evp_fetch.c:375:Global default library "
                       "context, Algorithm (MD5 : 99), Properties ()\n")


def fake_run(monkeypatch, *answers):
    """Make run() give the answers in turn, and return the commands that it got."""
    calls, queue = [], list(answers)

    def run(cmd, **kw):
        calls.append(cmd)
        return queue.pop(0)

    monkeypatch.setattr(collect, "run", run)
    monkeypatch.setattr(collect, "tool", lambda name, **kw: "/usr/bin/" + name)
    return calls


def failure(rc, text):
    return {"rc": rc, "cmd": "cmd", "stderr": text.strip()}


def test_openssl_in_fips(monkeypatch):
    calls = fake_run(monkeypatch, "MD5(/dev/null)= d41d8cd98f00b204e9800998ecf8427e\n", failure(1, OPENSSL_MD5_REFUSED),
                     failure(1, "Error: unknown option"), {"missing": "openssl"})
    assert collect.openssl_in_fips() is False  # FIPS off: MD5 works
    assert collect.openssl_in_fips() is True  # the FIPS provider has no MD5
    assert collect.openssl_in_fips() == failure(1, "Error: unknown option")  # another failure is not an answer
    assert collect.openssl_in_fips() == {"missing": "openssl"}
    assert calls[0] == ["openssl", "dgst", "-md5", os.devnull]


def test_gnutls_in_fips(monkeypatch):
    fake_run(monkeypatch, failure(1, "library is NOT in FIPS140-3 mode\n"), "library is in FIPS140-3 mode\n",
             "library is in FIPS140-2 mode\n", "unexpected\n", failure(2, "gnutls-cli: unknown option"),
             {"missing": "gnutls-cli"})
    assert collect.gnutls_in_fips() is False  # it exits 1 when FIPS is off: the answer is in the failure
    assert collect.gnutls_in_fips() is True
    assert collect.gnutls_in_fips() is True  # SLE 15 may say FIPS140-2
    assert "error" in collect.gnutls_in_fips()
    assert collect.gnutls_in_fips()["rc"] == 2
    assert collect.gnutls_in_fips() == {"missing": "gnutls-cli"}


def test_libgcrypt_in_fips(monkeypatch):
    calls = fake_run(monkeypatch, "off\n", "fips\n", "missing\n", failure(134, "Fatal error: FIPS self-test failed"),
                     "what\n")
    assert collect.libgcrypt_in_fips() is False
    assert collect.libgcrypt_in_fips() is True
    assert collect.libgcrypt_in_fips() == {"missing": "libgcrypt.so.20"}
    assert collect.libgcrypt_in_fips()["rc"] == 134  # abort() in the child does not stop the collector
    assert "error" in collect.libgcrypt_in_fips()
    assert calls[0][:3] == [sys.executable, "-I", "-c"]


def test_libgcrypt_probe_runs():
    # The program that the child runs, with the real run(): either answer or "not installed" is right
    answer = collect.libgcrypt_in_fips()
    assert answer in (True, False) or answer == {"missing": "libgcrypt.so.20"}, answer


def test_nss_in_fips(monkeypatch):
    calls = fake_run(monkeypatch, "", failure(11, "FIPS mode disabled."), "", "FIPS mode enabled.\n", failure(1, "bad db"),
                     "", "unexpected\n")
    assert collect.nss_in_fips() is False  # modutil exits 11 when FIPS is off
    assert collect.nss_in_fips() is True
    assert collect.nss_in_fips() == failure(1, "bad db")  # the database was not created
    assert "error" in collect.nss_in_fips()
    assert [c[0] for c in calls[:2]] == ["certutil", "modutil"] and calls[1][-2:] == ["-chkfips", "true"]
    assert calls[0][calls[0].index("-d") + 1] == calls[1][calls[1].index("-dbdir") + 1]  # the same temporary database
    monkeypatch.setattr(collect, "tool", lambda name, **kw: None)
    assert collect.nss_in_fips() == {"missing": "modutil"}


def test_fips_libraries_are_collected_in_meta(monkeypatch):
    for name in ("openssl", "gnutls", "libgcrypt", "nss"):
        monkeypatch.setattr(collect, f"{name}_in_fips", lambda name=name: name == "nss")
    assert collect.collect_fips_libraries() == {"openssl": False, "gnutls": False, "libgcrypt": False, "nss": True}
    assert set(collect.collect_fips_libraries()) == set(validate.FIPS_LIBRARIES)


# ---------------------------------------------------------------- the TLS cipher suites of OpenSSL

CIPHERS_OFF = "openssl ciphers -s -tls1_{} | Leap 16.0, FIPS off"
CIPHERS_KERNEL = "openssl ciphers -s -tls1_{} | Leap 16.0, FIPS kernel"


def ciphers(template):
    return {key: collect.colon_list(fixture(template.format(n)), "cipher suites") for key, n in (("tls13", 3), ("tls12", 2))}


def test_ciphers_keep_the_order_of_preference():
    off, kernel = ciphers(CIPHERS_OFF), ciphers(CIPHERS_KERNEL)
    assert off["tls13"] == ["TLS_AES_256_GCM_SHA384", "TLS_CHACHA20_POLY1305_SHA256", "TLS_AES_128_GCM_SHA256",
                            "TLS_AES_128_CCM_SHA256"]
    assert kernel["tls13"] == ["TLS_AES_256_GCM_SHA384", "TLS_AES_128_GCM_SHA256", "TLS_AES_128_CCM_SHA256"]
    assert (len(off["tls12"]), len(kernel["tls12"])) == (31, 20)
    assert off["tls12"][:3] == ["ECDHE-ECDSA-AES256-GCM-SHA384", "ECDHE-RSA-AES256-GCM-SHA384",
                                "ECDHE-ECDSA-CHACHA20-POLY1305"]
    # What FIPS mode and the FIPS policy remove leaves the others in the same order
    kept = [x for x in off["tls12"] if x in kernel["tls12"]]
    assert kept == kernel["tls12"]


def tree(ciphers_by_protocol):
    return {"openssl": {"ciphers": ciphers_by_protocol}}


def diff_lines(old, new):
    lines = []
    diff.walk(old, new, "", lines)
    return lines


def test_ciphers_diff_is_covered_by_the_approvals():
    with open(os.path.join(HERE, "approvals.json"), encoding="utf-8") as f:
        approvals = json.load(f)
    lines = diff_lines(tree(ciphers(CIPHERS_OFF)), tree(ciphers(CIPHERS_KERNEL)))
    removed = [value for op, _, value in lines if op == "-"]
    assert len(removed) == 1 + 3 + 8  # ChaCha20 for TLS 1.3, then three TLS 1.2 suites, then eight RSA key transport
    assert all(op == "-" for op, _, _ in lines)  # no suite is added, none is reordered
    unapproved = [line for line in lines if not diff.approving(line, approvals, "fips_off-vs-fips_kernel")]
    assert not unapproved, unapproved


def test_ciphers_diff_reports_a_reorder():
    suites = ["TLS_AES_256_GCM_SHA384", "TLS_AES_128_GCM_SHA256", "TLS_AES_128_CCM_SHA256"]
    lines = diff_lines(tree({"tls13": suites}), tree({"tls13": suites[:1] + suites[:0:-1]}))
    assert [(op, path) for op, path, _ in lines] == [("~", "openssl.ciphers.tls13")]
    assert diff_lines(tree({"tls13": suites}), tree({"tls13": suites})) == []


def ordered_diff(old, new):
    return diff_lines({"gnutls": {"normal": {"Ciphers": old}}}, {"gnutls": {"normal": {"Ciphers": new}}})


def test_diff_compares_the_order_of_the_common_items():
    path = "gnutls.normal.Ciphers"
    # Removing an item leaves the order of the others alone: only the removal is reported
    assert ordered_diff(["a", "b", "c", "d"], ["a", "c", "d"]) == [("-", path, "b")]
    # The same list, reordered
    assert ordered_diff(["a", "b", "c"], ["a", "c", "b"]) == [
        ("~", path, "order of the common items, first difference at 1: b -> c")]
    # Items removed and added, and the others reordered: the reorder must not hide behind them
    lines = ordered_diff(["a", "b", "c", "d"], ["a", "d", "c", "e"])
    assert ("~", path, "order of the common items, first difference at 1: b -> d") not in lines  # b is gone
    assert ("~", path, "order of the common items, first difference at 1: c -> d") in lines
    assert {("-", path, "b"), ("+", path, "e")} <= set(lines)
    # A new first item is reported when the order of the others did not change
    assert ordered_diff(["a", "b", "c"], ["b", "c"]) == [("-", path, "a"), ("~", path, "first: a -> b")]
    assert ordered_diff(["a", "b"], ["a", "b"]) == []


def test_diff_does_not_compare_the_order_of_other_lists():
    lines = diff_lines({"openssh": {"supported": {"kex": ["a", "b"]}}}, {"openssh": {"supported": {"kex": ["b", "a"]}}})
    assert lines == []  # ssh -Q is sorted: only the sets matter


def test_gnutls_normal_ciphers_diff_is_approved():
    # gnutls-cli --priority NORMAL --list, FIPS off and in env or kernel mode (Leap 16.0 and 16.1, Tumbleweed)
    off = ["AES-256-GCM", "CHACHA20-POLY1305", "AES-256-CCM", "AES-256-CBC", "AES-128-GCM", "AES-128-CCM", "AES-128-CBC"]
    fips = ["AES-256-GCM", "AES-256-CCM", "AES-256-CBC", "AES-128-GCM", "AES-128-CBC", "AES-128-CCM"]
    with open(os.path.join(HERE, "approvals.json"), encoding="utf-8") as f:
        approvals = json.load(f)
    lines = ordered_diff(off, fips)
    assert [op for op, _, _ in lines] == ["-", "~"]
    for scope in ("fips_off-vs-fips_env", "fips_off-vs-fips_kernel"):
        assert all(diff.approving(line, approvals, scope) for line in lines), scope


# ---------------------------------------------------------------- the approval file and the exit status of diff.py

def test_approvals_file_is_valid():
    with open(os.path.join(HERE, "approvals.json"), encoding="utf-8") as f:
        assert diff.approval_problems(json.load(f)) == []


GOOD_APPROVAL = {"scope": "fips_off-vs-fips_*", "path": "a.b", "op": "-", "value": ["x", "y*"], "reason": "why", "ref": "bsc#1"}


@pytest.mark.parametrize("change, problem", [
    (lambda a: a.update(valeu="x"), "unknown key(s) ['valeu']"),
    (lambda a: a.update(required=False), "required must be true, or left out"),
    (lambda a: a.update(required="yes"), "required must be true, or left out"),
    (lambda a: a.update(required=True, op="*"), "a required change needs an op"),
    (lambda a: a.update(required=True, value="x*"), "a required change needs an op"),
    (lambda a: a.update(required=True, path="a.[b]"), "a required change needs an op"),
    (lambda a: a.update(required=True, value=["x"]), "a required change needs an op"),
    (lambda a: (a.pop("value"), a.update(required=True)), "a required change needs an op"),
    (lambda a: a.pop("reason"), "no reason"),
    (lambda a: a.update(reason="  "), "no reason"),
    (lambda a: a.pop("path"), "no path"),
    (lambda a: a.update(path=[]), "path must be a pattern or a list of patterns"),
    (lambda a: a.update(path=["a", 3]), "path must be a pattern or a list of patterns"),
    (lambda a: a.update(value=""), "value must be a pattern or a list of patterns"),
    (lambda a: a.update(value=None), "value must be a pattern or a list of patterns"),
    (lambda a: a.update(scope=5), "scope must be a pattern or a list of patterns"),
    (lambda a: a.update(op="add"), "op 'add' must be one of"),
    (lambda a: a.update(ref="bsc1290605"), "ref 'bsc1290605' must look like"),
    (lambda a: a.update(ref=1290605), "must look like"),
], ids=["misspelt-key", "required-false", "required-text", "required-any-op", "required-glob-value",
        "required-glob-path", "required-list", "required-no-value", "no-reason", "blank-reason", "no-path", "empty-path-list", "path-list-not-text",
        "empty-value", "null-value", "scope-not-text", "bad-op", "bad-ref", "ref-not-text"])
def test_approval_problems(change, problem):
    assert diff.approval_problems([dict(GOOD_APPROVAL)]) == []
    approval = dict(GOOD_APPROVAL)
    change(approval)
    problems = diff.approval_problems([approval])
    assert len(problems) == 1 and problem in problems[0], problems


def test_approval_problems_of_other_shapes():
    assert diff.approval_problems({"path": "x"}) == ["the file must hold a list of approvals"]
    assert diff.approval_problems(["x"]) == ["approval 1: not an object"]
    assert diff.approval_problems([]) == []


def run_diff(tmp_path, old, new, approvals=None):
    import subprocess
    files = []
    for name, doc in (("old", old), ("new", new), ("approvals", approvals)):
        path = tmp_path / f"{name}.json"
        path.write_text(doc if isinstance(doc, str) else json.dumps(doc))
        files.append(str(path))
    cmd = [sys.executable, "-I", os.path.join(HERE, "diff.py"), files[0], files[1]]
    if approvals is not None:
        cmd += ["--approved", files[2], "--scope", "fips_off-vs-fips_kernel"]
    return subprocess.run(cmd, capture_output=True, text=True)


def test_diff_exit_status(tmp_path):
    old, new = {"a": {"b": ["x", "y"]}}, {"a": {"b": ["x"]}}
    approval = {"scope": "fips_off-vs-fips_*", "path": "a.b", "op": "-", "value": "y", "reason": "gone"}
    assert run_diff(tmp_path, old, old).returncode == 0
    unapproved = run_diff(tmp_path, old, new)
    assert unapproved.returncode == 1 and unapproved.stdout == "- a.b: y\n"
    assert run_diff(tmp_path, old, new, [approval]).returncode == 0
    # A misspelt key would approve every value: refuse the file
    bad = run_diff(tmp_path, old, new, [{**approval, "valeu": "y", "value": None}])
    assert bad.returncode == 2 and "approval 1 (a.b)" in bad.stderr and bad.stdout == ""


def test_diff_crash_is_not_an_unapproved_change(tmp_path):
    # Exit status 1 means "unapproved changes": a crash must not use it
    for old in ("not json", {"results": [{}]}):  # a file that is not JSON, a matrix entry without its keys
        result = run_diff(tmp_path, old, {})
        assert result.returncode == 2, (result.returncode, result.stderr)
        assert result.stderr.startswith("diff.py failed: ") and "Traceback" not in result.stderr, result.stderr
        assert result.stdout == ""
    assert run_diff(tmp_path, {}, {}).returncode == 0


# ---------------------------------------------------------------- what the approvals approve

def approved(op, path, value, scope="fips_off-vs-fips_kernel"):
    with open(os.path.join(HERE, "approvals.json"), encoding="utf-8") as f:
        return bool(diff.approving((op, path, value), json.load(f), scope))


@pytest.mark.parametrize("line, is_approved", [
    # providers: only the two that FIPS mode loads
    (("+", "openssl.providers.fips", "<section>"), True),
    (("+", "openssl.providers.base", "<section>"), True),
    (("+", "openssl.providers.legacy", "<section>"), False),
    (("-", "openssl.providers.default", "<section>"), False),
    # the self-test of the SHA-384 DRBGs only
    (("~", "proc_crypto.stdrng [drbg_pr_sha384].selftest", "passed -> unknown"), True),
    (("~", "proc_crypto.stdrng [drbg_nopr_hmac_sha384].selftest", "passed -> unknown"), True),
    (("~", "proc_crypto.stdrng [drbg_pr_sha256].selftest", "passed -> unknown"), False),
    (("~", "proc_crypto.sha256 [sha256-generic].selftest", "passed -> unknown"), False),
    (("~", "proc_crypto.stdrng [drbg_pr_sha384].selftest", "passed -> failed"), False),
    # GnuTLS: RSA key transport of the system priority only, not other RSA entries
    (("-", "gnutls.system.Key Exchange Algorithms", "RSA"), True),
    (("-", "gnutls.system.Key Exchange Algorithms", "ECDHE-RSA"), False),
    (("-", "gnutls.normal.Key Exchange Algorithms", "RSA"), False),
    (("-", "gnutls.all.Public Key Systems", "RSA"), False),
    (("-", "gnutls.all.PK-signatures", "SIGN-RSA-SHA256"), False),
    (("-", "gnutls.system.PK-signatures", "SIGN-RSA-SHA3-224"), True),
    (("-", "gnutls.system.PK-signatures", "SIGN-RSA-SHA256"), False),
    (("-", "gnutls.system.Groups", "GROUP-X25519"), True),
    (("-", "gnutls.normal.Groups", "GROUP-X25519"), False),
    (("-", "gnutls.system.Groups", "GROUP-SECP256R1"), False),
    (("-", "gnutls.normal.Ciphers", "CHACHA20-POLY1305"), True),
    (("-", "gnutls.system.Ciphers", "AES-256-GCM"), False),
    (("-", "gnutls.system.MACs", "CHACHA20-POLY1305"), False),
])
def test_approvals_are_as_narrow_as_the_data(line, is_approved):
    assert approved(*line) is is_approved


# ---------------------------------------------------------------- kernel_fips_disabled and /proc/crypto

def proc_crypto_fp(entries, disabled):
    return {"proc_crypto": {key: {"fips": fips} for key, fips in entries.items()}, "kernel_fips_disabled": disabled}


def test_unreported_disabled():
    entries = {"md5 [md5-generic]": "no", "__ecb(aes) [cryptd(__ecb-aes-aesni)]": "no", "sha256 [sha256-generic]": "yes",
               "ecb(aes) [ecb(aes-generic)]": "no"}
    assert validate.unreported_disabled(proc_crypto_fp(entries, ["md5", "ecb(aes)"])) == []  # __ecb(aes) counts as ecb(aes)
    assert validate.unreported_disabled(proc_crypto_fp(entries, ["md5"])) == ["ecb(aes)"]
    # The other direction does not hold: an algorithm can be disabled and have a fips: yes entry
    assert validate.unreported_disabled(proc_crypto_fp(entries, ["md5", "ecb(aes)", "sha256", "ghash"])) == []


REQUIRED = {"scope": "fips_off-vs-fips_*", "path": "a.b", "op": "-", "value": "y", "reason": "must go", "required": True}


def test_required_approval_is_valid_and_satisfied(tmp_path):
    assert diff.approval_problems([REQUIRED]) == []
    old, new = {"a": {"b": ["x", "y"]}}, {"a": {"b": ["x"]}}
    result = run_diff(tmp_path, old, new, [REQUIRED])
    assert result.returncode == 0 and result.stdout == ""
    assert "0 required missing" in result.stderr


def test_required_change_that_does_not_happen_fails(tmp_path):
    same = {"a": {"b": ["x", "y"]}}
    result = run_diff(tmp_path, same, same, [REQUIRED])
    assert result.returncode == 1
    assert result.stdout == "! missing required change: - a.b: y (must go)\n"
    assert "1 required missing" in result.stderr
    # another change on the same list does not do: the line must be the required one
    result = run_diff(tmp_path, {"a": {"b": ["x", "y", "z"]}}, {"a": {"b": ["x", "y"]}}, [REQUIRED])
    assert result.returncode == 1 and "! missing required change: - a.b: y" in result.stdout


def test_required_change_applies_only_in_its_scope(tmp_path):
    same = {"a": {"b": ["x", "y"]}}
    other = {**REQUIRED, "scope": "16.0-vs-16.1"}  # run_diff uses the scope fips_off-vs-fips_kernel
    assert run_diff(tmp_path, same, same, [other]).returncode == 0


def test_required_change_is_not_asked_without_a_scope(tmp_path):
    import subprocess
    same = tmp_path / "same.json"
    same.write_text('{"a": {"b": ["x", "y"]}}')
    approvals = tmp_path / "approvals.json"
    approvals.write_text(json.dumps([REQUIRED]))
    cmd = [sys.executable, "-I", os.path.join(HERE, "diff.py"), str(same), str(same), "--approved", str(approvals)]
    assert subprocess.run(cmd, capture_output=True, text=True).returncode == 0  # a diff of 16.0 and 16.1, for instance


def test_required_change_without_a_scope_key_is_not_asked_without_a_scope(tmp_path):
    import subprocess
    same = tmp_path / "same.json"
    same.write_text('{"a": {"b": ["x", "y"]}}')
    approvals = tmp_path / "approvals.json"
    approvals.write_text(json.dumps([{k: v for k, v in REQUIRED.items() if k != "scope"}]))
    cmd = [sys.executable, "-I", os.path.join(HERE, "diff.py"), str(same), str(same), "--approved", str(approvals)]
    result = subprocess.run(cmd, capture_output=True, text=True)
    assert result.returncode == 0 and "missing required" not in result.stdout
    # With a scope it is asked, also when the approval has no scope of its own
    result = subprocess.run(cmd + ["--scope", "fips_off-vs-fips_kernel"], capture_output=True, text=True)
    assert result.returncode == 1 and "! missing required change" in result.stdout


def test_required_changes_of_the_repository():
    with open(os.path.join(HERE, "approvals.json"), encoding="utf-8") as f:
        required = [a for a in json.load(f) if a.get("required")]
    # Every FIPS mode must change OpenSSL, and OpenSSH. The kernel one is only for the kernel
    assert {a["path"] for a in required if a["scope"] == "fips_off-vs-fips_*"} == {
        "openssl.providers.fips", "openssl.algorithms.cipher", "openssl.ciphers.tls13", "openssh.supported.cipher"}
    assert [a["path"] for a in required if a["scope"] == "fips_off-vs-fips_kernel"] == ["kernel_fips_disabled"]
    assert all(approved(a["op"], a["path"], a["value"], a["scope"].replace("*", "kernel")) for a in required)
