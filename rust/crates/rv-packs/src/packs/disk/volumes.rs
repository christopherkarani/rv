//! Volumes made of disks: LVM, ZFS, Btrfs, RAID and encrypted ones.

use super::is_device;
use crate::{Grammar, Rule, Style, Tool, on, rule};

const VOLUME: &str = "deletes a volume and everything on it";

pub(super) const LVM: Tool = Tool::new(
    &["lvm"],
    Grammar::new(
        Style::Gnu,
        "-A|--autobackup= -f|--force -S|--select= --nohistory --noudevsync --reportformat= \
         -d|--debug -q|--quiet -t|--test -v|--verbose -y|--yes --commandprofile= --config= \
         --devices= --devicesfile= --driverloaded= --journal= --lockopt= --longhelp --nohints \
         --nolocking --profile= --version -L|--size= -l|--extents= -r|--resizefs",
    ),
    &[
        rule("disk/remove-volume", VOLUME)
            .on(&[on("lvremove|vgremove|pvremove").unless("--test")])
            .instead("lvs", "shows the volumes there are")
            .source("lvremove(8), vgremove(8), pvremove(8) DESCRIPTION, --test")
            .stops(&[
                "lvremove vg/x",
                "lvremove -fy vg/x",
                "lvm lvremove vg/x",
                "vgremove vg",
                "pvremove /dev/sda",
            ])
            .runs(&["lvs", "lvremove --test vg/x", "lvremove -t vg/x", "lvcreate -L 1G vg"]),
        rule("disk/shrink-volume", "cuts a volume shorter, with what is at its end")
            .on(&[on("lvreduce").unless("--test|--resizefs")])
            .instead("lvreduce --resizefs -L SIZE VOLUME", "makes the file system fit first")
            .source("lvreduce(8) DESCRIPTION: \"data in the reduced area is lost\", --resizefs")
            .stops(&["lvreduce -L 5G vg/x"])
            .runs(&["lvextend -L 5G vg/x", "lvreduce -r -L 5G vg/x"]),
        rule("disk/make-physical-volume", "marks a disk for LVM, over what is on it")
            .on(&[on("pvcreate").unless("--test").word(is_device)])
            .source("pvcreate(8) DESCRIPTION")
            .proposed()
            .stops(&["pvcreate /dev/sdb"])
            .runs(&["pvs", "pvcreate -t /dev/sdb"]),
    ],
)
.short_for(&[
    ("lvremove", "lvremove"),
    ("vgremove", "vgremove"),
    ("pvremove", "pvremove"),
    ("lvreduce", "lvreduce"),
    ("pvcreate", "pvcreate"),
]);

pub(super) const ZPOOL: Tool = Tool::new(
    &["zpool"],
    Grammar::new(Style::Gnu, "").commands(&[("create", "-d -f -n -m= -o= -O= -R= -t=")]),
    &[
        rule("disk/destroy-pool", "destroys a storage pool and every file system in it")
            .on(&[on("destroy")])
            .instead("zpool export x", "takes the pool offline; zpool import x brings it back")
            .source("zpool-destroy(8) DESCRIPTION")
            .stops(&["zpool destroy x", "zpool destroy -f x"])
            .runs(&["zpool list", "zpool export x", "zpool status destroy"]),
        rule("disk/take-into-pool", "takes disks into a pool even if something is on them")
            .on(&[on("create").with("-f").unless("-n"), on("labelclear")])
            .source("zpool-create(8) -f; zpool-labelclear(8) DESCRIPTION")
            .proposed()
            .stops(&["zpool create -f tank /dev/sdb", "zpool labelclear /dev/sdb"])
            .runs(&["zpool create tank /dev/sdb", "zpool create -fn tank /dev/sdb"]),
    ],
);

pub(super) const ZFS: Tool = Tool::new(
    &["zfs"],
    Grammar::new(Style::Gnu, "")
        .commands(&[("destroy", "-R -f -n -p -r -v -d"), ("rollback", "-R -f -r")]),
    &[
        rule("disk/destroy-dataset", "destroys a file system or a snapshot of one")
            .on(&[on("destroy").unless("-n")])
            .instead("zfs destroy -nv x", "says what would go, and destroys nothing")
            .source("zfs-destroy(8) DESCRIPTION, -n")
            .stops(&["zfs destroy x", "zfs destroy -r x", "zfs destroy -rv x@old%new"])
            .runs(&["zfs list", "zfs destroy -nv x", "zfs snapshot x@destroy"]),
        rule(
            "disk/roll-back-dataset",
            "throws away what changed in a file system since a snapshot",
        )
        .on(&[on("rollback")])
        .source("zfs-rollback(8) DESCRIPTION, -r")
        .proposed()
        .stops(&["zfs rollback x@old", "zfs rollback -r x@old"])
        .runs(&["zfs diff x@old"]),
    ],
);

