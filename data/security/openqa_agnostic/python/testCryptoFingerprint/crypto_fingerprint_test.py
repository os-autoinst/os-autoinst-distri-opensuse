"""Crypto fingerprint and PQC default-negotiation tests.

Runs collect.py and probe_pqc.py once per session, stores the results in
$CFP_STATE_DIR/<label>/ (default /var/lib/crypto-fingerprint), where the
label is the FIPS mode (fips_off, fips_kernel, fips_env). The directory
survives reboots, so a later run in another FIPS mode can diff against it.

- test_fingerprint_collected: the collector ran, no command failed, and the
  fingerprint has the shape that validate.py checks. A diff cannot see a
  collector that is wrong in both snapshots
- test_baseline_sound: the same check for the fips_off snapshot
- test_library_fips_mode[lib]: each library says that it is in FIPS mode, in
  the FIPS modes, and that it is not with FIPS off. The environment and the
  kernel flag can be ignored by a library, and a diff would not show it
- test_probe_errors: no probe step raised
- test_expectations_defined: expected.json has a section for this FIPS mode
- test_pair_names, test_probed_pairs_listed: expected.json, PAIRS and the
  probe agree on the pair names, so that no expectation is silently unused
- test_pqc_default[pair]: the pair negotiated a PQC group when expected.json
  says so for this FIPS mode; known gaps are xfail, other pairs are recorded.
  A pair whose handshake did not finish is a failed probe. A probe that fails
  with an output (of the client or of the server) listed in known_probe_failures
  is xfail.
  A known gap that negotiates PQC passes and is listed in known_gaps_fixed.txt
- test_kernel_algorithms_kept: in FIPS kernel mode, no /proc/crypto algorithm
  is gone unless the kernel reports it disabled due to FIPS
- test_kernel_disabled_algorithms_listed: in FIPS kernel mode, every algorithm
  that /proc/crypto marks fips: no is in kernel_fips_disabled
- test_fips_diff: with FIPS on, diff against the fips_off snapshot and fail
  on changes that approvals.json does not cover, and on a change that it
  requires and the diff does not have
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
import validate  # noqa: E402
from validate import fingerprint_problems  # noqa: E402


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
GAPS_FIXED = os.path.join(OUT, "known_gaps_fixed.txt")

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


def baseline():
    """The fips_off snapshot to compare with, or skip."""
    if MODE == "off":
        pytest.skip("FIPS is off: nothing to compare against yet")
    base = os.path.join(STATE_DIR, "fips_off", "fingerprint.json")
    if not os.path.exists(base):
        pytest.skip("no fips_off snapshot on this system")
    return base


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
    if p.returncode:
        pytest.fail(f"collect.py failed: {p.stderr[-2000:]}", pytrace=False)
    with open(path) as f:
        return json.load(f)


@pytest.fixture(scope="session")
def matrix():
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, "pqc_matrix.json")
    if os.path.exists(GAPS_FIXED):
        os.remove(GAPS_FIXED)
    p = run_tool([os.path.join(HERE, "probe_pqc.py"), "--no-netns", "-o", path,
                  "--md", os.path.join(OUT, "pqc_matrix.md")], timeout=900)
    if p.returncode:
        pytest.fail(f"probe_pqc.py failed: {p.stderr[-2000:]}", pytrace=False)
    with open(path) as f:
        doc = json.load(f)
    return {f"{r['proto']}: {r['client']} -> {r['server']}": r for r in doc["results"]}


def problems_text(problems):
    return f"{len(problems)} problem(s):\n" + "\n".join(problems[:40])


def test_fingerprint_collected(fingerprint):
    # A failed command, or a parser that takes a header for a value, is recorded in the
    # fingerprint like any value. It is the same in the fips_off snapshot, so the diff is clean
    problems = fingerprint_problems(fingerprint, MODE)
    if problems:
        pytest.fail(problems_text(problems), pytrace=False)


def test_baseline_sound():
    # The diff is only as good as the snapshot that it compares with
    with open(baseline()) as f:
        problems = fingerprint_problems(json.load(f), "off")
    if problems:
        pytest.fail("the fips_off snapshot is not sound, " + problems_text(problems), pytrace=False)


@pytest.mark.parametrize("library", validate.FIPS_LIBRARIES)
def test_library_fips_mode(fingerprint, library):
    state = fingerprint["meta"]["fips"]["libraries"][library]
    if isinstance(state, dict) and set(state) == {"missing"}:
        pytest.skip(f"{state['missing']} is not installed")
    # Any other failure is reported by test_fingerprint_collected
    if not isinstance(state, bool):
        pytest.fail(f"{library} did not say whether it is in FIPS mode: {state}", pytrace=False)
    if state != (MODE != "off"):
        pytest.fail(f"{library} is {'' if state else 'not '}in FIPS mode, the system is in FIPS mode {MODE}", pytrace=False)


def test_probe_errors(matrix):
    # A probe step that raised is recorded under "?", so its pairs would only show as not probed
    errors = [r["note"] for r in matrix.values() if r.get("note", "").startswith("probe error")]
    if errors:
        pytest.fail("\n".join(errors), pytrace=False)


def test_expectations_defined():
    # Without them every pair would pass unchecked
    if EXPECTED is None:
        pytest.fail(f"expected.json has no expectations for FIPS mode {MODE}", pytrace=False)


def test_pair_names():
    # A misspelt pair in expected.json would never be checked
    named = set(KNOWN_PROBE_FAILURES)
    for mode in _expected["modes"].values():
        named |= set(mode["expect_pqc"]) | set(mode["known_gaps"])
    if named - set(PAIRS):
        pytest.fail(f"expected.json names pairs that PAIRS does not list: {sorted(named - set(PAIRS))}", pytrace=False)


def test_probed_pairs_listed(matrix):
    # A pair that PAIRS does not list is never tested
    unknown = sorted(k for k, r in matrix.items() if not r.get("note", "").startswith("probe error") and k not in PAIRS)
    if unknown:
        pytest.fail(f"probe_pqc.py produced pairs that PAIRS does not list: {unknown}", pytrace=False)


@pytest.mark.parametrize("pair", PAIRS, ids=[slug(p) for p in PAIRS])
def test_pqc_default(matrix, pair):
    r = matrix.get(pair)
    if r is None:
        pytest.skip("pair not probed")
    if r["negotiated"] is None:
        note = r.get("note", "")
        if "not installed" in note or "not shipped" in note:
            pytest.skip(note)
        output = r.get("client_tail", "") + "\n" + r.get("server_tail", "")
        for known in KNOWN_PROBE_FAILURES.get(pair, []):
            if re.search(known["match"], output):
                pytest.xfail(f"known bug: {known['reason']}")
        pytest.fail(f"probe failed: {note}\n--- client ---\n{r.get('client_tail', '')[-700:]}"
                    f"\n--- server ---\n{r.get('server_tail', '')[-700:]}", pytrace=False)
    print(f"{pair}: {r['negotiated']} (pqc={r['pqc']})")
    if EXPECTED is None:
        pytest.skip(f"no expectations for FIPS mode {MODE}: see test_expectations_defined")
    if pair not in EXPECTED["expect_pqc"]:
        return
    gaps = EXPECTED["known_gaps"].get(pair, {})
    ver = version_id()
    reason = gaps.get("*") or next((why for pfx, why in gaps.items() if ver.startswith(pfx)), None)
    if r["pqc"]:
        if reason:
            # Not a failure: the update that fixes the gap must not turn red
            with open(GAPS_FIXED, "a") as f:
                f.write(f"{pair}: negotiated {r['negotiated']}; remove the known gap: {reason}\n")
        return
    if reason:
        pytest.xfail(f"{r['negotiated']}: known gap: {reason}")
    pytest.fail(f"negotiated {r['negotiated']}, expected a post-quantum group (FIPS mode {MODE})", pytrace=False)


def test_kernel_algorithms_kept(fingerprint):
    # approvals.json accepts any change of /proc/crypto drivers, because they
    # depend on the CPU; the algorithm names must stay. Internal cryptd
    # helpers (__ecb(aes)) go with the algorithm they implement
    base = baseline()
    if MODE != "kernel":
        # Those approvals are kernel mode only: test_fips_diff fails on any change
        pytest.skip(f"FIPS {MODE} mode does not change the kernel")
    with open(base) as f:
        off = json.load(f)
    disabled = fingerprint["kernel_fips_disabled"]
    if not isinstance(disabled, list):
        pytest.fail(f"kernel_fips_disabled was not collected: {disabled}", pytrace=False)

    def names(fp):
        return {key.split(" [", 1)[0] for key in fp["proc_crypto"]}

    lost = sorted(n for n in names(off) - names(fingerprint) if n.lstrip("_") not in disabled)
    if lost:
        pytest.fail(f"/proc/crypto lost algorithms the kernel does not report as disabled due to FIPS: {lost}",
                    pytrace=False)


def test_kernel_disabled_algorithms_listed(fingerprint):
    if MODE != "kernel":
        pytest.skip(f"FIPS {MODE} mode does not change the kernel")
    unreported = validate.unreported_disabled(fingerprint)
    if unreported:
        pytest.fail(f"/proc/crypto marks these fips: no, but the kernel log has no 'disabled due to FIPS' for them "
                    f"(is the log complete?): {unreported}", pytrace=False)


def test_fips_diff(fingerprint):
    base = baseline()
    p = run_tool([os.path.join(HERE, "diff.py"), base, os.path.join(OUT, "fingerprint.json"),
                  "--approved", os.path.join(HERE, "approvals.json"), "--scope", f"fips_off-vs-{LABEL}", "--all"],
                 timeout=120)
    # The uploaded diff keeps the approved lines, each with its reason
    with open(os.path.join(OUT, "fips_diff.txt"), "w") as f:
        f.write(p.stdout)
    # Exit status 1 is "unapproved changes". Any other failure of diff.py, such as a bad approvals.json, is 2
    if p.returncode not in (0, 1):
        pytest.fail(f"diff.py failed (exit status {p.returncode}):\n{p.stderr.strip()}", pytrace=False)
    print(p.stderr.strip())
    # Other "!" lines are notes, such as a known-bug approval that matched nothing
    lines = [line for line in p.stdout.splitlines() if "  [approved: " not in line
             and (not line.startswith("! ") or line.startswith("! missing required change"))]
    if p.returncode:
        pytest.fail(f"{len(lines)} unapproved or missing change(s) FIPS off -> {MODE}:\n" + "\n".join(lines[:60]),
                    pytrace=False)
