# testCryptoFingerprint

Records the crypto surface of a system and the key exchange that each crypto
stack negotiates with default settings, so that changes show up as a diff
instead of needing a hand-maintained list.

| File | Purpose |
|---|---|
| `collect.py` | writes `fingerprint.json` (schema below) |
| `probe_pqc.py` | runs loopback handshakes between stacks, writes `pqc_matrix.json` and `.md` |
| `gotls.go` | helper for the Go `crypto/tls` probes |
| `validate.py` | `fingerprint_problems()`: checks the shape of a fingerprint, so that a collector that is wrong in the same way in both snapshots does not give an empty diff |
| `expectations.py` | the rules of `expected.json`: what counts as post-quantum in a FIPS mode, which known gap applies, and a check of the file |
| `diff.py` | diffs two fingerprints or two matrices, with an approval file |
| `expected.json` | which pairs must negotiate a post-quantum group, per FIPS mode |
| `approvals.json` | accepted diff lines |
| `crypto_fingerprint_test.py` | pytest suite run by `runtest` and by openQA |
| `parsers_test.py` | unit tests of the parsers with the real command output in `fixtures.json`, and of `validate.py`, `expectations.py` and `expected.json`; `runtest` runs them first |

Everything is Python 3 stdlib. A missing tool is recorded as `{"missing": ...}`
and only skips what needs it. A command that fails is recorded as `{"rc": ...}`
with the start and the end of its error output, one that hangs as
`{"timeout": ...}`, and output without the expected lists as `{"error": ...}`.
A collector that raises is recorded as `{"error": ...}` too, the other
collectors still run, and `test_fingerprint_collected` fails.

## Running it

In openQA: `schedule/security/crypto_fingerprint.yaml` runs
`security/oqa_agnostic/crypto_fingerprint` with FIPS off. With
`FIPS_ENABLED=1` (exactly `1`: other values schedule nothing), it then enables
FIPS kernel mode with `fips/fips_setup` and runs it again, and the second run
diffs against the first. Results are stored in
`/var/lib/crypto-fingerprint/<fips mode>/` and uploaded as `fips_off_*.json`
and `fips_kernel_*.json`.

The job must boot an image installed without FIPS, and must not set
`FIPS_INSTALLATION`, which makes `fips/fips_setup` only check FIPS. On a FIPS
image `fips/fips_setup` does nothing, both runs have FIPS on, and the module
fails because there is no FIPS-off snapshot. `FIPS_ENV_MODE=1` makes the second
run use FIPS env mode (`fips_env_*.json`), but `expected.json` has no section
for env mode yet: add one from a verification run before scheduling it, or
`test_expectations_defined` fails. Without `FIPS_ENABLED` (Tumbleweed, where
FIPS is not supported) only the FIPS-off run happens.

The FIPS mode is defined once, by `fips_mode()` in `collect.py`: kernel when
`/proc/sys/crypto/fips_enabled` is 1, env when one of the `FIPS_ENV_VARS` has a
value that turns on FIPS mode in its library (`FIPS_ENV_RULES`), off otherwise.
OpenSSL and libgcrypt only test that the variable is set, so even
`OPENSSL_FORCE_FIPS_MODE=0` turns FIPS on. GnuTLS reads the first character of
its variable (1, 3 and 4 turn FIPS on, 2 does not) and NSS accepts 1, y, yes,
true, on and fips. The test suite and `probe_pqc.py` import it, and the openQA
module names its results after `python3 -I collect.py --print-mode`.

Standalone, as root, with the agnosticTestRunner layout (`../lib/helper.sh`):

    ./runtest

Or the tools directly, also as a normal user:

    python3 -m pytest parsers_test.py   # no root, no crypto tools needed
    python3 -I collect.py -o fp.json
    python3 -I probe_pqc.py -o pqc.json --md pqc.md   # isolates itself in a private netns
    python3 -I diff.py old.json new.json --approved approvals.json --scope 16.0-vs-16.1

`probe_pqc.py` moves into a private user and network namespace that only has
`lo`. The SSH probes run before that, because ssh rejects root-owned configs
that appear as `nobody` inside the namespace; `sshd` listens on 127.0.0.1 only.
`gnutls-serv` and `selfserv` listen on every address, with a throwaway
certificate and for a few seconds per probe: inside the namespace nothing can
connect to them. The test suite passes `--no-netns`. On a disposable VM behind
QEMU user networking, nothing from outside can connect either. On a bridged VM
(s390x) another host in the network could connect during those seconds, and
get a TLS handshake and no data.

