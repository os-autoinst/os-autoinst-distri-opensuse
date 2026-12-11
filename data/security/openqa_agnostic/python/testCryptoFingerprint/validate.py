"""Check the shape of a fingerprint.json (schema 1).

fingerprint_problems(fp, mode) returns a list of problems, empty when the
fingerprint is sound. It finds what a diff cannot see: a diff compares two
fingerprints, so a collector that is wrong in the same way in both of them
(a parser that takes a header for a value, a command that failed) gives an
empty diff. The checks are:

  * no command failure is recorded as a value, at any depth. Only a tool that
    is not installed may be missing: see OPTIONAL
  * the keys that every collector writes are there, and the parsers add no
    others (a header or a type description taken for a key)
  * lists are lists of non-empty strings, and are sorted where README.md
    says so
  * the fingerprint agrees with itself and with the FIPS mode of the run

Only what README.md documents is checked: a check that depends on one
product version belongs in expected.json or approvals.json.
"""

import re

from collect import CLIENT_KEYS, GNUTLS_SECTIONS, OPENSSL_CATEGORIES, POSTFIX_PARAMS, SCHEMA, SERVER_KEYS

# What run() and the collectors record when a command could not give a value
FAILURE_KEYS = {"missing", "rc", "cmd", "stderr", "timeout", "error"}
# Where {"missing": ...} is acceptable: the tool is not installed, and only what needs it is skipped
OPTIONAL = {("gnutls",), ("gnupg",), ("crypto_policies",), ("crypto_policies", "policy"), ("postfix",), ("stunnel",),
            ("openssh", "server_effective"), ("meta", "fips", "libraries", "gnutls"),
            ("meta", "fips", "libraries", "libgcrypt"), ("meta", "fips", "libraries", "nss")}
REQUIRED = {
    "meta": ("schema", "os", "kernel", "arch", "fips", "packages"),
    "openssl": ("version", "providers", "algorithms", "algorithms_by_provider", "tls_signature_algorithms",
                "tls13_groups", "tls12_groups", "ciphers"),
    "openssh": ("version", "supported", "client_effective", "server_effective"),
    "gnutls": ("version", "system", "normal", "all"),
    "gnupg": ("version", "pubkey", "cipher", "hash"),
    "proc_crypto": (),
    "crypto_policies": ("policy", "backends"),
    "postfix": ("defaults", "effective"),
    "stunnel": ("curves", "ciphers"),
}
# The libraries that collect_fips_libraries asks for their FIPS mode
FIPS_LIBRARIES = ("openssl", "gnutls", "libgcrypt", "nss")
# The sections of the gnutls-cli lists that every GnuTLS version prints
GNUTLS_CORE = {"Protocols", "Ciphers", "MACs", "Key Exchange Algorithms", "Groups", "PK-signatures"}
# The type descriptions that "openssl list -providers -verbose" prints under the parameter names
PARAM_TYPE = re.compile(r"pointer to|integer|arbitrary size|octet string|UTF8 encoded")


def is_failure(v):
    return isinstance(v, dict) and bool(v) and set(v) <= FAILURE_KEYS


def failures(node, path=()):
    """The paths of the failures in a tree, except a tool that is allowed to be missing."""
    if is_failure(node):
        if not (path in OPTIONAL and set(node) == {"missing"}):
            yield ".".join(path), node
    elif isinstance(node, dict):
        for key, value in node.items():
            yield from failures(value, path + (key,))


