"""The rules that turn a row of the PQC matrix into a pass, an xfail or a failure.

expected.json says, per FIPS mode, which pairs must negotiate a post-quantum
group, and which known bug explains a pair that does not. The pytest suite
uses these functions, and parsers_test.py checks expected.json with them.
"""

import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)  # -I drops the script directory from sys.path
from probe_pqc import is_pqc  # noqa: E402

# ML-KEM is the approved post-quantum KEM in FIPS mode. sntrup761, the Kyber
# drafts, FrodoKEM, HQC and BIKE are not, and they must not make a FIPS pair pass
APPROVED_PQC = re.compile(r"mlkem|ml-kem", re.I)
VERSION = re.compile(r"^(\*|\d+(\.\d+)*)$")
# openQA shows a known bug as a soft failure, and needs the reference of the bug for it
REFERENCE = re.compile(r"\b(?:bsc|poo|jsc)#\d+\b")
ARCHES = {"x86_64", "aarch64", "s390x", "ppc64le"}


def pqc_expected(mode, row):
    """Whether the row is the post-quantum result that the FIPS mode requires:
    any post-quantum group with FIPS off, an ML-KEM one with FIPS on."""
    if mode == "off":
        return bool(row["pqc"])
    return bool(row["negotiated"] and APPROVED_PQC.search(row["negotiated"]))


def known_gap(gaps, version):
    """The known gap of a pair for a VERSION_ID, or None. A key matches that
    version and its minor versions (16 matches 16.0), and "*" matches every
    version. The most specific key wins: 16.0 beats 16, and any version beats "*"."""
    # The most specific key first: 16.0 before 16, and "*" last
    for key, gap in sorted(gaps.items(), key=lambda item: (item[0] == "*", -len(item[0]))):
        if matches_version(key, version):
            return gap
    return None


def matches_version(key, version):
    return key == "*" or version == key or version.startswith(key + ".")


def applicable_failures(failures, arch, version):
    """The known probe failures or kernel losses that occur on this machine
    (platform.machine()) and this VERSION_ID. An entry without arch or version
    is for every one."""
    return [f for f in failures if ("arch" not in f or arch in f["arch"])
            and ("version" not in f or any(matches_version(v, version) for v in f["version"]))]


def explain_losses(lost, known):
    """The /proc/crypto names in lost that no known kernel loss lists, and the
    reasons of the entries that list the others. An internal __name counts as name."""
    unexplained, reasons = [], []
    for name in lost:
        entries = [k for k in known if name.lstrip("_") in k["algorithms"]]
        if not entries:
            unexplained.append(name)
        reasons += [k["reason"] for k in entries if k["reason"] not in reasons]
    return unexplained, reasons


def is_text(x):
    return isinstance(x, str) and bool(x.strip())


def reason_problems(where, reason):
    if not is_text(reason) or not REFERENCE.search(reason):
        return [f"{where}: the reason needs a reference such as bsc#1288234 or poo#211221"]
    return []


def gap_problems(where, gap):
    if not isinstance(gap, dict) or set(gap) != {"negotiated", "reason"}:
        return [f"{where}: needs exactly the keys negotiated and reason"]
    problems = []
    results = gap["negotiated"]
    if not isinstance(results, list) or not results or not all(is_text(x) for x in results):
        problems.append(f"{where}: negotiated is a list of the classical results that the pair has")
    elif any(is_pqc(x) for x in results):
        problems.append(f"{where}: a post-quantum result is not a gap")
    problems += reason_problems(where, gap["reason"])
    return problems


def failure_problems(where, known):
    if not isinstance(known, dict) or not {"match", "reason"} <= set(known) <= {"match", "reason", "arch", "version"}:
        return [f"{where}: needs the keys match and reason, and arch or version if it is not on every system"]
    problems = []
    try:
        re.compile(known["match"])
    except (re.error, TypeError):
        problems.append(f"{where}: match is not a regular expression")
    return problems + reason_problems(where, known["reason"]) + scope_problems(where, known)


def kernel_loss_problems(where, known):
    keys = {"algorithms", "reason"}
    if not isinstance(known, dict) or not keys <= set(known) <= keys | {"arch", "version"}:
        return [f"{where}: needs the keys algorithms and reason, and arch or version if it is not on every system"]
    problems = []
    names = known["algorithms"]
    # The test compares the names without the __ of the internal helpers
    if not isinstance(names, list) or not names or not all(is_text(n) and not n.startswith("_") for n in names):
        problems.append(f"{where}: algorithms is a list of /proc/crypto names without the __ prefix, such as gcm(aes)")
    return problems + reason_problems(where, known["reason"]) + scope_problems(where, known)


def scope_problems(where, known):
    problems = []
    arch = known.get("arch", [])
    if not isinstance(arch, list) or not set(arch) <= ARCHES or ("arch" in known and not arch):
        problems.append(f"{where}: arch is a list of {sorted(ARCHES)}")
    versions = known.get("version", [])
    if not isinstance(versions, list) or ("version" in known and not versions) \
            or not all(isinstance(v, str) and VERSION.match(v) and v != "*" for v in versions):
        problems.append(f"{where}: version is a list of VERSION_IDs such as 16.1")
    return problems


def expected_problems(doc, pairs):
    """What is wrong in the document expected.json: pairs that nobody probes,
    a known gap without an expectation or without its classical result, and
    entries that are not of the form that the test reads."""
    problems = []
    modes = doc.get("modes")
    if not isinstance(modes, dict) or not modes:
        return ["modes: no FIPS mode"]
    for mode, section in modes.items():
        expect = section.get("expect_pqc")
        gaps = section.get("known_gaps")
        if not isinstance(expect, list) or not isinstance(gaps, dict):
            problems.append(f"modes.{mode}: needs expect_pqc (a list) and known_gaps (an object)")
            continue
        problems += [f"modes.{mode}.expect_pqc: {p!r} is listed twice" for p in sorted(set(expect)) if expect.count(p) > 1]
        for pair in expect:
            if pair not in pairs:
                problems.append(f"modes.{mode}.expect_pqc: {pair!r} is not a pair of the probe")
        for pair, by_version in gaps.items():
            if pair not in pairs:
                problems.append(f"modes.{mode}.known_gaps: {pair!r} is not a pair of the probe")
            elif pair not in expect:
                problems.append(f"modes.{mode}.known_gaps: {pair!r} is not in expect_pqc, so the gap is never used")
            if not isinstance(by_version, dict) or not by_version:
                problems.append(f"modes.{mode}.known_gaps.{pair}: needs a version (or *) for each gap")
                continue
            for version, gap in by_version.items():
                where = f"modes.{mode}.known_gaps.{pair}.{version}"
                if not VERSION.match(version):
                    problems.append(f"{where}: the key is a VERSION_ID such as 16.0, or *")
                problems += gap_problems(where, gap)
    for pair, failures in doc.get("known_probe_failures", {}).items():
        if pair not in pairs:
            problems.append(f"known_probe_failures: {pair!r} is not a pair of the probe")
        if not isinstance(failures, list):
            problems.append(f"known_probe_failures.{pair}: needs a list")
            continue
        for i, known in enumerate(failures):
            problems += failure_problems(f"known_probe_failures.{pair}[{i}]", known)
    losses = doc.get("known_kernel_losses", [])
    if not isinstance(losses, list):
        return problems + ["known_kernel_losses: needs a list"]
    for i, known in enumerate(losses):
        problems += kernel_loss_problems(f"known_kernel_losses[{i}]", known)
    return problems