pub(super) const BTRFS: Tool = Tool::new(
    &["btrfs"],
    Grammar::new(Style::Gnu, "-q|--quiet -v|--verbose --log=")
        .commands(&[
            ("subvolume delete", "-c|--commit-after -C|--commit-each -i|--subvolid="),
            ("check", "--repair --readonly -s|--super= -r|--tree-root="),
        ])
        .beginnings(),
    &[
        rule("disk/delete-subvolume", VOLUME)
            .on(&[on("subvolume delete")])
            .instead("btrfs subvolume list /", "shows the subvolumes there are")
            .source("btrfs-subvolume(8) delete; btrfs(8) COMMAND SYNTAX")
            .stops(&[
                "btrfs subvolume delete x",
                "btrfs sub del x",
                "btrfs -q subvolume delete -i 5 /mnt",
            ])
            .runs(&["btrfs subvolume list /", "btrfs subvolume create x", "btrfs scrub start /"]),
        REPAIR
            .on(&[on("check").with("--repair")])
            .stops(&["btrfs check --repair /dev/sdb1"])
            .runs(&["btrfs check /dev/sdb1", "btrfs check --readonly /dev/sdb1"]),
    ],
);

const REPAIR: Rule =
    rule("disk/repair-btrfs", "rewrites a broken file system, and may lose what can still be read")
        .instead("btrfs check --readonly /dev/sda1", "says what is wrong, and changes nothing")
        .source("btrfs-check(8) --repair: \"Do not use --repair unless you are advised to do so\"");

pub(super) const BTRFSCK: Tool = Tool::new(
    &["btrfsck"],
    Grammar::new(Style::Gnu, "--repair --readonly -s|--super= -r|--tree-root="),
    &[REPAIR
        .on(&[on("").with("--repair")])
        .stops(&["btrfsck --repair /dev/sdb1"])
        .runs(&["btrfsck /dev/sdb1"])],
);

pub(super) const DMSETUP: Tool = Tool::new(
    &["dmsetup"],
    Grammar::new(Style::Gnu, "-f|--force --deferred --retry"),
    &[rule("disk/forget-mappings", "takes away every volume and unlocked disk at once")
        .on(&[on("remove_all")])
        .instead("dmsetup ls", "shows them; dmsetup remove NAME takes away one")
        .source("dmsetup(8) remove_all \"Use with care!\"")
        .stops(&["dmsetup remove_all", "dmsetup remove_all --force"])
        .runs(&["dmsetup ls", "dmsetup remove old", "dmsetup info remove_all"])],
);

pub(super) const MDADM: Tool = Tool::new(
    &["mdadm"],
    Grammar::new(
        Style::Gnu,
        "-C|--create -n|--raid-devices= -l|--level= -x|--spare-devices= -v|--verbose -f|--force \
         --zero-superblock -D|--detail -E|--examine -S|--stop -A|--assemble",
    ),
    &[
        rule("disk/forget-raid", "wipes the record of which RAID array a disk belongs to")
            .on(&[on("").with("--zero-superblock")])
            .instead("mdadm --examine /dev/sda", "shows that record")
            .source("mdadm(8) --zero-superblock")
            .stops(&["mdadm --zero-superblock /dev/sda", "mdadm --zero --force /dev/sda"])
            .runs(&["mdadm --detail /dev/md0", "mdadm --stop /dev/md0"]),
        rule("disk/make-raid", "makes a RAID array out of disks, over what is on them")
            .on(&[on("").with("--create")])
            .instead("mdadm --examine /dev/sda", "shows whether a disk is part of an array already")
            .source("mdadm(8) CREATE MODE")
            .stops(&["mdadm --create /dev/md0 -l 1 -n 2 /dev/sda /dev/sdb"])
            .runs(&["mdadm --assemble --scan"]),
    ],
);

pub(super) const CRYPTSETUP: Tool = Tool::new(
    &["cryptsetup"],
    Grammar::new(Style::Gnu, "-q|--batch-mode -d|--key-file= --type= --header= -v|--verbose"),
    &[rule(
        "disk/lock-forever",
        "replaces or erases the keys of an encrypted disk, so that nothing opens it",
    )
    .on(&[on("luksFormat|erase|luksErase").word(is_device)])
    .instead("cryptsetup luksDump /dev/sda", "shows the keys there are")
    .source("cryptsetup-luksFormat(8) DESCRIPTION; cryptsetup(8) ERASE")
    .stops(&[
        "cryptsetup luksFormat /dev/sda",
        "cryptsetup -q luksFormat --type luks2 /dev/sda key",
        "cryptsetup erase /dev/sda",
        "cryptsetup luksErase /dev/sda",
    ])
    .runs(&[
        "cryptsetup open /dev/sda x",
        "cryptsetup luksFormat vault.img",
        "cryptsetup luksDump /dev/sda",
    ])],
);
