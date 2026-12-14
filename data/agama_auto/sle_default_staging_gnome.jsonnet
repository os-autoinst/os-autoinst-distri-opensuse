local repo = '{{INCIDENT_REPO}}';
local urls = std.split(repo, ',');
local transactional = '{{TRANSACTIONAL}}';
local version = '{{VERSION}}';
local extra_boot_params = '{{EXTRABOOTPARAMS}}';
# Unfilled or empty placeholder must not enable the immutable mode
local is_immutable = transactional == '1';
local is_headless_installation = std.length(std.findSubstr('systemd.unit=multi-user.target', extra_boot_params)) > 0;
local remove_headless_boot_param = is_headless_installation && version == '16.0';
{
  product: {
    id: '{{AGAMA_PRODUCT_ID}}',
    registrationCode: '{{SCC_REGCODE}}',
    addons: [
      {
        id: 'PackageHub',
      }
    ]
  },
  bootloader: {
    stopOnBootMenu: true,
  },
  user: {
    fullName: 'Bernhard M. Wiedemann',
    password: '$6$vYbbuJ9WMriFxGHY$gQ7shLw9ZBsRcPgo6/8KmfDvQ/lCqxW8/WnMoLCoWGdHO6Touush1nhegYfdBbXRpsQuy/FTZZeg7gQL50IbA/',
    hashedPassword: true,
    userName: 'bernhard'
  },
  root: {
    password: '$6$vYbbuJ9WMriFxGHY$gQ7shLw9ZBsRcPgo6/8KmfDvQ/lCqxW8/WnMoLCoWGdHO6Touush1nhegYfdBbXRpsQuy/FTZZeg7gQL50IbA/',
    hashedPassword: true
  },
  software: {
    packages: [],
    patterns:
      if is_immutable then {
        add: ['gnome', 'immutable_base', 'selinux']
      } else {
        add: ['gnome', 'selinux']
      },
    extraRepositories:
      if repo != '' then
        [
          {
            alias: 'TEST_' + std.toString(i),
            url: urls[i],
            allowUnsigned: true
          }
          for i in std.range(0, std.length(urls) -1)
        ]
      else
        [],
    onlyRequired: false
  },
  questions: {
    policy: 'auto',
    answers: [
      {
        answer: 'Trust',
        class: 'software.import_gpg'
      }
    ]
  },
  scripts: {
    post: [
      {
        name: 'enable sshd',
        chroot: true,
        content: |||
          #!/usr/bin/env bash
          systemctl enable sshd
        |||
      }
    ] + (if remove_headless_boot_param then [
      {
        name: 'remove headless boot parameter',
        chroot: true,
        content: |||
          #!/usr/bin/env bash
          set -euo pipefail

          # The installer kernel command line is copied to the target system.
          # Remove the headless target so that the desktop starts.
          for file in /etc/default/grub /etc/kernel/cmdline; do
              if [ -f "$file" ]; then
                  sed -i \
                      -e 's/[[:space:]]*systemd\.unit=multi-user\.target[[:space:]]*/ /g' \
                      -e 's/^[[:space:]]*//' \
                      -e 's/[[:space:]]*$//' \
                      "$file"
              fi
          done

          if [ -f /etc/default/grub ] && command -v grub2-mkconfig >/dev/null 2>&1; then
              grub2-mkconfig -o /boot/grub2/grub.cfg
          fi

          if [ -f /etc/kernel/cmdline ] && command -v sdbootutil >/dev/null 2>&1; then
              sdbootutil update-all-entries
          fi
        |||
      }
    ] else [])
  }
}
