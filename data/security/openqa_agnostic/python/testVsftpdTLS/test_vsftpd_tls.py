# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
"""vsftpd with TLS enabled, exercised with curl and lftp.

Replaces the Perl modules tests/security/vsftpd/{vsftpd_setup,vsftpd,lftp}.pm.
The fixture in conftest.py starts vsftpd with a self-signed certificate, an
ftp user and one served file, and removes all of it afterwards.

Standalone use: see the "Standalone run" section of the openQA agnostic test
documentation. Run as root on a disposable machine that has vsftpd, lftp,
curl, openssl, iproute2, util-linux, shadow and python3-pytest installed.
Set VSFTPD_REQUIRE_SSL_REUSE_NO=1 on SLE 16 and later: the replaced Perl
module disabled require_ssl_reuse there, and the openQA wrapper still does.
"""

import os

import pytest

import vsftpd_common as vc

BSC_1289120 = ("bsc#1289120 - lftp does not close the TLS 1.3 data connection "
               "correctly, vsftpd answers 426")
LFTP_SETTINGS = ("set ssl:verify-certificate no; set ftp:ssl-force true; "
                 "set cmd:fail-exit true; set net:max-retries 1")

CURL_DOWNLOADS = (
    ("auto_ssl", ("--ssl",)),
    ("tls12", ("--tlsv1.2", "--ftp-ssl")),
    ("tls13", ("--tlsv1.3", "--ftp-ssl")),
    ("cipher", ("--ssl", "--ciphers", "ECDHE-RSA-AES128-GCM-SHA256")),
    ("passive", ("--ssl", "--ftp-pasv")),
)


def ftp_url(path):
    return "ftp://%s:%s@localhost/%s" % (vc.USER, vc.PASSWORD, path)


def served_f1():
    return os.path.join(vc.SERVED, "f1.txt")


def lftp(commands, user=vc.USER, password=vc.PASSWORD, timeout=90):
    """Run lftp in batch mode with one try per transfer.

    A failed command stops lftp with a non-zero exit status; in interactive
    mode lftp would retry for minutes and wait for more input.
    """
    script = "%s; %s; bye" % (LFTP_SETTINGS, commands)
    return vc.run(["lftp", "-d", "-u", "%s,%s" % (user, password),
                   "-e", script, "localhost"], timeout=timeout)


def write_local_file(server, name, content):
    path = os.path.join(server.workdir, name)
    with open(path, "w") as handle:
        handle.write(content)
    return path


def remove_if_present(path):
    if os.path.exists(path):
        os.remove(path)


def test_service_active(server):
    server.require()
    result = vc.run(["systemctl", "is-active", "vsftpd"], timeout=10)
    assert result.stdout.strip() == "active", result.stdout
    assert vc.wait_listening(tries=5), "vsftpd does not listen on port 21"


@pytest.mark.parametrize("name,options", CURL_DOWNLOADS,
                         ids=[name for name, _ in CURL_DOWNLOADS])
def test_curl_download(server, name, options):
    server.require()
    dest = os.path.join(vc.RECEIVED, "f1_%s.txt" % name)
    result = vc.run(["curl", "-v", "-k"] + list(options)
                    + [ftp_url("served/f1.txt"), "-o", dest], user=vc.USER)
    assert result.returncode == 0, result.stdout
    assert vc.sha256(dest) == vc.sha256(served_f1())


def test_curl_upload(server):
    server.require()
    target = os.path.join(vc.SERVED, "f2.txt")
    remove_if_present(target)
    result = vc.run(["curl", "-v", "-k", "--ssl", "-T", served_f1(),
                     ftp_url("served/f2.txt")], user=vc.USER)
    assert result.returncode == 0, result.stdout
    assert vc.sha256(target) == vc.sha256(served_f1())


def test_lftp_login_failure(server):
    server.require()
    result = lftp("ls", user="foo", password="bar")
    assert "Login failed: 530 Login incorrect." in result.stdout, result.stdout


def test_lftp_unknown_command(server):
    server.require()
    result = lftp("suseTESTING")
    assert "Unknown command" in result.stdout, result.stdout


def test_lftp_batch_script(server):
    server.require()
    # Do not use "queue": queued jobs make lftp move to the background on
    # "bye" and then the exit status is always 0.
    script = write_local_file(server, "lftp_script.txt", "\n".join((
        "set ssl:verify-certificate no",
        "set cmd:fail-exit true",
        "set ftp:ssl-force true",
        "set net:max-retries 1",
        "open -u %s,%s localhost" % (vc.USER, vc.PASSWORD),
        "mkdir test",
        "cd test",
        "cd ..",
        "ls",
        "rmdir test",
        "bye",
        "")))
    result = vc.run(["lftp", "-f", script])
    assert result.returncode == 0, result.stdout
    assert not os.path.exists(os.path.join(vc.HOME, "test")), \
        "rmdir did not remove the directory"


def test_lftp_download(server):
    server.require()
    dest = os.path.join(server.workdir, "f1_lftp.txt")
    result = lftp("get served/f1.txt -o %s" % dest)
    assert result.returncode == 0, result.stdout
    assert vc.sha256(dest) == vc.sha256(served_f1())


def test_lftp_upload(server):
    server.require()
    source = write_local_file(server, "f2_lftp.txt", "QE Security\n")
    target = os.path.join(vc.RECEIVED, "f2_lftp.txt")
    remove_if_present(target)
    result = lftp("put -O received/ %s" % source)
    if result.returncode != 0:
        # lftp closes the TLS 1.3 data connection with unread session
        # tickets: the kernel sends RST, the close_notify is lost and vsftpd
        # rejects the upload. test_lftp_upload_tls12 covers the rest.
        if "426 Failure reading network stream" in result.stdout:
            pytest.xfail(BSC_1289120)
        pytest.fail("lftp upload failed:\n%s" % result.stdout, pytrace=False)
    assert vc.sha256(target) == vc.sha256(source)


def test_lftp_upload_tls12(server):
    server.require()
    source = write_local_file(server, "f2_lftp_tls12.txt", "QE Security\n")
    target = os.path.join(vc.RECEIVED, "f2_lftp_tls12.txt")
    remove_if_present(target)
    vc.set_option(vc.VSFTPD_CONF, "ssl_tlsv1_3", "NO")
    try:
        vc.restart_vsftpd()
        result = lftp("put -O received/ %s" % source)
    finally:
        vc.set_option(vc.VSFTPD_CONF, "ssl_tlsv1_3", "YES")
        vc.restart_vsftpd()
    assert result.returncode == 0, result.stdout
    assert vc.sha256(target) == vc.sha256(source)