## Fingerprint schema (v1)

Top-level keys of `fingerprint.json`; every list is sorted unless noted.

| Key | Content |
|---|---|
| `meta` | `schema`, `os`, `kernel`, `arch`, `fips` (`mode`: off/env/kernel, `kernel_fips_enabled`, `cmdline_fips`, `env`, `libraries`: whether OpenSSL, GnuTLS, libgcrypt and NSS say they are in FIPS mode, see below), `packages` (name: version-release of every installed package built from a source package in `SOURCE_PACKAGES`; versions installed side by side are separated by a space) |
| `openssl` | `providers` (name and status, from `openssl list -providers`); `algorithms.<category>` (available from any provider) and `algorithms_by_provider.<category>.<provider>` for digest, cipher, kdf, mac, public-key, kem, signature, key-exchange, asymcipher; `tls13_groups`, `tls12_groups` (implemented groups, in OpenSSL order), `tls_signature_algorithms`; `ciphers.tls13` and `ciphers.tls12` (`openssl ciphers -s`: the cipher suites that the crypto policy and the FIPS mode leave, in the order of preference) |
| `openssh` | `supported` (`ssh -Q` kex, cipher, mac, key, sig), `client_effective` and `server_effective` (`ssh -G` / `sshd -T`, preference order kept), `server_config_source` |
| `gnutls` | `system` and `normal` (`gnutls-cli --priority @SYSTEM` / `NORMAL --list`, preference order kept), `all` (`gnutls-cli --list`) |
| `gnupg` | `pubkey`, `cipher`, `hash`, `aead`, `compression` from `gpg --version` |
| `proc_crypto` | `"<name> [<driver>]"`: every `/proc/crypto` field except `refcnt` |
| `kernel_fips_disabled` | algorithms the kernel log reports as `is disabled due to FIPS`: empty outside FIPS kernel mode; `{"error": ...}` when the log of this boot cannot be read (it must start with the `Linux version` line) |
| `crypto_policies` | `policy`, `backends.<file>` (`target`, `sha256`, non-comment `lines`) |
| `postfix` | `defaults` (`postconf -d`) and `effective` (`postconf -x`) TLS group parameters. `-x` expands the default of `smtp_tls_security_level`, which depends on `compatibility_level` |
| `stunnel` | `fips` (the global option, only if the FIPS provider is installed), `curves`, `ciphers`, `ciphersuites`, `options` and `sslVersion*` from `stunnel -version` (declared defaults). `stunnel -version` prints a line for `fips = yes` and one for `fips = no`: the record keeps the one for the value of `fips` |

A section that could not be collected holds `{"missing": "<cmd>"}`,
`{"rc": N, ...}`, `{"timeout": ...}` or `{"error": ...}` instead.

`meta.fips.libraries` holds the answer of each library, asked with the library
itself: OpenSSL refuses MD5 (`openssl dgst -md5`), `gnutls-cli --fips140-mode`,
`gcry_control(GCRYCTL_FIPS_MODE_P)` (in a child process, because libgcrypt aborts
when a self-test fails) and `modutil -chkfips true` on a new temporary database.
The value is true, false, or why the library could not answer. The kernel flag,
the environment variables and the crypto policy set the mode, and a library can
ignore any of them: `test_library_fips_mode[<library>]` fails when a library
disagrees with the mode of the run, and skips a library that is not installed.

`test_fingerprint_collected` runs `validate.fingerprint_problems()` on the
fingerprint, and `test_baseline_sound` on the fips_off snapshot. It reports a
failure of this kind at any depth, except `{"missing": ...}` for `gnutls`,
`gnupg`, `crypto_policies`, `postfix`, `stunnel` and `sshd`. It reports keys that
a collector must write and does not, and keys that a parser should not add (a
table title, a type description). It checks that lists hold non-empty strings and
are sorted where this table says so, and that the fingerprint matches the FIPS
mode of the run: providers, the `fips` field of `/proc/crypto`, and the kernel
log. A diff cannot find these defects, because they are the same in both
snapshots.

`diff.py` ignores version-only fields (`meta.packages`, `*.version`, back-end
hashes, `/proc/crypto` priorities) and `openssl.algorithms_by_provider` (in
FIPS mode the default provider stays loaded, but lists only what the default
properties `fips=yes` can fetch: the same algorithms as the fips provider),
compares lists as sets, and reports order
changes only for lists where order is the preference (`*_effective`,
`gnutls.system`, `gnutls.normal`, `openssl.ciphers`).

