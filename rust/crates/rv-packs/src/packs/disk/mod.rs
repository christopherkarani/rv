//! Disks: tools that write over a disk, a partition or a volume.
//!
//! These lose data too, and run because the owner wants it so: `newfs_*`,
//! `asr --erase`, `gpt destroy`, `tmutil delete`, `zfs rollback`, `pvcreate`
//! and `zpool create -f`.

mod mac;
mod partitions;
mod volumes;
mod write;

use rv_shell::Word;

use crate::Pack;

pub(crate) const PACK: Pack = Pack {
    id: "disk",
    title: "Disks and volumes",
    also: &["disks", "volumes", "lvm", "raid"],
    always_on: true,
    tools: &[
        write::DD,
        write::COPIES,
        write::REDIRECTS,
        write::MKFS,
        write::MKE2FS,
        write::MKSWAP,
        write::SHRED,
        write::BLKDISCARD,
        write::NVME,
        write::HDPARM,
        partitions::FDISK,
        partitions::SFDISK,
        partitions::SGDISK,
        partitions::PARTED,
        partitions::WIPEFS,
        volumes::LVM,
        volumes::ZPOOL,
        volumes::ZFS,
        volumes::BTRFS,
        volumes::BTRFSCK,
        volumes::DMSETUP,
        volumes::MDADM,
        volumes::CRYPTSETUP,
        mac::DISKUTIL,
    ],
};

/// What stands on a disk is gone.
const ERASES: &str = "erases a disk or a part of one, with everything on it";

/// Whether a word is a disk, a part of one, or a volume, by the names Linux
/// (admin-guide/devices.txt) and macOS (diskutil(8) DEVICES) give them, or
/// `/dev/` and a variable.
fn is_disk(word: &Word) -> bool {
    const NAMES: [&str; 16] = [
        "sd", "hd", "vd", "xvd", "nvme", "mmcblk", "disk", "rdisk", "md", "dm-", "mapper/", "nbd",
        "bcache", "drbd", "zvol/", "$",
    ];
    let Some(name) = word.text.strip_prefix("/dev/") else { return false };
    NAMES.iter().any(|start| name.starts_with(start))
}

/// The same for tools that take nothing but disks and images of them: any
/// device that is not backed by a file or by memory, also `/dev/vg/home`, and
/// a variable on its own.
fn is_device(word: &Word) -> bool {
    const HARMLESS: [&str; 7] = ["loop", "ram", "zram", "null", "zero", "fd", "std"];
    let name = word.text.strip_prefix("/dev/");
    let is_real = |name: &str| !HARMLESS.iter().any(|start| name.starts_with(start));
    word.is_unknown() || name.is_some_and(is_real)
}

/// A disk in the words of a Mac's own tools, where `/dev/` may be left out.
fn is_mac_disk(path: &str) -> bool {
    let name = path.strip_prefix("/dev/").unwrap_or(path);
    name.strip_prefix("disk")
        .or_else(|| name.strip_prefix("rdisk"))
        .is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
}
