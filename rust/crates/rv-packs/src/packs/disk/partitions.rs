//! Tools that change the table that says where a disk's partitions are.

use super::{is_device, is_mac_disk};
use crate::{Call, Grammar, Rule, Style, Tool, on, rule};

const LOSES: &str = "changes a disk's partition table, and with it what the disk still finds";

const fn table(id: &'static str) -> Rule {
    rule(id, LOSES).instead("lsblk", "shows the partitions there are now")
}

pub(super) const FDISK: Tool = Tool::new(
    &["fdisk", "cfdisk", "gdisk", "cgdisk"],
    Grammar::new(
        Style::Gnu,
        "-b|--sector-size= -B|--protect-boot -c|--compatibility[=] -L|--color[=] -l|--list \
         -x|--list-details --lock[=] -n|--noauto-pt --nocheck-collisions -o|--output= --bytes \
         -s|--getsz -t|--type= -u|--units[=] -C|--cylinders= -H|--heads= -S|--sectors= \
         -w|--wipe= -W|--wipe-partitions=",
    ),
    &[
        table("disk/fdisk")
            .on(&[on("")
                .unless("--list|--list-details|--getsz")
                .when(|call| call.run.program() == "fdisk" && names_a_disk(call))])
            .source("fdisk(8) DESCRIPTION, --list")
            .stops(&[
                "fdisk /dev/sda",
                "echo 'o\nw' | fdisk /dev/sda",
                "fdisk -t gpt /dev/sda",
                "fdisk -i disk2",
            ])
            .runs(&[
                "fdisk -l",
                "fdisk -l /dev/sda",
                "fdisk --list-d /dev/sda",
                "fdisk -x /dev/sda",
                "fdisk disk.img",
            ]),
        table("disk/partition-by-menu")
            .on(&[on("")
                .unless("--list")
                .when(|call| call.run.program() != "fdisk" && names_a_disk(call))])
            .source("cfdisk(8); gdisk(8); cgdisk(8)")
            .proposed()
            .stops(&["gdisk /dev/sda", "cfdisk /dev/sda"])
            .runs(&["gdisk -l /dev/sda"]),
    ],
);

fn names_a_disk(call: &Call<'_>) -> bool {
    call.words().iter().any(|word| is_device(&word.text) || is_mac_disk(&word.text))
}

pub(super) const SFDISK: Tool = Tool::new(
    &["sfdisk"],
    Grammar::new(
        Style::Gnu,
        "-N|--partno= -A|--activate --backup-pt-sectors --delete -d|--dump -g|--show-geometry \
         --show-pt-geometry -J|--json -l|--list -F|--list-free --part-attrs --part-label \
         --part-type --part-uuid --disk-id --discard-free -r|--reorder -s|--show-size \
         -T|--list-types -V|--verify --relocate= -a|--append -b|--backup --bytes --color[=] \
         -f|--force --Linux --lock[=] -n|--no-act --no-device-names --no-reread --no-tell-kernel \
         -O|--backup-file= --move-data[=] --move-use-fsync -o|--output= -q|--quiet --sector-size= \
         -u|--unit= -X|--label= -Y|--label-nested= -w|--wipe= -W|--wipe-partitions= -v|--version",
    ),
    &[table("disk/sfdisk")
        .on(&[on("")
            .unless(
                "--no-act|--list|--dump|--json|--list-free|--show-geometry|--show-pt-geometry|\
                 --show-size|--verify|--list-types|--backup-pt-sectors|--append|--activate|\
                 --part-attrs|--part-label|--part-type|--part-uuid|--disk-id|--reorder|--relocate",
            )
            .word(|word| is_device(&word.text))])
        .source("sfdisk(8) COMMANDS, --delete, --discard-free")
        .stops(&[
            "sfdisk /dev/sda < x",
            "echo ',,L' | sfdisk --force /dev/sda",
            "sfdisk --delete /dev/sda",
            "sfdisk --discard-free /dev/sda",
        ])
        .runs(&[
            "sfdisk -l /dev/sda",
            "sfdisk -d /dev/sda > table",
            "sfdisk --dump /dev/sda",
            "sfdisk -n /dev/sda < x",
            "sfdisk disk.img < x",
        ])],
);