## PQC matrix

`probe_pqc.py` records one row for each client/server pair of `STEP_PAIRS`:
`proto`, `client`, `server`, `observer`, `negotiated`, `pqc`, and for a failure
`client_tail` and `server_tail` (the end of the output of both sides). A pair
has a result (`negotiated`) only when the handshake finished: both Finished
messages (TLS), or SSH2_MSG_NEWKEYS in both directions (SSH). A group that was
selected without that is a failure; the row keeps it in `detail.selected`. A
row with `skipped` is a tool that is optional and not installed (GnuTLS, NSS,
stunnel, Go, or Go older than 1.25). `record()` refuses a pair that is not in
`STEP_PAIRS`, and a step that records nothing for one of its pairs gets a failed
row for it, so that a pair never goes silent.

- **TLS clients** connect to `openssl s_server -trace`. The ServerHello
  key_share is the negotiated group (before TLS 1.3, the curve of the
  ServerKeyExchange), and the ClientHello part gives the groups the client
  supports and the key shares it offered (`detail`). A group that this
  OpenSSL cannot name is named by its code point.
- **TLS servers** are probed with `openssl s_client -trace`.
- **SSH clients** connect to a one-shot `sshd -d` with every authentication
  method disabled, and sshd logs `kex: algorithm: ...`. "(no match)" is a
  failure: there is no common key exchange.
- **Control rows** (`[no system policy]`, `[-F none: upstream defaults]`)
  show the upstream default without crypto-policies.

`expected.json` lists, per FIPS mode, the pairs that must negotiate a
post-quantum group. With FIPS off any post-quantum group counts. With FIPS on
only ML-KEM does: sntrup761 and the Kyber drafts are not approved, so a FIPS
mode that falls back to the default order of ssh does not pass. Pairs that are
not listed are only recorded. A FIPS mode without a section fails
`test_expectations_defined`, and its pairs are skipped.

`known_gaps` maps a pair to `{VERSION_ID or "*": {"negotiated": [...],
"reason": ...}}`. A VERSION_ID matches itself and its minor versions (`16`
matches `16.0`), and a version beats `*`. `negotiated` lists the classical
results that the pair has with the bug. The pair is an xfail only for one of
them. Any other result fails with both values, so that a new bug does not hide
behind a known one: a FIPS pair that falls from `ecdh-sha2-nistp256` to
`diffie-hellman-group14-sha256` is a regression, not the old gap. A known gap
whose pair negotiates the expected group passes and is written to
`known_gaps_fixed.txt`, which openQA shows as "Gap fixed": remove the gap from
`expected.json`. It does not fail, so that the update with the fix does not turn
red. `test_expected_json_of_the_repository_is_consistent` (in `parsers_test.py`)
fails on a pair name that the probe does not list, on a gap that no
`expect_pqc` entry uses, on a gap without a classical result, and on a version
key that is not a VERSION_ID.

A probe that fails (no negotiated group) fails the test, unless the output of
the client or the server matches a `known_probe_failures` entry
(`pair: [{match: regex, reason, arch, version}]`): then it is an xfail. Match on
the exact error message, so that other failures of the same pair still fail.
`arch` is a list of machine names (`platform.machine()`) and `version` a list
of VERSION_IDs (16.1 matches 16.1 and its minor versions): the entry is for
those machines and versions only. When the probe works where an entry applies,
the entry is written to `known_gaps_fixed.txt` too, so an entry that is too wide
would tell you to remove a bug that is still there on other versions. A skipped
row is the only one that skips.

The FIPS lists have the pairs of the FIPS-off list, except Go and the controls
(`[no system policy]`, `[-F none: upstream defaults]`). Go does not follow the
FIPS flag, and the controls run without the crypto-policy: they only show the
upstream default.

## Approvals

`approvals.json` is a list of objects:

    {"scope": "fips_off-vs-fips_*", "path": "openssl.algorithms.kem",
     "op": "-", "value": ["X25519", "X448"], "reason": "not FIPS approved", "ref": "bsc#..."}

`scope`, `path` and `value` are fnmatch patterns (case-sensitive), and `path`
and `value` can also be lists of patterns. `op` is `+`, `-`, `~` or `*`
(default). An approval applies when the `--scope` of the diff matches its
scope. The test uses `fips_off-vs-fips_kernel` and `fips_off-vs-fips_env`, so
kernel-only approvals (`proc_crypto`, `kernel_fips_disabled`) use the first
and library approvals use `fips_off-vs-fips_*`. A `/proc/crypto` path contains
the driver in brackets, which fnmatch reads as a character class: match it
with `*` (`proc_crypto.stdrng *.selftest`).

