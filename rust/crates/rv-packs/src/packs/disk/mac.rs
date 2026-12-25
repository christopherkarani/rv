//! A Mac's own disk tools.

use super::ERASES;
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
