# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
"""Portable, distro-agnostic verification of the usbguard USB-access-control engine.

usbguard is a policy engine that decides which USB devices may be used on a SUT.
This suite validates the portable core that is meaningful on every SLE/TW/Leap
build:
  * the usbguard service is installed and active
  * the default insertion policy is "apply-policy" and the implicit target is "block"
  * block-device / allow-device flip the device policy and record an audit entry
  * set-parameter / get-parameter round-trip a value

Device-dependent and environment-specific checks (no USB device attached, missing
audit log, optional tools) are skipped with a reason instead of failing, so the
suite stays green on minimal/VM images where none of those exist.
"""

import os
import re
import shutil
import subprocess
import time

import pytest

# USB audit log candidates across distros.
_AUDIT_LOG_CANDIDATES = (
    "/var/log/usbguard/usbguard-audit.log",
    "/var/log/audit/audit.log",
)

# Every usbguard CLI call gets a timeout so a wedged daemon fails the test
# quickly instead of hanging the whole openQA module.
_CLI_TIMEOUT = 60


def _run(cmd, **kw):
    """Run a command and capture stdout/stderr as text.

    stdin is detached (/dev/null) so a CLI that ever peeks at the terminal
    cannot wedge the run, and every call is bounded by a timeout.

    Uses stdout/stderr=PIPE with universal_newlines instead of
    capture_output/text: those keywords need Python 3.7, while SLE 15 ships
    Python 3.6.
    """
    kw.setdefault("timeout", _CLI_TIMEOUT)
    kw.setdefault("stdin", subprocess.DEVNULL)
    try:
        return subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            universal_newlines=True,
            **kw
        )
    except subprocess.TimeoutExpired as exc:
        raise AssertionError(
            f"command timed out after {kw['timeout']}s: {' '.join(cmd)}"
        ) from exc


