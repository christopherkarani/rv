//! Disks: tools that write over a disk, a partition or a volume.

mod mac;
mod partitions;
mod volumes;
mod write;

use crate::Pack;

pub(crate) const PACK: Pack = Pack {
    id: "disk",
    title: "Disks and volumes",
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
        volumes::MDADM,
        volumes::CRYPTSETUP,
        mac::DISKUTIL,
        mac::NEWFS,
        mac::ASR,
        mac::GPT,
        mac::TMUTIL,
    ],
};

/// What stands on a disk is gone.
const ERASES: &str = "erases a disk or a part of one, with everything on it";

/// Whether a path is a disk, a part of one, or a volume, by the names Linux
/// (admin-guide/devices.txt) and macOS (diskutil(8) DEVICES) give them.
fn is_disk(path: &str) -> bool {
    const NAMES: [&str; 15] = [
        "sd", "hd", "vd", "xvd", "nvme", "mmcblk", "disk", "rdisk", "md", "dm-", "mapper/", "nbd",
        "bcache", "drbd", "zvol/",
    ];
    let Some(name) = path.strip_prefix("/dev/") else { return false };
    NAMES.iter().any(|start| name.starts_with(start))
}

/// The same for tools that take nothing but disks and images of them: any
/// device that is not backed by a file or by memory, also `/dev/vg/home`.
fn is_device(path: &str) -> bool {
    path.strip_prefix("/dev/").is_some_and(|name| {
        !["loop", "ram", "zram", "null", "zero", "fd", "std"].iter().any(|s| name.starts_with(s))
    })
}

/// A disk in the words of a Mac's own tools, where `/dev/` may be left out.
fn is_mac_disk(path: &str) -> bool {
    let name = path.strip_prefix("/dev/").unwrap_or(path);
    name.strip_prefix("disk")
        .or_else(|| name.strip_prefix("rdisk"))
        .is_some_and(|rest| rest.starts_with(|c: char| c.is_ascii_digit()))
}
