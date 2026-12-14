local root_filesystem(filesystem) = {
  drives: [
    {
      partitions: [
        { search: '*', delete: true },
        { generate: 'default' },
        { filesystem: { path: '/', type: filesystem } },
      ],
    },
  ],
};

local resize() = {
  drives: [
    {
      search: '/dev/vda',
      partitions: [
        {
          search: '/dev/vda2',
          filesystem: { path: '/' },
          size: '12.5 GiB',
        },
        {
          search: '/dev/vda3',
          filesystem: { path: 'swap' },
          size: '1 GiB',
        },
        {
          filesystem: { path: '/home' },
          encryption: {
            luks2: { password: 'nots3cr3t' },
          },
        },
      ],
    },
  ],
};

local lvm(encrypted=false, encryption='luks2', deprecated_properties=false) = {
  drives: [
    {
      alias: 'pvs-disk',
      partitions: [
        { search: '*', delete: true },
      ],
    },
  ],
  volumeGroups: [
    {
      name: 'system',
      physicalVolumes: [
        {
          [if encrypted == true then 'generate']: {
            targetDevices: ['pvs-disk'],
            encryption: 
              if encryption == 'tpmFde' && !deprecated_properties then {
                luks2: {
                  password: 'nots3cr3t',
                  tpm: true,
                },
              }
              else {
                [encryption]: { password: 'nots3cr3t' },
              },
          },
          [if encrypted == false then 'generate']: ['pvs-disk'],
        },
      ],
      logicalVolumes: [
        { generate: 'default' },
      ],
    },
  ],
};

local lvm_2_disks(dasd=false) = {
  drives: [
    {
      search: if dasd == true then '/dev/dasda' else '/dev/vda',
      alias: 'pvs-disk1',
    },
    {
      search: if dasd == true then '/dev/dasdb' else '/dev/vdb',
      alias: 'pvs-disk2',
    },
  ],
  volumeGroups: [
    {
      name: 'system',
      physicalVolumes: [
        {
          generate: {
            targetDevices: ['pvs-disk1', 'pvs-disk2'],
            spacePolicy: 'useAvailable'
          }
        },
      ],
      logicalVolumes: [
        { generate: 'default' },
      ],
    },
  ],
};

local whole_disk_and_boot_unattended() = {
  drives: [
    {
      search: {
        sort: {size: 'desc'},
        max: 1,
      },
      filesystem: {
        path: '/home',
      },
    },
    {
      search: {
        sort: {size: 'desc'},
        max: 1,
      },
      partitions: [
        {
          filesystem: {
            path: '/',
          },
        },
      ],
    },
    {
      search: {
        sort: {size: 'desc'},
        max: 1,
      },
      alias: 'boot-disk',
    },
  ],
  boot: {
    configure: true,
    device: 'boot-disk',
  },
};

local mdroot_partition = {
  alias: 'mdroot',
  id: 'raid',
  size: '7.81 GiB',
};

local mdswap_partition = {
  alias: 'mdswap',
  id: 'raid',
  size: '512 MiB',
};

local raid(level='raid0', boot_type='bios') = {
  drives: if boot_type == 'uefi' then [
    // First disk: mount EFI
    {
      partitions: [
        { delete: true, search: '*' },
        {
          id: 'esp',
          size: '300 MiB',
          filesystem: { path: '/boot/efi', type: 'vfat' },
        },
        mdroot_partition,
        mdswap_partition,
        {
          size: '1024 MiB',
          filesystem: { path: '/boot', type: 'xfs' },
        },
      ],
    },
    // Additional disks: EFI and boot partition, not mounted
    {
      search: '*',
      partitions: [
        { delete: true, search: '*' },
        {
          id: 'esp',
          size: '300 MiB',
          filesystem: { type: 'vfat' },
        },
        mdroot_partition,
        mdswap_partition,
        {
          size: '1024 MiB',
          filesystem: { type: 'xfs' },
        },
      ],
    },
  ] else if boot_type == 'prep' then [
    // First disk: includes PReP
    {
      search: '/dev/vda',
      partitions: [
        { id: 'prep', size: '8 MiB' },
        mdroot_partition,
        mdswap_partition,
      ],
    },
    // Additional disks: no PReP
    {
      search: '*',
      partitions: [
        mdroot_partition,
        mdswap_partition,
      ],
    },
  ] else [
    // Legacy BIOS (non-UEFI) case
    {
      search: '*',
      partitions: [
        { delete: true, search: '*' },
        { id: 'bios_boot', size: '8 MiB' },
        mdroot_partition,
        mdswap_partition,
      ],
    },
  ],
  mdRaids: [
    {
      devices: [
        'mdroot',
      ],
      level: level,
      filesystem: {
        path: '/',
        type: {
          btrfs: {
            snapshots: false
          },
        },
      },
    },
    {
      devices: [
        'mdswap',
      ],
      level: 'raid0',
      filesystem: {
        path: 'swap'
      },
    },
  ],
};

