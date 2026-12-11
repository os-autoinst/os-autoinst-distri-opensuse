"""Unit tests for the parsers, with real command output from fixtures.json.

The tests need no root, no crypto tools and no FIPS mode:

    python3 -m pytest parsers_test.py
"""

import json
import os
import sys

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