The `/proc/crypto` drivers and cryptd instances depend on the CPU, so their
changes are approved as a whole, in kernel mode only. `test_kernel_algorithms_kept`
checks the algorithm names instead: one that disappears in kernel mode must be
listed in `kernel_fips_disabled` (an internal `__name` counts as `name`).
A known bug that loses algorithms is listed in `known_kernel_losses` in
`expected.json` (`[{algorithms, reason, arch, version}]`, names without `__`,
`arch` and `version` as in `known_probe_failures`): when every lost name is
listed, the test is an xfail. A known loss that does not happen is not written
to `known_gaps_fixed.txt`, because bsc#1296364 loses `gcm(aes)` on POWER10 in
some FIPS boots only: remove the entry when the bug is fixed.
`test_kernel_disabled_algorithms_listed` checks the other way: every algorithm
that `/proc/crypto` marks `fips: no` must be in `kernel_fips_disabled`, or the
list was read from a log that lost lines.

`diff.py` checks the file when it loads it. An unknown key (a misspelt `value`
would approve every value), a missing `reason`, a `path` that is not a pattern, an
`op` outside `+ - ~ *`, a `ref` that is not like `bsc#1290605`, and a `required`
approval that is not literal are errors:
the exit status is 2, and `test_fips_diff` fails with the list of them. Exit
status 1 means unapproved changes, and 2 any other failure of `diff.py`.

An approval with `"required": true` is the other way round: the change must
happen. FIPS mode must remove ChaCha20 from OpenSSL and OpenSSH and add the
`fips` provider, so each of these is a literal `op`, `path` and `value`, with no
pattern characters. If the diff has no such line, `diff.py` prints
`! missing required change: ...`, the exit status is 1, and `test_fips_diff`
fails. This catches a FIPS mode that did not turn on, which an approval list
alone would pass: a diff with no changes has no unapproved changes. A required
approval is checked only when `--scope` is given and matches.

An approved line is no longer reported; `--all` shows it with the reason, and
the test uploads that output as `fips_diff.txt`. Known bugs and open questions
are approved with their `ref`. An approval with a `ref` that matches nothing in
its scope is reported as `! unused approval [ref]: ...`: the bug may be fixed,
or the approval no longer matches. The note does not fail the test. Approve a
whole subtree (`crypto_policies.*`) only when its effect is checked elsewhere.

`diff.py` also diffs two `pqc_matrix.json` files, pair by pair
(`pqc.pairs.<pair>`). The test does not use that; it is for comparisons
outside openQA, such as the 16.0 and 16.1 matrices of two jobs.

## Adding a collector

1. Write a `collect_<name>()` function in `collect.py` that returns a dict.
   Use `run()` for commands: it returns the output, or a dict that says why
   the command could not run. Parse the output in a separate `parse_<name>()`
   function, and test it in `parsers_test.py` with the real output, added to
   `fixtures.json`.
2. Return capabilities, not versions: put versions in `meta.packages` (add the
   source package to `SOURCE_PACKAGES`). Sort lists unless the order is a
   preference.
3. Add it to the dict in `main()` and describe it in the schema table above.
4. If the order matters, add its path to `ORDERED` in `diff.py`; if a field
   changes on every run, add it to `IGNORE`.

## Adding a probe

1. Add a method to `Probe` in `probe_pqc.py`. For a TLS client, call
   `self.tls_vs_openssl_server("<client name>", lambda port: [cmd...])`; for a
   TLS server, start it with `Server(...)` and call
   `self.tls_openssl_client_vs("<server name>", port, server)`. Anything else
   calls `self.record(...)` with the negotiated group, and `completed=False`
   when the handshake did not finish. An optional tool that is missing calls
   `self.skip(...)`, anything else `self.fail(...)`. Use `tool()` for a
   program in `/usr/sbin`: a normal user has no sbin directory in `PATH`.
2. Add the method to `STEP_ORDER`, and its pairs to `STEP_PAIRS`, in
   `probe_pqc.py`, and the pair key (`"<proto>: <client> -> <server>"`) to
   `expect_pqc` in `expected.json` if it must be post-quantum.
3. If the probe needs a package, install it (optionally) in
   `tests/security/oqa_agnostic/crypto_fingerprint.pm`.
