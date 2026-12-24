//! Tools that write a file system, zeros or an image over a disk.

use rv_shell::Word;

use super::{ERASES, is_device, is_disk};
use crate::index::REDIRECT;
use crate::{Call, Grammar, Rule, Style, Tool, on, rule};

const NONE: Grammar = Grammar::new(Style::Words, "");

pub(super) const DD: Tool = Tool::new(&["dd"], NONE, OVERWRITE);

pub(super) const COPIES: Tool = Tool::new(
    &["cp", "tee"],
    Grammar::new(Style::Gnu, "-a|--append -S|--suffix= -t|--target-directory="),
    OVERWRITE,
);

pub(super) const REDIRECTS: Tool = Tool::new(&[REDIRECT], NONE, OVERWRITE);

const OVERWRITE: &[Rule] =
    &[rule("disk/overwrite", "writes over a disk or a part of one, with everything on it")
        .on(&[on("").when(writes_to_a_disk)])
        .source("dd(1) of=FILE; tee(1); cp(1); bash(1) Redirecting Output")
        .stops(&[
            "dd if=/dev/zero of=/dev/disk2",
            "dd bs=4M if=x.img of=/dev/sda status=progress",
            "sudo dd of=/dev/nvme0n1 if=x.img",
            "cat x > /dev/disk2",
            "cat x >> /dev/sda1",
            "xzcat x.img.xz | sudo dd of=/dev/mmcblk0",
            "xzcat x.img.xz | sudo tee /dev/sdb > /dev/null",
            "tee /dev/sda < x",
            "cp x.img /dev/rdisk2",
            "echo x > /dev/disk/by-id/usb-a",
            "dd if=x.img of=/dev/$DISK",
            "dd if=x.img of=\"$DISK\"",
        ])
        .runs(&[
            "dd if=/dev/zero of=file bs=1m count=10",
            "dd if=/dev/sda of=x.img",
            "dd if=/dev/urandom of=/dev/null",
            "dd if=/dev/zero of=\"$DIR/file\"",
            "dd if=/dev/zero of=$(mktemp)",
            "cp /dev/sda x.img",
            "cat /dev/sda > x.img",
            "make > /dev/null 2> /dev/stderr",
            "echo x | tee /dev/tty",
            "echo AT > /dev/ttyUSB0",
            "echo x > dev/sda",
            "echo 'dd of=/dev/sda'",
        ])];

fn writes_to_a_disk(call: &Call<'_>) -> bool {
    let words = call.words();
    let by_words = match call.run.program() {
        "dd" => {
            words.iter().filter_map(|word| written(word)).any(|to| is_disk(&to) || to.is_unknown())
        }
        "tee" => words.iter().any(|word| is_disk(word)),
        "cp" => words.last().is_some_and(|word| is_disk(word)),
        _ => false,
    };
    let writes = |kind| kind != rv_shell::RedirectKind::Read;
    by_words || call.run.redirects.iter().any(|r| writes(r.kind) && is_disk(&r.target))
}

/// What `dd` writes to: `of=FILE`.
fn written(word: &Word) -> Option<Word> {
    let to = word.text.strip_prefix("of=")?;
    Some(Word { exact: word.exact, ..Word::plain(to) })
}

/// `mkfs.vfat -n` is a label and `mke2fs -n` a trial, so only the second
/// grammar has it.
pub(super) const MKFS: Tool =
    Tool::new(&["mkfs"], Grammar::new(Style::Gnu, "-t|--type= -V|--verbose -L="), FORMAT);

pub(super) const MKE2FS: Tool = Tool::new(
    &["mke2fs", "mkfs.ext2", "mkfs.ext3", "mkfs.ext4"],
    Grammar::new(
        Style::Gnu,
        "-c -l= -b= -C= -d= -D -g= -G= -i= -I= -j -J= -N= -n -m= -o= -O= -q -r= -E= -v -F -L= \
         -M= -S -t= -T= -U= -V -e= -z=",
    ),
    FORMAT,
);

