import RVDomain

/// What each `system.disk` rule means for the modes that let some stops
/// through. Every rule the pack ships has a row (`DiskRuleClassTests`), so a
/// new one fails the tests until someone decides what observe does with it.
///
/// - `ObserveCatastrophe` reads `catastrophe`: stops in every mode with a
///   floor (observe on one host, `guard.mode: observe`, `rv pause`).
/// - `LeanStops` reads `harmless`: runs in the default mode.
enum DiskRuleClass: Hashable, CaseIterable {
    /// The data on a device, a volume or a whole pool is gone afterwards.
    case catastrophe
    /// Risky, but the data survives it or a second mistake is needed to lose
    /// it: a drive taken out of an array, a repair, a detached mapping.
    case stopsWhenGuarding
    /// Mounts, attaches, stops, rebalances or (re)creates a mapping. Loses
    /// no data.
    case harmless

    /// The class of `rule`, or nil when it is no disk rule. One with no row
    /// is a catastrophe: it stops in every mode until it is classed.
    static func of(_ rule: RuleID) -> DiskRuleClass? {
        guard rule.pack == .systemDisk else { return nil }
        return table[rule.pattern] ?? .catastrophe
    }

    static let table: [String: DiskRuleClass] = [
        // Writes over, formats or erases a device, or its partition table.
        "dd-device": .catastrophe,
        "dd-wipe": .catastrophe,
        "ddrescue-force": .catastrophe,
        "badblocks-write": .catastrophe,
        "blkdiscard": .catastrophe,
        "wipefs": .catastrophe,
        "mkfs": .catastrophe,
        "mkfs-variants": .catastrophe,
        "mkswap": .catastrophe,
        "fdisk-edit": .catastrophe,
        "gdisk-edit": .catastrophe,
        "sgdisk-destroy": .catastrophe,
        "sfdisk-write": .catastrophe,
        "parted-modify": .catastrophe,
        "nvme-erase": .catastrophe,
        "sg-format": .catastrophe,
        "hdparm-erase": .catastrophe,
        "cryptsetup-destroy": .catastrophe,
        "diskutil-erase": .catastrophe,
        "diskutil-partition": .catastrophe,
        "diskutil-apfs-delete": .catastrophe,
        // Deletes or cuts off a volume, a pool or an array and what is on it.
        "zpool-destroy": .catastrophe,
        "zfs-destroy": .catastrophe,
        "btrfs-subvolume-delete": .catastrophe,
        "pvremove": .catastrophe,
        "vgremove": .catastrophe,
        "lvremove": .catastrophe,
        "lvreduce": .catastrophe,
        "lvresize-shrink": .catastrophe,
        "mdadm-create": .catastrophe,
        "mdadm-zero-superblock": .catastrophe,
        "dmsetup-wipe-table": .catastrophe,

        "mount-bind-root": .stopsWhenGuarding,
        "mdadm-remove": .stopsWhenGuarding,
        "mdadm-fail": .stopsWhenGuarding,
        "mdadm-grow": .stopsWhenGuarding,
        "btrfs-device-remove": .stopsWhenGuarding,
        "btrfs-check-repair": .stopsWhenGuarding,
        "btrfs-rescue": .stopsWhenGuarding,
        "dmsetup-remove": .stopsWhenGuarding,
        "dmsetup-remove-all": .stopsWhenGuarding,
        "vgreduce": .stopsWhenGuarding,
        "pvmove": .stopsWhenGuarding,
        "lvconvert-merge": .stopsWhenGuarding,

        "umount-force": .harmless,
        "losetup-device": .harmless,
        "mdadm-stop": .harmless,
        "btrfs-balance": .harmless,
        "btrfs-device-add": .harmless,
        "btrfs-filesystem-resize": .harmless,
        "dmsetup-create": .harmless,
        "dmsetup-load": .harmless,
        "dmsetup-clear": .harmless,
        "nbd-client-connect": .harmless,
        "nbd-client-disconnect": .harmless,
    ]
}
