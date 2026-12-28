# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
"""Functional tests for ansible.

Ported from tests/console/ansible.pm. Exercises ansible basics, galaxy,
playbook testing and execution and vault. The wrapper provides the collection
under ~/ansible_collections/openqa/ansible, installs the packages and provides
the openQA test user, which this test must not create.
"""

import os
import re
import shutil
import subprocess
import time

import pytest

COLLECTION = os.path.expanduser('~/ansible_collections/openqa/ansible')
ARCH = os.uname().machine

# retry if galaxy.ansible.com returns 503
GALAXY_UNAVAILABLE = re.compile(
    r'HTTP Code: 503|Service Unavailable|Error when finding available api versions')


def is_transactional():
    """True on transactional images (MicroOS, SLE Micro, Leap Micro)."""
    if shutil.which('transactional-update'):
        return True
    try:
        with open('/etc/os-release') as release:
            data = release.read()
    except OSError:
        return False
    return bool(re.search(r'^ID(_LIKE)?=.*(microos|sle-micro|leap-micro)', data, re.M | re.I))


def sh(cmd, timeout=900, cwd=COLLECTION):
    return subprocess.run(['bash', '-c', cmd], cwd=cwd, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, universal_newlines=True, timeout=timeout)


def out(cmd, **kwargs):
    result = sh(cmd, **kwargs)
    assert result.returncode == 0, f'{cmd} failed: {result.stdout.strip()[:800]}'
    return result.stdout


def galaxy_install(role, attempts=2, delay=15, timeout=300):
    """Install a galaxy role, retrying transient galaxy.ansible.com errors.
    Only a galaxy outage is retried; a real failure such as an unknown role
    fails at once so the diagnostics are not delayed.
    """
    for attempt in range(1, attempts + 1):
        result = sh(f'ansible-galaxy install {role}', timeout=timeout)
        if result.returncode == 0:
            return result
        if attempt == attempts or not GALAXY_UNAVAILABLE.search(result.stdout):
            return result
        time.sleep(delay)


def ansible_user():
    text = open(os.path.join(COLLECTION, 'hosts')).read()
    match = re.search(r'ansible_user=(\S+)', text)
    assert match, 'ansible_user is not set in hosts'
    return match.group(1)


@pytest.fixture(scope='session', autouse=True)
def environment():
    user = ansible_user()
    # The wrapper provides the test user (ensure_testuser_present). Do not
    # create users here; fail clearly if the user is missing.
    assert sh(f'id -u {user}').returncode == 0, \
        f'the test user {user} does not exist, the wrapper must create it'
    out(f"echo '{user} ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/ansible")
    out('systemctl start sshd')
    out('test -f ~/.ssh/ansible_rsa || ssh-keygen -b 2048 -t rsa -N "" -f ~/.ssh/ansible_rsa')
    out(f'install -o {user} -g users -m 0700 -dD /home/{user}/.ssh')
    out(f'install -o {user} -g users -m 0644 ~/.ssh/ansible_rsa.pub /home/{user}/.ssh/authorized_keys')
    out('ssh-keyscan localhost >> ~/.ssh/known_hosts')

    # Tumbleweed needs the fully qualified community.general.zypper module
    release = open('/etc/os-release').read()
    community = 'community.general.' if re.search(r'ID="?opensuse-tumbleweed', release) else ''
    task = os.path.join(COLLECTION, 'roles/test/tasks/main.yaml')
    text = open(task).read().replace('COMMUNITYGENERAL', community)
    open(task, 'w').write(text)

    yield

    sh('rm -rf ~/ansible_collections /tmp/ansible /etc/sudoers.d/ansible ~/.ssh/ansible_rsa*', cwd='/')
    sh('userdel -rf johnd', cwd='/')


@pytest.fixture(scope='session')
def facts(environment):
    return out('ansible -m setup localhost')


def test_collection_is_present():
    assert os.path.isdir(COLLECTION), f'{COLLECTION} is missing'


def test_ansible_version():
    assert 'ansible' in out('ansible --version').lower()


