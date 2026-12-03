"""Crypto fingerprint and PQC default-negotiation tests.

Runs collect.py and probe_pqc.py once per session, stores the results in
$CFP_STATE_DIR/<label>/ (default /var/lib/crypto-fingerprint), where the
label is the FIPS mode (fips_off, fips_kernel, fips_env). The directory
survives reboots, so a later run in another FIPS mode can diff against it.

- test_fingerprint_collected: the collector ran and found the core stacks
- test_probe_errors: no probe step raised
- test_expectations_defined: expected.json has a section for this FIPS mode
- test_pqc_default[pair]: the pair negotiated a PQC group when expected.json
  says so for this FIPS mode; known gaps are xfail, other pairs are recorded.
  A probe that fails with an output listed in known_probe_failures is xfail
- test_fips_diff: with FIPS on, diff against the fips_off snapshot and fail
  on changes that approvals.json does not cover
"""

import json
import os
import re
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
STATE_DIR = os.environ.get("CFP_STATE_DIR", "/var/lib/crypto-fingerprint")
sys.path.insert(0, HERE)
from collect import fips_mode  # noqa: E402  the one definition of the FIPS mode


def version_id():
    with open("/etc/os-release") as f:
        for line in f:
            if line.startswith("VERSION_ID="):
                return line.split("=", 1)[1].strip().strip('"')
    return ""


MODE = fips_mode()
LABEL = f"fips_{MODE}"
OUT = os.path.join(STATE_DIR, LABEL)
with open(os.path.join(HERE, "expected.json")) as _f:
    _expected = json.load(_f)
EXPECTED = _expected["modes"].get(MODE)
KNOWN_PROBE_FAILURES = _expected.get("known_probe_failures", {})

# Every pair probe_pqc.py can produce: missing tools turn into skips
PAIRS = [
    "tls: openssl s_client -> openssl s_server",
    "tls: openssl s_client [no system policy] -> openssl s_server",
    "tls: curl (https) -> openssl s_server",
    "tls: python3 ssl (default context) -> openssl s_server",
    "tls: gnutls-cli -> gnutls-serv",
    "tls: gnutls-cli [--priority NORMAL] -> gnutls-serv",
    "tls: openssl s_client -> gnutls-serv",
    "tls: gnutls-cli -> openssl s_server",
    "tls: nss tstclnt -> openssl s_server",
    "tls: openssl s_client -> nss selfserv",
    "tls: openssl s_client -> stunnel (server mode)",
    "tls: stunnel (client mode) -> openssl s_server",
    "tls: go crypto/tls -> go crypto/tls",
    "tls: go crypto/tls -> openssl s_server",
    "ssh: openssh ssh -> sshd",
    "ssh: openssh ssh [-F none: upstream defaults] -> sshd",
    "ssh: curl sftp (libssh) -> sshd",
]


def slug(pair):
    return re.sub(r"_+", "_", re.sub(r"[^A-Za-z0-9]+", "_", pair.replace("->", "to"))).strip("_")


def run_tool(args, timeout):
    p = subprocess.run([sys.executable, "-I"] + args, capture_output=True, text=True, timeout=timeout, cwd=HERE)
    sys.stdout.write(p.stdout)
    sys.stderr.write(p.stderr)
    return p


@pytest.fixture(scope="session")
def fingerprint():
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, "fingerprint.json")
    p = run_tool([os.path.join(HERE, "collect.py"), "-o", path], timeout=300)
    assert p.returncode == 0, f"collect.py failed: {p.stderr[-2000:]}"
    with open(path) as f:
        return json.load(f)


@pytest.fixture(scope="session")
def matrix():
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, "pqc_matrix.json")
    p = run_tool([os.path.join(HERE, "probe_pqc.py"), "--no-netns", "-o", path,
                  "--md", os.path.join(OUT, "pqc_matrix.md")], timeout=900)
    assert p.returncode == 0, f"probe_pqc.py failed: {p.stderr[-2000:]}"
    with open(path) as f:
        doc = json.load(f)
    return {f"{r['proto']}: {r['client']} -> {r['server']}": r for r in doc["results"]}


def test_fingerprint_collected(fingerprint):
    # A collector that raised is recorded as {"error": ...}: a bug, not a missing tool
    errors = {k: v["error"] for k, v in fingerprint.items() if isinstance(v, dict) and "error" in v}
    assert not errors, f"collectors failed: {errors}"
    assert fingerprint["meta"]["fips"]["mode"] == MODE
    for section in ("openssl", "openssh"):
        assert "missing" not in fingerprint[section], f"{section}: {fingerprint[section]}"
    assert fingerprint["openssl"]["algorithms"]["kem"], "openssl lists no KEM algorithms"


def test_probe_errors(matrix):
    # A probe step that raised is recorded under "?", so its pairs would only show as not probed
    errors = [r["note"] for r in matrix.values() if r.get("note", "").startswith("probe error")]
    assert not errors, "\n".join(errors)


def test_expectations_defined():
    # Without them every pair would pass unchecked
    assert EXPECTED is not None, f"expected.json has no expectations for FIPS mode {MODE}"


@pytest.mark.parametrize("pair", PAIRS, ids=[slug(p) for p in PAIRS])
def test_pqc_default(matrix, pair):
    r = matrix.get(pair)
    if r is None:
        pytest.skip("pair not probed")
    if r["negotiated"] is None:
        note = r.get("note", "")
        if "not installed" in note or "not shipped" in note:
            pytest.skip(note)
        for known in KNOWN_PROBE_FAILURES.get(pair, []):
            if re.search(known["match"], r.get("raw_tail", "")):
                pytest.xfail(f"known bug: {known['reason']}")
        pytest.fail(f"probe failed: {note}\n{r.get('raw_tail', '')[-1500:]}")
    print(f"{pair}: {r['negotiated']} (pqc={r['pqc']})")
    if EXPECTED is None:
        pytest.skip(f"no expectations for FIPS mode {MODE}: see test_expectations_defined")
    if pair not in EXPECTED["expect_pqc"] or r["pqc"]:
        return
    gaps = EXPECTED["known_gaps"].get(pair, {})
    ver = version_id()
    reason = gaps.get("*") or next((why for pfx, why in gaps.items() if ver.startswith(pfx)), None)
    if reason:
        pytest.xfail(f"{r['negotiated']}: known gap: {reason}")
    pytest.fail(f"negotiated {r['negotiated']}, expected a post-quantum group (FIPS mode {MODE})")


def test_fips_diff(fingerprint):
    if MODE == "off":
        pytest.skip("FIPS is off: nothing to diff against yet")
    base = os.path.join(STATE_DIR, "fips_off", "fingerprint.json")
    if not os.path.exists(base):
        pytest.skip("no fips_off snapshot on this system")
    p = run_tool([os.path.join(HERE, "diff.py"), base, os.path.join(OUT, "fingerprint.json"),
                  "--approved", os.path.join(HERE, "approvals.json"), "--scope", f"fips_off-vs-{LABEL}", "--all"],
                 timeout=120)
    # The uploaded diff keeps the approved lines, each with its reason
    with open(os.path.join(OUT, "fips_diff.txt"), "w") as f:
        f.write(p.stdout)
    assert p.returncode in (0, 1), f"diff.py failed: {p.stderr}"
    print(p.stderr.strip())
    lines = [line for line in p.stdout.splitlines() if "  [approved: " not in line]
    assert p.returncode == 0, f"{len(lines)} unapproved change(s) FIPS off -> {MODE}:\n" + "\n".join(lines[:60])
