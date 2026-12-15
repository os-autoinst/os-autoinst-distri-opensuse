#!/usr/bin/env python3
"""Diff two crypto fingerprints (or PQC matrices) with an approval file.

    python3 -I diff.py OLD.json NEW.json [--approved approvals.json] [--scope SCOPE] [--all]

Semantics:
  * Objects are walked recursively; paths look like openssh.supported.kex.
  * Lists are compared as sets (+value / -value). For lists of preference
    order (keys in ORDERED) the order of the items that both lists have is
    compared too (`~ order of the common items`), and a change of the first
    item is reported (`~ first`).
  * Volatile and version-only paths (IGNORE) never produce lines.
  * An approval suppresses a line when path matches, op matches ("+", "-",
    "~", "*") and value matches (default "*"), and --scope matches its scope
    (default "*"). path, value and scope are fnmatch patterns; path and value
    can also be lists of patterns.
  * An approval with a ref (a known bug or an open question) that matches no
    line in its scope is printed as "! unused approval [ref]: ...": the bug
    may be fixed. It does not change the exit status.
  * An approval with "required": true says that this change must happen in its
    scope: a FIPS mode that changes nothing in a stack is a failure too. Its op,
    path and value are literal, one line per approval. When the diff has no such
    line it is printed as "! missing required change: ..." and the exit status
    is 1. Without --scope no change is required.
  * A PQC matrix from probe_pqc.py diffs pair by pair (pqc.pairs.<pair>), for
    comparisons outside openQA such as 16.0 vs 16.1.

  * The approval file is checked when it is loaded: an unknown key or a missing
    reason is an error, because a misspelt "value" would approve every value.

Exit status: 0 = no unapproved change, 1 = unapproved changes, 2 = usage error,
a bad approval file, or any other failure of this program.
"""

import argparse
import fnmatch
import json
import re
import sys

IGNORE = [
    "meta.packages*", "meta.kernel", "meta.os.*", "meta.schema",
    "openssl.version", "openssh.version", "gnutls.version", "gnupg.version",
    "crypto_policies.backends.*.sha256",  # the lines are diffed instead
    "openssl.algorithms_by_provider*",  # openssl.algorithms has the union
    "proc_crypto.*.priority",
    "pqc.meta.*",
]
ORDERED = ["openssh.client_effective.*", "openssh.server_effective.*", "gnutls.system.*", "gnutls.normal.*",
           "openssl.ciphers.*"]


def ignored(path):
    return any(fnmatch.fnmatchcase(path, pat) for pat in IGNORE)


def ordered(path):
    return any(fnmatch.fnmatchcase(path, pat) for pat in ORDERED)


def scalar(v):
    return v if isinstance(v, str) else json.dumps(v, sort_keys=True)


def walk(old, new, path, out):
    if path and ignored(path):
        return
    if isinstance(old, dict) and isinstance(new, dict):
        for k in sorted(set(old) | set(new)):
            p = f"{path}.{k}" if path else k
            if k not in new:
                if not ignored(p):
                    out.append(("-", p, "<section>" if isinstance(old[k], (dict, list)) else scalar(old[k])))
            elif k not in old:
                if not ignored(p):
                    out.append(("+", p, "<section>" if isinstance(new[k], (dict, list)) else scalar(new[k])))
            else:
                walk(old[k], new[k], p, out)
    elif isinstance(old, list) and isinstance(new, list):
        o, n = [scalar(x) for x in old], [scalar(x) for x in new]
        for v in sorted(set(o) - set(n)):
            out.append(("-", path, v))
        for v in sorted(set(n) - set(o)):
            out.append(("+", path, v))
        if ordered(path):
            # A list that gained or lost items can also have been reordered: compare the common items
            kept_old, kept_new = [x for x in o if x in set(n)], [x for x in n if x in set(o)]
            if kept_old != kept_new:
                i = next(i for i, (a, b) in enumerate(zip(kept_old, kept_new)) if a != b)
                out.append(("~", path, f"order of the common items, first difference at {i}: "
                                       f"{kept_old[i]} -> {kept_new[i]}"))
            elif o and n and o[0] != n[0]:
                out.append(("~", path, f"first: {o[0]} -> {n[0]}"))
    elif old != new:
        out.append(("~", path, f"{scalar(old)} -> {scalar(new)}"))


def pqc_to_tree(doc):
    """Flatten a probe_pqc.py matrix so pairs diff by name."""
    tree = {"meta": doc.get("meta", {}), "pairs": {}}
    for r in doc["results"]:
        tree["pairs"][f"{r['proto']}: {r['client']} -> {r['server']}"] = r["negotiated"]
    return {"pqc": tree}


def load(path):
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    return pqc_to_tree(doc) if "results" in doc else doc