def fingerprint_problems(fp, mode):
    if not isinstance(fp, dict):
        return [f"the fingerprint is a {type(fp).__name__}, not an object"]
    bad = [f"{path}: not collected: {str(v)[:200]}" for path, v in failures(fp)]
    for name in list(REQUIRED) + ["kernel_fips_disabled"]:
        if name not in fp:
            bad.append(f"{name}: no such section")

    def section(name):
        """The content of a section that was collected, or None. The failures are reported already."""
        v = fp.get(name)
        if v is None or is_failure(v):
            return None
        if not isinstance(v, dict):
            bad.append(f"{name}: not an object: {str(v)[:100]}")
            return None
        lacks = [k for k in REQUIRED[name] if k not in v]
        if lacks:
            bad.append(f"{name}: lacks {lacks}")
        return v

    def strings(path, v, nonempty=True, is_sorted=True):
        if v is None or is_failure(v):
            return
        if not isinstance(v, list):
            bad.append(f"{path}: not a list: {str(v)[:100]}")
        elif not all(isinstance(s, str) and s and s == s.strip() for s in v):
            bad.append(f"{path}: not a list of non-empty strings: {str(v)[:100]}")
        elif nonempty and not v:
            bad.append(f"{path}: empty")
        elif is_sorted and v != sorted(v):
            bad.append(f"{path}: not sorted")

    def obj(path, v, want=None, allowed=None):
        """True when v is an object that has the keys want, and no keys beyond allowed."""
        if v is None or is_failure(v):
            return False
        if not isinstance(v, dict):
            bad.append(f"{path}: not an object: {str(v)[:100]}")
            return False
        want, allowed = set(want or ()), set(allowed if allowed is not None else want or v)
        if want - set(v) or set(v) - allowed:
            bad.append(f"{path}: keys {sorted(v)}, expected {sorted(allowed | want)}")
            return False
        return True

    meta = section("meta")
    if meta is not None:
        fips = meta.get("fips") if isinstance(meta.get("fips"), dict) else {}
        if meta.get("schema") != SCHEMA:
            bad.append(f"meta.schema: {meta.get('schema')!r}, expected {SCHEMA}")
        if fips.get("mode") != mode:
            bad.append(f"meta.fips.mode: {fips.get('mode')!r}, the system is in FIPS mode {mode!r}")
        if (fips.get("kernel_fips_enabled") == "1") != (mode == "kernel"):
            bad.append(f"meta.fips.kernel_fips_enabled: {fips.get('kernel_fips_enabled')!r} in FIPS mode {mode!r}")
        if obj("meta.fips.libraries", fips.get("libraries"), FIPS_LIBRARIES):
            for name, state in fips["libraries"].items():
                if not isinstance(state, bool) and not is_failure(state):
                    bad.append(f"meta.fips.libraries.{name}: {state!r}, expected true or false")
        elif "libraries" not in fips:
            bad.append("meta.fips: no libraries")
        packages = meta.get("packages")
        if packages is not None and not is_failure(packages):
            if not isinstance(packages, dict) or not packages or not all(
                    isinstance(v, str) and re.fullmatch(r"\S+-\S+( \S+-\S+)*", v) for v in packages.values()):
                bad.append(f"meta.packages: not a map of name to version-release: {str(packages)[:100]}")

    ossl = section("openssl")
    if ossl is not None:
        providers = ossl.get("providers")
        if obj("openssl.providers", providers):
            if not providers:
                bad.append("openssl.providers: none")
            for name, props in providers.items():
                if obj(f"openssl.providers.{name}", props, ("name", "status")):
                    if props["status"] != "active":
                        bad.append(f"openssl.providers.{name}.status: {props['status']!r}")
                    if not props["name"] or PARAM_TYPE.search(props["name"]):
                        bad.append(f"openssl.providers.{name}.name: {props['name']!r}")
            if mode == "off" and "default" not in providers:
                bad.append(f"openssl.providers: {sorted(providers)}, FIPS off needs default")
            if mode != "off" and "fips" not in providers:
                bad.append(f"openssl.providers: {sorted(providers)}, FIPS mode {mode} needs fips")
        else:
            providers = {}
        algorithms = ossl.get("algorithms") if isinstance(ossl.get("algorithms"), dict) else {}
        by_provider = ossl.get("algorithms_by_provider")
        have_by_provider = obj("openssl.algorithms_by_provider", by_provider)
        for cat in OPENSSL_CATEGORIES:
            strings(f"openssl.algorithms.{cat}", algorithms.get(cat))
            if not have_by_provider:
                continue
            if cat not in by_provider:
                bad.append(f"openssl.algorithms_by_provider: no {cat}")
            elif obj(f"openssl.algorithms_by_provider.{cat}", by_provider[cat]):
                per = by_provider[cat]
                if providers and not set(per) <= set(providers):
                    bad.append(f"openssl.algorithms_by_provider.{cat}: providers "
                               f"{sorted(set(per) - set(providers))} are not in openssl.providers")
                for prov, names in per.items():
                    strings(f"openssl.algorithms_by_provider.{cat}.{prov}", names)
        strings("openssl.tls_signature_algorithms", ossl.get("tls_signature_algorithms"))
        if obj("openssl.ciphers", ossl.get("ciphers"), ("tls13", "tls12")):
            for key, suites in ossl["ciphers"].items():
                strings(f"openssl.ciphers.{key}", suites, is_sorted=False)  # the order of preference
        for key in ("tls13_groups", "tls12_groups"):
            strings(f"openssl.{key}", ossl.get(key), is_sorted=False)  # OpenSSL's order
            if isinstance(ossl.get(key), list) and "secp256r1" not in ossl[key]:
                bad.append(f"openssl.{key}: no secp256r1")

    ssh = section("openssh")
    if ssh is not None:
        if obj("openssh.supported", ssh.get("supported"), ("kex", "cipher", "mac", "key", "sig")):
            for k, v in ssh["supported"].items():
                strings(f"openssh.supported.{k}", v)
        for key, want in (("client_effective", CLIENT_KEYS), ("server_effective", SERVER_KEYS)):
            if obj(f"openssh.{key}", ssh.get(key), want):
                for k in want:
                    strings(f"openssh.{key}.{k}", ssh[key][k], is_sorted=False)  # the preference order

    gnutls = section("gnutls")
    if gnutls is not None:
        for key in ("system", "normal", "all"):
            if obj(f"gnutls.{key}", gnutls.get(key), GNUTLS_CORE, GNUTLS_SECTIONS):
                for name, values in gnutls[key].items():
                    strings(f"gnutls.{key}.{name}", values, is_sorted=(key == "all"))  # system, normal: priority

    gnupg = section("gnupg")
    if gnupg is not None:
        for k in ("pubkey", "cipher", "hash"):
            strings(f"gnupg.{k}", gnupg.get(k))

    proc = section("proc_crypto")
    if proc is not None:
        if not proc:
            bad.append("proc_crypto: empty")
        for key, v in proc.items():
            if not re.fullmatch(r"\S+ \[\S+\]", key):
                bad.append(f"proc_crypto: key {key!r} is not 'name [driver]'")
            elif not isinstance(v, dict) or not {"type", "module", "priority", "selftest"} <= set(v):
                bad.append(f"proc_crypto.{key}: fields {sorted(v) if isinstance(v, dict) else v}")
            elif {"name", "driver", "refcnt"} & set(v):
                bad.append(f"proc_crypto.{key}: has name, driver or refcnt")
            elif ("fips" in v) != (mode == "kernel"):
                # The kernel prints the fips field only when it is in FIPS mode
                bad.append(f"proc_crypto.{key}: fips field {'missing' if mode == 'kernel' else 'present'} "
                           f"in FIPS mode {mode}")

    disabled = fp.get("kernel_fips_disabled")
    if mode == "kernel":
        strings("kernel_fips_disabled", disabled)
    elif disabled is not None and not is_failure(disabled) and disabled != []:
        bad.append(f"kernel_fips_disabled: {str(disabled)[:100]}, only the FIPS kernel disables algorithms")

    policies = section("crypto_policies")
    if policies is not None:
        policy = policies.get("policy")
        if policy is not None and not is_failure(policy):
            if not isinstance(policy, str) or not re.fullmatch(r"\S+", policy):
                bad.append(f"crypto_policies.policy: {policy!r}")
        backends = policies.get("backends")
        # Without update-crypto-policies there is no policy, and there can be no back-ends
        no_policy_tool = isinstance(policy, dict) and set(policy) == {"missing"}
        if backends is not None and not is_failure(backends):
            if not isinstance(backends, dict) or (not backends and not no_policy_tool):
                bad.append(f"crypto_policies.backends: {str(backends)[:100]}")
            else:
                for name, b in backends.items():
                    if obj(f"crypto_policies.backends.{name}", b, ("target", "sha256", "lines")):
                        if not re.fullmatch(r"[0-9a-f]{64}", str(b["sha256"])):
                            bad.append(f"crypto_policies.backends.{name}.sha256: {b['sha256']!r}")
                        strings(f"crypto_policies.backends.{name}.lines", b["lines"], nonempty=False, is_sorted=False)

    postfix = section("postfix")
    if postfix is not None:
        for key in ("defaults", "effective"):
            if obj(f"postfix.{key}", postfix.get(key), POSTFIX_PARAMS):
                bad.extend(f"postfix.{key}.{k}: not a string: {str(v)[:100]}"
                           for k, v in postfix[key].items() if not isinstance(v, str))

    stunnel = section("stunnel")
    if stunnel is not None:
        for k in ("curves", "ciphers"):
            strings(f"stunnel.{k}", stunnel.get(k), is_sorted=False)
        if "fips" in stunnel and stunnel["fips"] not in ("yes", "no"):
            bad.append(f"stunnel.fips: {stunnel['fips']!r}")
    return bad


def unreported_disabled(fp):
    """The algorithms that /proc/crypto marks fips: no but that kernel_fips_disabled lacks.

    The kernel logs "disabled due to FIPS" for each algorithm that it does not approve.
    A list without one of them was read from a log that lost lines. The other direction
    does not hold: an algorithm can be disabled and still have an internal fips: yes entry.
    An internal name starts with underscores (__ecb(aes) for ecb(aes))."""
    disabled = set(fp["kernel_fips_disabled"])
    not_approved = {key.split(" [", 1)[0].lstrip("_") for key, v in fp["proc_crypto"].items() if v.get("fips") == "no"}
    return sorted(not_approved - disabled)
