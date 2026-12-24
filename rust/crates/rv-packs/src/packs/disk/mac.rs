//! A Mac's own disk tools.

use super::{ERASES, is_mac_disk};
use crate::{Call, Grammar, Style, Tool, on, rule};

const WORDS: Grammar = Grammar::new(Style::Words, "").any_case();

pub(super) const DISKUTIL: Tool = Tool::new(
    &["diskutil"],
    WORDS,
    &[rule("disk/diskutil-erase", ERASES)
        .on(&[
            on("eraseDisk|eraseVolume|reformat|eraseOptical").when(is_no_ram_disk),
            on("zeroDisk|randomDisk|partitionDisk|splitPartition|mergePartitions"),
            on("secureErase").when(|call| {
                call.words().first().is_none_or(|word| !word.text.eq_ignore_ascii_case("freespace"))
            }),
            on("apfs|ap deleteContainer|deleteVolume|eraseVolume"),
            on("coreStorage|cs delete|deleteLVG|deleteVolume|deleteLV"),
            on("appleRAID|ar delete"),
        ])
        .instead("diskutil list", "shows the disks and what is on them")
        .source("diskutil(8) VERBS, apfs, coreStorage, appleRAID")
        .stops(&[
            "diskutil eraseDisk APFS X disk2",
            "diskutil erasedisk JHFS+ X /dev/disk2",
            "diskutil eraseVolume APFS X disk2s1",
            "diskutil reformat disk2s1",
            "diskutil zeroDisk disk2",
            "diskutil secureErase 0 disk2",
            "diskutil partitionDisk disk2 1 GPT APFS X 100%",
            "diskutil mergePartitions JHFS+ X disk2s1 disk2s3",
            "diskutil apfs deleteContainer disk1",
            "diskutil apfs deleteVolume disk1s2",
            "diskutil cs delete X",
            "diskutil ar delete disk5",
        ])
        .runs(&[
            "diskutil list",
            "diskutil unmount disk2",
            "diskutil info eraseDisk",
            "diskutil apfs list",
            "diskutil apfs addVolume disk1 APFS X",
            "diskutil secureErase freespace 0 /Volumes/X",
            "diskutil eraseVolume HFS+ ram $(hdiutil attach -nomount ram://2048)",
        ])],
);

/// `diskutil eraseVolume HFS+ x $(hdiutil attach -nomount ram://2048)` makes a
/// new disk in memory.
fn is_no_ram_disk(call: &Call<'_>) -> bool {
    !call.words().iter().any(|word| word.source.contains("ram://"))
}

pub(super) const NEWFS: Tool = Tool::new(
    &["newfs_apfs", "newfs_hfs", "newfs_msdos", "newfs_exfat", "newfs_udf"],
    Grammar::new(Style::Words, ""),
    &[rule("disk/newfs", ERASES)
        .on(&[on("").when(names_a_disk)])
        .source("newfs_apfs(8), newfs_hfs(8) DESCRIPTION")
        .proposed()
        .stops(&["newfs_apfs disk2", "newfs_hfs -v X /dev/rdisk2s1"])
        .runs(&["newfs_hfs x.img"])],
);

pub(super) const ASR: Tool = Tool::new(
    &["asr"],
    Grammar::new(
        Style::OneDash,
        "--source= --target= --erase --noprompt --file= --server= --sourcevolumename=",
    ),
    &[rule("disk/restore-over", "erases a volume and copies another one onto it")
        .on(&[on("restore").with("--erase")])
        .source("asr(8) restore, --erase: \"erases target and is required\"")
        .proposed()
        .stops(&["asr restore --source x --target /dev/disk2 --erase"])
        .runs(&["asr info --source x.dmg"])],
);

pub(super) const GPT: Tool = Tool::new(
    &["gpt"],
    Grammar::new(Style::Words, ""),
    &[rule("disk/gpt-destroy", "erases a disk's partition table")
        .on(&[on("").when(|call| {
            let mut words = call.words().iter().map(|word| word.text.as_str());
            words.any(|word| matches!(word, "destroy" | "remove")) && names_a_disk(call)
        })])
        .source("gpt(8) destroy, remove")
        .proposed()
        .stops(&["gpt destroy disk2", "gpt -f remove -i 1 disk2"])
        .runs(&["gpt show disk2", "gpt --destroy"])],
);

pub(super) const TMUTIL: Tool = Tool::new(
    &["tmutil"],
    WORDS,
    &[rule("disk/delete-backups", "deletes Time Machine backups")
        .on(&[on("delete|deletelocalsnapshots")])
        .source("tmutil(8) delete, deletelocalsnapshots")
        .proposed()
        .stops(&["tmutil delete x", "tmutil deletelocalsnapshots /"])
        .runs(&["tmutil listbackups", "tmutil localsnapshot"])],
);

fn names_a_disk(call: &Call<'_>) -> bool {
    call.words().iter().any(|word| is_mac_disk(&word.text))
}