pub(super) const SGDISK: Tool = Tool::new(
    &["sgdisk"],
    Grammar::new(
        Style::Gnu,
        "-a|--set-alignment= -A|--attributes= -b|--backup= -B|--byte-swap-name= -c|--change-name= \
         -C|--recompute-chs -d|--delete= -D|--display-alignment -e|--move-second-header \
         -E|--end-of-largest -f|--first-in-largest -F|--first-aligned-in-largest -g|--mbrtogpt \
         -G|--randomize-guids -h|--hybrid= -i|--info= -I|--align-end -j|--move-main-table= \
         -k|--move-backup-table= -l|--load-backup= -L|--list-types -m|--gpttombr= -n|--new= \
         -N|--largest-new= -o|--clear -O|--print-mbr -p|--print -P|--pretend -r|--transpose= \
         -R|--replicate= -s|--sort -S|--resize-table= -t|--typecode= -T|--transform-bsd= \
         -u|--partition-guid= -U|--disk-guid= -v|--verify -V|--version -z|--zap -Z|--zap-all",
    ),
    &[table("disk/sgdisk")
        .on(&[on("")
            .with("--zap-all|--zap|--clear|--delete|--load-backup|--replicate")
            .unless("--pretend")
            .word(|word| is_device(&word.text))])
        .source("sgdisk(8) --zap-all, --zap, --clear, --delete, --load-backup, --replicate")
        .stops(&[
            "sgdisk --zap-all /dev/sda",
            "sgdisk -Z /dev/sda",
            "sgdisk -og /dev/sda",
            "sgdisk --delete=1 /dev/sda",
            "sgdisk -d 1 -n 0:0:0 /dev/sda",
        ])
        .runs(&[
            "sgdisk -p /dev/sda",
            "sgdisk --backup=table /dev/sda",
            "sgdisk -P --zap-all /dev/sda",
            "sgdisk -Z disk.img",
        ])],
);

pub(super) const PARTED: Tool = Tool::new(
    &["parted"],
    Grammar::new(
        Style::Gnu,
        "-l|--list -m|--machine -j|--json -s|--script -f|--fix -v|--version -a|--align=",
    ),
    &[table("disk/parted")
        .on(&[on("").when(|call| {
            call.words().split_first().is_some_and(|(disk, commands)| {
                let given = commands.iter().map(|word| word.text.as_str());
                let mut names =
                    given.chain(call.run.fed.as_deref()).flat_map(str::split_whitespace);
                is_device(&disk.text) && names.any(loses_partitions)
            })
        })])
        .source("parted(8) COMMANDS, mklabel, rm; parted --help: \"mklabel,mktable\"")
        .stops(&[
            "parted /dev/sda mklabel gpt",
            "parted -s /dev/sda -- mklabel gpt mkpart root ext4 1MiB 100%",
            "parted /dev/sda 'mktable msdos'",
            "parted /dev/sda unit s rm 1",
            "echo mklabel gpt | parted /dev/sda",
        ])
        .runs(&[
            "parted -l",
            "parted /dev/sda print",
            "parted /dev/sda unit s print free",
            "parted disk.img mklabel gpt",
            "parted /dev/loop0 mklabel gpt",
        ])],
);

/// `mklabel` and its other name `mktable`, also cut short, and `rm`.
fn loses_partitions(command: &str) -> bool {
    let is_cut = |name: &str| command.len() > 2 && name.starts_with(command);
    command == "rm" || is_cut("mklabel") || is_cut("mktable")
}

pub(super) const WIPEFS: Tool = Tool::new(
    &["wipefs"],
    Grammar::new(
        Style::Gnu,
        "-a|--all -b|--backup[=] -f|--force -J|--json --lock[=] -i|--noheadings -O|--output= \
         -n|--no-act -o|--offset= -p|--parsable -q|--quiet -t|--types=",
    ),
    &[rule(
        "disk/wipefs",
        "erases the marks by which a disk's file systems and partitions are found",
    )
    .on(&[
        on("").with("--all|--offset").unless("--no-act").word(|word| is_device(&word.text)),
        on("")
            .unless("--no-act|--json|--output|--parsable|--noheadings")
            .word(|word| is_device(&word.text)),
    ])
    .instead("wipefs --no-act /dev/sda", "lists the marks and erases nothing")
    .source("wipefs(8) DESCRIPTION, --all, --no-act")
    .stops(&[
        "wipefs -a /dev/sda",
        "wipefs /dev/sda",
        "wipefs --al /dev/sda",
        "wipefs -af /dev/sda1 /dev/sda",
        "wipefs -o 0x438 /dev/sda",
    ])
    .runs(&["wipefs -n -a /dev/sda", "wipefs --json /dev/sda", "wipefs -a disk.img"])],
);