def _is_virtualized():
    """Return True when running inside a VM/container.

    Uses systemd-detect-virt (present on every SLE/TW/Leap): exit 0 means
    virtualized, exit 1 means bare metal. A missing binary is treated as
    bare metal so we never skip on a real host because of an absent tool.
    """
    try:
        result = subprocess.run(
            ["systemd-detect-virt"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            universal_newlines=True,
            timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0


@pytest.fixture(autouse=True, scope="module")
def _usbguard_ready():
    """Skip every test if the usbguard CLI is missing, and wait for the
    daemon to finish activating before any test talks to it.

    The driver installs usbguard before running this suite; on a distro where
    it is unavailable the tests skip cleanly instead of failing. The guard
    lives in a fixture because a module-level pytest.skip() is a collection
    error on pytest >= 8.4 unless allow_module_level=True is passed, and that
    keyword does not exist on older pytest releases.

    A fresh install leaves the unit stopped (nothing auto-starts the daemon
    on every image), so enable and start it here, then wait until it is
    active: on slow machines (e.g. s390x KVM) is-active reports 'activating'
    for a while and get-parameter calls return nothing until the daemon is up.
    """
    if shutil.which("usbguard") is None:
        pytest.skip("usbguard is not installed")
    if not os.path.isdir("/sys/bus/usb"):
        # No USB subsystem at all (e.g. s390x kernels without USB core):
        # the daemon cannot run on such a platform, so skip the whole suite.
        pytest.skip("no USB subsystem on this platform (/sys/bus/usb missing)")
    _run(["systemctl", "enable", "--now", "usbguard.service"])
    deadline = time.monotonic() + 60
    state = ""
    while time.monotonic() < deadline:
        state = _run(["systemctl", "is-active", "usbguard.service"]).stdout.strip()
        if state == "active":
            return
        time.sleep(2)
    detail = ""
    if state == "failed":
        # Capture why the unit failed so the job log explains it.
        try:
            detail = "\n" + _run(
                ["journalctl", "-u", "usbguard.service", "--no-pager", "-n", "20"]
            ).stdout
        except OSError:
            pass  # no journalctl: keep the plain failure message
    pytest.fail(
        f"usbguard.service did not become active within 60s "
        f"(last state: {state}){detail}"
    )


def audit_log_path():
    """Return the first existing audit-log path, else derive it from config."""
    for path in _AUDIT_LOG_CANDIDATES:
        if os.path.isfile(path):
            return path
    out = _run(["usbguard", "get-parameter", "AuditLogPath"]).stdout.strip()
    if out and os.path.isfile(out):
        return out
    return None


def _list_devices():
    """Return (id, vendor) pairs reported by `usbguard list-devices`.

    Lines look like: 1: 1d6b:0002 Linux Foundation: xHCI Host Controller allow
    """
    out = _run(["usbguard", "list-devices"]).stdout
    devices = []
    for line in out.splitlines():
        parts = line.split()
        if not parts or not parts[0].rstrip(":").isdigit():
            continue
        vendor = ""
        if len(parts) > 1 and ":" in parts[1]:
            vendor = parts[1].split(":", 1)[0].lower()
        devices.append((parts[0].rstrip(":"), vendor))
    return devices


# Linux Foundation: host controllers and root hubs. Blocking one of them
# detaches every device below it and can wedge later direct enumeration.
_HOST_CONTROLLER_VENDOR = "1d6b"


def _device_line(device_id):
    """Return the `list-devices` line for one device (so the policy check is
    scoped to that device, not to any other attached device's status)."""
    out = _run(["usbguard", "list-devices"]).stdout
    for line in out.splitlines():
        device, _, _ = line.partition(":")
        if device.strip() == device_id:
            return line.strip()
    return ""


def _new_log_content(path, before_lines):
    with open(path, errors="ignore") as handle:
        lines = handle.readlines()
    return "".join(lines[before_lines:])


# ---- 1. service ------------------------------------------------------------

def test_service_installed_and_active():
    """usbguard.service must be running (enable it if a fresh install left it off)."""
    _run(["systemctl", "enable", "--now", "usbguard.service"])
    result = _run(["systemctl", "is-active", "usbguard.service"])
    assert result.returncode == 0, f"usbguard.service should be active: {result.stdout}"
    assert result.stdout.strip() == "active", result.stdout


# ---- 2. default parameters -------------------------------------------------

def test_default_inserted_device_policy():
    """InsertedDevicePolicy must default to apply-policy."""
    result = _run(["usbguard", "get-parameter", "InsertedDevicePolicy"])
    assert result.stdout.strip() == "apply-policy", result.stdout


def test_default_implicit_policy_target_block():
    """ImplicitPolicyTarget must default to block."""
    result = _run(["usbguard", "get-parameter", "ImplicitPolicyTarget"])
    assert result.stdout.strip() == "block", result.stdout


# ---- 3. device policy flip + audit log (device dependent) ------------------

def _line_count(path):
    with open(path, errors="ignore") as handle:
        return len(handle.readlines())


@pytest.fixture
def device_id():
    """Pick a real peripheral to flip policies on.

    Root hubs and host controllers (vendor 1d6b) are excluded: blocking one
    of them detaches every device below it and can wedge later direct
    enumeration (e.g. `generate-policy`) on emulated USB stacks.
    """
    devices = _list_devices()
    if not devices:
        pytest.skip("no USB device attached; device-policy checks skipped")
    peripherals = [dev_id for dev_id, vendor in devices
                   if vendor != _HOST_CONTROLLER_VENDOR]
    if not peripherals:
        pytest.skip("only USB hubs/host controllers attached; nothing safe to block")
    return peripherals[0]


def test_block_and_allow_device(device_id):
    """block-device then allow-device must flip the policy and be audited."""
    log = audit_log_path()
    before = _line_count(log) if log else 0

    _run(["usbguard", "block-device", device_id])
    line = _device_line(device_id)
    assert "block" in line, f"device {device_id} should show block: {line}"
    if log:
        appended = _new_log_content(log, before)
        # Audit lines carry no numeric device id, so match on the policy
        # transition itself: a block event sets target.new to 'block'.
        assert re.search(r"target\.new=['\"]?block['\"]?", appended), (
            f"expected a block event (target.new=block) in {log}:\n{appended}"
        )
        before = _line_count(log)

    _run(["usbguard", "allow-device", device_id])
    line = _device_line(device_id)
    # list-devices reports the per-device state as 'allow', not 'apply'
    # ('apply-policy' is the InsertedDevicePolicy value, a different thing).
    assert "allow" in line, f"device {device_id} should be re-authorized (allow): {line}"
    if log:
        appended = _new_log_content(log, before)
        # The allow event writes target.old='block', so only the lines added
        # after the block check may be searched for the allow transition.
        assert re.search(r"target\.new=['\"]?allow['\"]?", appended), (
            f"expected an allow event (target.new=allow) in {log}:\n{appended}"
        )


# ---- 4. set/get parameter --------------------------------------------------

def test_set_and_get_parameter_roundtrip():
    """set-parameter must be reflected by a subsequent get-parameter.

    usbguard 1.x only exposes InsertedDevicePolicy and ImplicitPolicyTarget
    as settable runtime parameters, so use the latter. The original value is
    restored afterwards so the test leaves the daemon as it found it.
    """
    original = _run(["usbguard", "get-parameter", "ImplicitPolicyTarget"]).stdout.strip()
    # Pick a valid value that differs from the current one.
    candidate = "allow" if original != "allow" else "block"
    try:
        _run(["usbguard", "set-parameter", "ImplicitPolicyTarget", candidate])
        result = _run(["usbguard", "get-parameter", "ImplicitPolicyTarget"])
        assert result.stdout.strip() == candidate, result.stdout
    finally:
        # Always restore the original value, even when the set or the check
        # above failed, so the test leaves the daemon as it found it.
        _run(["usbguard", "set-parameter", "ImplicitPolicyTarget", original or "block"])


# ---- 5. generate policy (light) --------------------------------------------

def test_generate_policy_creates_rules():
    """generate-policy should emit at least one rule when devices are present.

    The policy is written to stdout (usbguard 1.1.x has no output-file
    option; -o means --objectclass for LDIF).

    generate-policy enumerates USB devices directly via libusb rather than
    through the daemon. On emulated USB controllers (QEMU VMs) that direct
    enumeration hangs, while the daemon path (list-devices) works fine; on
    physical hardware it completes in well under a second. So this check only
    runs on bare metal: on a virtualized host it skips with that reason. The
    bounded wait below stays as a safety net so a hang on real hardware still
    fails loudly instead of hiding behind a skip.
    """
    if _is_virtualized():
        pytest.skip(
            "generate-policy enumerates USB directly via libusb, which hangs "
            "on emulated USB controllers; only meaningful on physical hardware"
        )
    try:
        result = _run(["usbguard", "generate-policy"], timeout=30)
    except AssertionError as exc:
        if str(exc).startswith("command timed out"):
            detail = ""
            try:
                detail = "\n" + _run(
                    ["journalctl", "-u", "usbguard.service", "--no-pager", "-n", "20"]
                ).stdout
            except OSError:
                pass  # no journalctl: keep the plain failure message
            pytest.fail(
                "generate-policy did not finish within 30s while enumerating "
                f"USB devices directly{detail}"
            )
        raise
    out = result.stdout
    if out.strip():
        # Generated rules look like: allow id 1d6b:0002 serial "..." name "..."
        assert any(
            needle in out for needle in ("allow id", "block id")
        ), f"unexpected generated rules: {out}"
    else:
        pytest.skip("generate-policy produced no rules (no devices)")


if __name__ == "__main__":
    pytest.main([__file__])
