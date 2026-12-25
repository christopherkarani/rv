//! Keeping has to be over before the agent notices.
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::print_stderr)]

mod common;

use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use common::World;

/// One test at a time, so that each has the disk for itself.
fn alone() -> MutexGuard<'static, ()> {
    static DISK: Mutex<()> = Mutex::new(());
    DISK.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Many small files, a hundred to a folder, as in a source tree.
fn many(world: &World, count: usize) {
    for number in 0..count {
        let folder = world.project.join(format!("many/{:04}", number / 100));
        if number % 100 == 0 {
            std::fs::create_dir_all(&folder).unwrap();
        }
        std::fs::write(folder.join(number.to_string()), vec![b'x'; 200 + number % 3_000]).unwrap();
    }
}

#[test]
fn twenty_thousand_small_files_are_kept_in_time() {
    let _alone = alone();
    let world = World::empty();
    many(&world, 20_000);
    // The best of three: the machine may be busy with something else.
    let best = (0..3).map(|_| {
        let start = Instant::now();
        let copy = world.keep("rm -rf many").unwrap();
        (start.elapsed(), copy)
    });
    let (time, copy) = best.min_by_key(|(time, _)| *time).unwrap();
    eprintln!("20,000 files, {} MB: kept in {time:?}", copy.bytes >> 20);
    assert_eq!(copy.missing, Vec::<String>::new());
    assert_eq!(
        copy.files.iter().map(|f| (f.entries, f.folders)).collect::<Vec<_>>(),
        [(20_201, 201)]
    );
    assert!(time < Duration::from_secs(2), "{time:?}");
    world.run("rm -rf many");
    let start = Instant::now();
    let back = world.undo(&copy);
    eprintln!("put back in {:?}", start.elapsed());
    assert_eq!((back.files, back.left.len()), (20_000, 0));
    let start = Instant::now();
    assert_eq!(world.keeper.list().unwrap().len(), 4);
    eprintln!("listed in {:?}", start.elapsed());
}

#[test]
fn two_hundred_thousand_files_stop_at_the_budget() {
    let _alone = alone();
    let world = World::empty();
    world.run("mkdir many && cd many && seq 1 200000 | split -l 1 -a 5 - f");
    let start = Instant::now();
    let copy = world.keep("rm -rf many").unwrap();
    let time = start.elapsed();
    let kept: u64 = copy.files.iter().map(|f| f.entries).sum();
    eprintln!("200,000 files: {kept} kept in {time:?}: {:?}", copy.missing);
    assert!(time < Duration::from_millis(2_600), "{time:?}");
    assert!(kept <= 50_000);
    let why = if kept == 50_000 {
        "rv keeps up to 50,000 files before a command"
    } else {
        "copying took longer than 2 seconds"
    };
    assert_eq!(copy.missing, [format!("The rest of many was not kept: {why}.")]);
    // What was kept comes back.
    world.run("rm -rf many");
    let back = world.undo(&copy);
    assert_eq!((back.files as u64 + 1, back.left.len()), (kept, 0));
}

#[test]
fn a_command_that_takes_nothing_away_costs_next_to_nothing() {
    let _alone = alone();
    let world = World::new();
    for command in [
        "git status",
        "cargo build 2>&1 | tail -5",
        "ls -la src",
        "git checkout -b x",
        "echo x > new.txt",
    ] {
        let start = Instant::now();
        for _ in 0..100 {
            assert_eq!(world.keep(command), None);
        }
        let time = start.elapsed() / 100;
        eprintln!("{command}: {time:?}");
        // Starting Git once takes longer than this.
        assert!(time < Duration::from_millis(2), "{command}: {time:?}");
    }
}