def test_setup_hostname(facts):
    # hostnamectl --static is empty on MicroOS; ansible_hostname is the short
    # effective hostname, the same value as the kernel nodename.
    hostname = os.uname().nodename.split('.')[0]
    assert re.search(r'"ansible_hostname"\s*:\s*"' + re.escape(hostname) + r'"', facts)


def test_setup_architecture(facts):
    assert re.search(r'"ansible_architecture"\s*:\s*"' + re.escape(ARCH) + r'"', facts)


def test_galaxy_role():
    result = galaxy_install('ansible-network.config_manager')
    if result.returncode != 0:
        detail = result.stdout.strip()[:800]
        # A galaxy outage is an external problem, not an ansible one. Mark it
        # as an expected failure, which the runner reports as a soft failure
        # after the retries instead of failing the product test.
        if GALAXY_UNAVAILABLE.search(result.stdout):
            pytest.xfail(f'galaxy.ansible.com is unavailable (poo#212306): {detail}')
        pytest.fail(f'ansible-galaxy install ansible-network.config_manager failed: {detail}')
    listing = out('ansible-galaxy list')
    assert 'ansible-network.config_manager' in listing
    assert 'ansible-network.network-engine' in listing


def test_general_collection_has_zypper():
    assert 'zypper' in out('ansible-doc -l community.general | grep zypper')


def test_ansible_community():
    if shutil.which('ansible-community'):
        out('ansible-community --version')


def test_playbook_check():
    if sh('ansible-playbook -i hosts main.yaml --check', timeout=300).returncode != 0:
        # bsc#1210875: ansible-test requires Python 2.7
        out('printf "[defaults]\\ninterpreter_python = /usr/bin/python3\\n" > ansible.cfg')
        out('ansible-playbook -i hosts main.yaml --check', timeout=300)


def test_ansible_test_sanity():
    if shutil.which('ansible-test'):
        out('ansible-test sanity')


def test_inventory():
    assert 'localhost' in out('ansible -i hosts all --list-hosts')


def test_playbook_run():
    playbook = out('ansible-playbook -i hosts main.yaml', timeout=600)
    uname = out('uname -r').strip()
    result = sh('cat /tmp/ansible/uname.txt')
    assert result.returncode == 0 and re.search(re.escape(uname), result.stdout), (
        f'cat rc={result.returncode} out={result.stdout!r}\n'
        f'/tmp/ansible: {out("ls -la /tmp/ansible 2>&1 || true")}\n'
        f'playbook tail:\n{playbook[-3000:]}')
    assert 'stay the same' in out('cat /tmp/ansible/static.txt')
    assert out('readlink /tmp/ansible/os-release').strip() == '/etc/os-release'
    assert re.search(r'my ' + re.escape(ARCH) + r' dynamic kingdom', out('sudo -u johnd cat /home/johnd/README.txt'))


def test_playbook_installed_ed():
    # The playbook installs ed through the ansible zypper module. On a
    # transactional image that lands in a new snapshot and only becomes
    # visible after a reboot; this single-session runner does not reboot,
    # so the check cannot be made here.
    if is_transactional():
        pytest.skip('ed is installed into a new transactional snapshot, needs a reboot')
    assert shutil.which('ed')


def test_vault_roundtrip():
    password = 'vaultpassword123'
    content = 'secretcontent1234567890'
    open(os.path.join(COLLECTION, 'ranom_password.txt'), 'w').write(password + '\n')
    open(os.path.join(COLLECTION, 'ranom_content.txt'), 'w').write(content + '\n')
    out('echo "---" > ./encrypted_content.yaml')
    out('cat ./ranom_content.txt | ansible-vault encrypt_string --vault-password-file ./ranom_password.txt --stdin-name random_content | tee -a ./encrypted_content.yaml')
    # ansible-core 2.22 masks decrypted vault values in output, so read the
    # value back from a file instead of the redacted debug output.
    dest = os.path.join(COLLECTION, 'vault_roundtrip.txt')
    args = f'{{"content": "{{{{ random_content }}}}", "dest": "{dest}", "mode": "0600"}}'
    out(f'ansible localhost --vault-password-file ./ranom_password.txt '
        f'-e "@./encrypted_content.yaml" -m copy -a \'{args}\'')
    with open(dest) as roundtrip:
        assert roundtrip.read().rstrip('\n') == content