APPROVAL_KEYS = {"scope", "path", "op", "value", "reason", "ref", "required"}
REF = re.compile(r"[A-Za-z]+#\d+")
GLOB = re.compile(r"[*?\[]")


def approval_problems(approvals):
    """What is wrong with an approval file, as a list of messages."""
    if not isinstance(approvals, list):
        return ["the file must hold a list of approvals"]
    bad = []
    for number, a in enumerate(approvals, 1):
        where = f"approval {number}" + (f" ({a['path']})" if isinstance(a, dict) and "path" in a else "")
        if not isinstance(a, dict):
            bad.append(f"{where}: not an object")
            continue
        if set(a) - APPROVAL_KEYS:
            bad.append(f"{where}: unknown key(s) {sorted(set(a) - APPROVAL_KEYS)}, allowed: {sorted(APPROVAL_KEYS)}")
        for key in ("path", "value", "scope"):
            v = a.get(key)
            if key in a and not (isinstance(v, str) and v or isinstance(v, list) and v
                                 and all(isinstance(x, str) and x for x in v)):
                bad.append(f"{where}: {key} must be a pattern or a list of patterns")
        if "path" not in a:
            bad.append(f"{where}: no path")
        if a.get("op", "*") not in ("+", "-", "~", "*"):
            bad.append(f"{where}: op {a['op']!r} must be one of + - ~ *")
        if not (isinstance(a.get("reason"), str) and a["reason"].strip()):
            bad.append(f"{where}: no reason")
        if "ref" in a and not (isinstance(a["ref"], str) and REF.fullmatch(a["ref"])):
            bad.append(f"{where}: ref {a['ref']!r} must look like bsc#1234567 or poo#123456")
        if "required" in a and a["required"] is not True:
            bad.append(f"{where}: required must be true, or left out")
        if a.get("required") is True:
            # One line per approval: a pattern could be met by a line other than the one that matters
            literal = [a.get(k) for k in ("path", "value")]
            if a.get("op") not in ("+", "-", "~") or "value" not in a or not all(
                    isinstance(x, str) and not GLOB.search(x) for x in literal):
                bad.append(f"{where}: a required change needs an op (+ - ~), and a path and value without * ? [")
    return bad


def matches(text, patterns):
    if isinstance(patterns, str):
        patterns = [patterns]
    return any(fnmatch.fnmatchcase(text, pat) for pat in patterns)


def approving(line, approvals, scope):
    """The approvals that cover a diff line, in file order."""
    op, path, value = line
    return [a for a in approvals
            if matches(scope, a.get("scope", "*")) and a.get("op", "*") in ("*", op)
            and matches(path, a["path"]) and matches(value, a.get("value", "*"))]


def patterns(p):
    return p if isinstance(p, str) else " | ".join(p)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("old")
    ap.add_argument("new")
    ap.add_argument("--approved", help="JSON list of {scope,path,op,value,reason,ref}")
    ap.add_argument("--scope", default="", help="e.g. fips_off-vs-fips_kernel, 16.0-vs-16.1")
    ap.add_argument("--all", action="store_true", help="also print approved lines")
    args = ap.parse_args()
    approvals = []
    if args.approved:
        with open(args.approved, encoding="utf-8") as f:
            approvals = json.load(f)
        problems = approval_problems(approvals)
        if problems:
            print(f"{args.approved}:\n  " + "\n  ".join(problems), file=sys.stderr)
            return 2
    lines = []
    walk(load(args.old), load(args.new), "", lines)
    unapproved = 0
    used = set()
    for line in lines:
        covering = approving(line, approvals, args.scope)
        used.update(id(a) for a in covering)
        a = covering[0] if covering else None
        if a and not args.all:
            continue
        tag = f"  [approved: {a.get('reason', '')} {a.get('ref', '')}]" if a else ""
        unapproved += 0 if a else 1
        print(f"{line[0]} {line[1]}: {line[2]}{tag}")
    missing = 0
    for a in approvals:
        in_scope = matches(args.scope, a.get("scope", "*"))
        # Without --scope the diff is not of a FIPS mode: no change is required ("*" matches "")
        if a.get("required") and args.scope and in_scope and id(a) not in used:
            missing += 1
            print(f"! missing required change: {a['op']} {a['path']}: {a['value']} ({a['reason']})")
        elif "ref" in a and id(a) not in used and in_scope:
            print(f"! unused approval [{a['ref']}]: {a.get('op', '*')} {patterns(a['path'])}: "
                  f"{patterns(a.get('value', '*'))} ({a.get('reason', '')})")
    print(f"# {len(lines)} change(s), {unapproved} unapproved, {missing} required missing", file=sys.stderr)
    return 1 if unapproved or missing else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # a crash must not look like "unapproved changes", which is exit status 1
        print(f"diff.py failed: {type(e).__name__}: {e}", file=sys.stderr)
        sys.exit(2)