const FORMAT: &[Rule] = &[rule("disk/format", ERASES)
    .on(&[on("").unless("-n").word(is_device)])
    .instead("lsblk -f", "shows what is on each disk now")
    .source("mkfs(8) DESCRIPTION; mke2fs(8) -n")
    .stops(&[
        "mkfs.ext4 /dev/sdb1",
        "mkfs -t ext4 /dev/sdb1",
        "mkfs.ext4 -F -L data /dev/vg0/home",
        "mkfs.vfat -n BOOT /dev/sda1",
        "mke2fs -t ext4 /dev/sdb1",
        "/sbin/mkfs.xfs -f /dev/nvme0n1p2",
        "mkfs.ext4 \"$DEV\"",
    ])
    .runs(&[
        "mkfs.ext4 disk.img",
        "mkfs.ext4 -n /dev/sdb1",
        "mkfs.ext4 /dev/loop0",
        "mkfs.ext4 $DIR/disk.img",
        "mkfs.ext4 --help",
        "man mkfs.ext4",
    ])];

pub(super) const MKSWAP: Tool = Tool::new(
    &["mkswap"],
    Grammar::new(Style::Gnu, "-L|--label= -p|--pagesize= -U|--uuid= -o|--offset= -s|--size="),
    &[rule("disk/make-swap", ERASES)
        .on(&[on("").word(is_device)])
        .source("mkswap(8) DESCRIPTION")
        .proposed()
        .stops(&["mkswap /dev/sda2"])
        .runs(&["mkswap swapfile"])],
);

pub(super) const SHRED: Tool = Tool::new(
    &["shred"],
    Grammar::new(Style::Gnu, "-n|--iterations= -s|--size= --random-source= -u --remove[=]"),
    &[rule("disk/shred", ERASES)
        .on(&[on("").word(is_disk)])
        .source("shred(1) DESCRIPTION")
        .proposed()
        .stops(&["shred -n 1 /dev/sda"])
        .runs(&["shred a", "shred -u notes.txt"])],
);

pub(super) const BLKDISCARD: Tool = Tool::new(
    &["blkdiscard"],
    Grammar::new(Style::Gnu, "-o|--offset= -l|--length= -p|--step="),
    &[rule("disk/discard", ERASES)
        .on(&[on("").word(is_device)])
        .instead("lsblk -f", "shows what is on each disk now")
        .source("blkdiscard(8) \"All data in the discarded region on the device will be lost!\"")
        .stops(&["blkdiscard /dev/sda", "blkdiscard -f -o 0 /dev/sda", "blkdiscard $DISK"])
        .runs(&["blkdiscard --help", "blkdiscard /dev/loop0", "fstrim -v /"])],
);

pub(super) const NVME: Tool = Tool::new(
    &["nvme"],
    Grammar::new(Style::Gnu, "-n|--namespace-id= -o|--output-format= -v|--verbose"),
    &[rule("disk/nvme-erase", ERASES)
        .on(&[on("format|sanitize|delete-ns")])
        .instead("nvme list", "shows the drives and how full they are")
        .source("nvme-format(1) DESCRIPTION; nvme-sanitize(1); nvme-delete-ns(1)")
        .stops(&[
            "nvme format /dev/nvme0n1",
            "nvme format -s 1 /dev/nvme0n1",
            "nvme sanitize -a 2 /dev/nvme0",
            "nvme delete-ns /dev/nvme0 -n 1",
        ])
        .runs(&["nvme list", "nvme format --help", "nvme smart-log /dev/nvme0"])],
);

pub(super) const HDPARM: Tool = Tool::new(
    &["hdparm"],
    Grammar::new(
        Style::Gnu,
        "--security-erase= --security-erase-enhanced= --trim-sector-ranges \
         --trim-sector-ranges-stdin --dco-restore --set-sector-size= --user-master=",
    ),
    &[rule("disk/drive-erase", "tells a drive to erase itself")
        .on(&[on("").with(
            "--security-erase|--security-erase-enhanced|--trim-sector-ranges|\
             --trim-sector-ranges-stdin|--dco-restore|--set-sector-size",
        )])
        .source(
            "hdparm(8) --security-erase, --trim-sector-ranges, --dco-restore, --set-sector-size",
        )
        .stops(&[
            "hdparm --security-erase x /dev/sda",
            "hdparm --user-master u --security-erase-enhanced x /dev/sda",
            "hdparm --please-destroy-my-drive --trim-sector-ranges 0:8 /dev/sda",
        ])
        .runs(&["hdparm -I /dev/sda", "hdparm -tT /dev/sda", "hdparm --dco-identify /dev/sda"])],
);