local search_raid0() = {
  drives: [
    {
      search: '*',
      partitions: [
        {
          search: {
            condition: {
              size: '300 MiB'
            },
          },
          id: 'esp',
          filesystem: {
            path: '/boot/efi',
            type: 'vfat'
          },
        },
        {
          search: {
            condition: {
              size: '1024 MiB'
            }
          },
          filesystem: {
            path: '/boot',
            type: 'xfs'
          },
        },
      ],
    },
  ],
  mdRaids: [
    {
      search: '/dev/md0',
      filesystem: {
        path: "/"
      },
    },
    {
      search: '/dev/md1',
      filesystem: {
        path: 'swap'
      },
    }
  ],
  boot: {
    configure: false
  },
};

local home_on_iscsi() = {
  boot: {
    configure: true,
  },
  drives: [
    {
      search: '/dev/sda',
      partitions: [
        {
          search: '*',
          delete: true,
        },
        {
          filesystem: {
            path: '/home',
            type: 'xfs',
          },
        },
      ],
    },
    {
      search: '/dev/vda',
      partitions: [
        {
          search: '*',
          delete: true,
        },
        {
          filesystem: {
            path: '/',
            type: 'btrfs',
          },
          size: '20 GiB',
        },
        {
          filesystem: { path: 'swap' },
          size: '1 GiB',
        },
      ],
    },
  ],
};

local btrfs_without_snapshots() = {
  "drives": [
    {
      "partitions": [
        {
          "search": "*",
          "delete": true
        },
        {
          "filesystem": {
            "path": "/",
            "type": {
              "btrfs": {
                "snapshots": false
              }
            }
          },
          "size": "5 GiB"
        },
        {
          "filesystem": {
            "path": "swap",
            "type": "swap"
          },
          "size": "1 GiB"
        }
      ]
    }
  ]
};

function(deprecated_properties=false) {
  home_on_iscsi: home_on_iscsi(),
  lvm: lvm(false),
  lvm_encrypted: lvm(true),
  lvm_tpm_fde: lvm(true, 'tpmFde', deprecated_properties),
  lvm_2_disks: lvm_2_disks(),
  lvm_2_disks_dasd: lvm_2_disks(true),
  raid0: raid('raid0'),
  raid0_uefi: raid('raid0', 'uefi'),
  raid0_uefi_search: search_raid0(),
  raid0_prep: raid('raid0', 'prep'),
  raid1: raid('raid1'),
  raid1_prep: raid('raid1', 'prep'),
  raid1_uefi: raid('raid1', 'uefi'),
  raid5: raid('raid5'),
  raid5_prep: raid('raid5', 'prep'),
  raid5_uefi: raid('raid5', 'uefi'),
  raid6: raid('raid6'),
  raid6_prep: raid('raid6', 'prep'),
  raid6_uefi: raid('raid6', 'uefi'),
  raid10: raid('raid10'),
  raid10_prep: raid('raid10', 'prep'),
  raid10_uefi: raid('raid10', 'uefi'),
  resize: resize(),
  root_filesystem_ext4: root_filesystem('ext4'),
  root_filesystem_xfs: root_filesystem('xfs'),
  whole_disk_and_boot_unattended: whole_disk_and_boot_unattended(),
  btrfs_without_snapshots: btrfs_without_snapshots(),
}
