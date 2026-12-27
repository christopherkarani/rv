//! This computer: what ends everything that runs on it at once.
//!
//! One program, one group of them or one tmux session may always be ended.
//! These names count only where a command starts: they are what a test hands a
//! guard as text, and `shutdown` is a word of many other tools.

use crate::{Call, Grammar, Pack, Rule, Style, Tool, on, rule};

pub(crate) const PACK: Pack = Pack {
    id: "computer",
    title: "Ending everything on this computer",
    also: &[],
    always_on: true,
    tools: &[KILL, PKILL, KILLALL, TMUX, SHUTDOWN, REBOOT, SYSTEMCTL, INIT, LAUNCHCTL],
};

const fn end_everything() -> Rule {
    rule("computer/end-everything", "ends every program you have running, with unsaved work")
}

const KILL: Tool = Tool::new(
    &["kill"],
    Grammar::new(Style::Words, ""),
    &[end_everything()
        .on(&[on("").when(kills_all)])
        .source(
            "kill(1) \"-1: All processes with a PID larger than 1 are signaled\"; bash(1) kill -s, \
             -n, -l",
        )
        .stops(&[
            "kill -9 -1",
            "kill -KILL -1",
            "kill -s TERM -1",
            "kill -n 9 -1",
            "kill -- -1",
            "kill -1 -1",
            "sudo /bin/kill -9 -- -1",
            "kill -9 4242 -1",
        ])
        .runs(&[
            "kill 4242",
            "kill -9 $PID",
            "kill -1 4242",
            "kill -HUP $(cat app.pid)",
            "kill -- -4242",
            "kill -9 -$PGID",
            "kill 0",
            "kill -0 -1",
            "kill -l -1",
            "kill -9 %1",
            "echo kill -9 -1",
        ])],
)
.common_word();

/// Whether `-1` stands where a process does, and not as the signal: signal 1
/// is written the same.
fn kills_all(call: &Call) -> bool {
    let mut words = call.words().iter().map(|word| word.text.as_str());
    let mut signal = "TERM";
    let first = match words.next() {
        None | Some("-l" | "-L" | "--list" | "--table") => return false,
        Some("-s" | "-n" | "--signal") => {
            signal = words.next().unwrap_or("");
            None
        }
        Some("--") => None,
        Some(option) if option.starts_with('-') => {
            signal = option.trim_start_matches('-');
            None
        }
        process => process,
    };
    signal != "0" && first.into_iter().chain(words).any(|process| process == "-1")
}

const PKILL: Tool = Tool::new(
    &["pkill"],
    Grammar::new(
        Style::Gnu,
        "-u|--euid= -U|--uid= -G|--group= -P|--parent= -F|--pidfile= -g|--pgroup= -s|--session= \
         -t|--terminal= -d|--delimiter= --signal= --ns= --nslist= -r|--runstates= --cgroup= --env= \
         -O|--older=",
    ),
    &[end_everything()
        .on(&[on("")
            .with("--euid|--uid")
            .unless("--group|--parent|--pidfile|--pgroup|--session|--terminal|--cgroup|--env")
            .when(|call| call.words().is_empty())])
        .source("pkill(1) -u, -U: without a pattern, every process of that user")
        .stops(&["pkill -u $USER", "pkill -9 -u chris", "pkill -KILL -U 501"])
        .runs(&["pkill -u $USER node", "pkill -f vite", "pkill -u $USER -t pts/3"])],
)
.common_word();

const KILLALL: Tool = Tool::new(
    &["killall"],
    Grammar::new(
        Style::Gnu,
        "-u|--user= -s|--signal= -t= -c= -y|--younger-than= -o|--older-than= -n|--ns= \
         -Z|--context=",
    ),
    &[end_everything()
        .on(&[on("").with("--user").when(|call| call.words().is_empty())])
        .source("killall(1) -u: \"Command names are optional\"")
        .stops(&["killall -u $USER", "killall -9 -u chris"])
        .runs(&["killall node", "killall -u $USER node", "killall -9 Dock"])],
)
.common_word();

const TMUX: Tool = Tool::new(
    &["tmux"],
    Grammar::new(Style::Gnu, "-c= -f= -L= -S= -T= -2 -C -D -l -N -u -v -V"),
    &[rule("computer/end-terminals", "ends every tmux session, with all that runs in them")
        .on(&[on("").when(ends_the_server)])
        .instead("tmux kill-session -t NAME", "ends one session only")
        .source(
            "tmux(1) kill-server: \"Kill the tmux server and clients and destroy all sessions\"",
        )
        .stops(&[
            "tmux kill-server",
            "tmux -u kill-server",
            "tmux -L default kill-server",
            "tmux detach \\; kill-server",
        ])
        .runs(&[
            "tmux kill-session -t build",
            "tmux ls",
            "tmux -L tests kill-server",
            "tmux -S /tmp/tests.sock kill-server",
            "tmux display-message kill-server",
        ])],
)
.common_word();

/// Whether it is the server with the person's own sessions. One with a socket
/// of its own was started for a purpose, such as a test.
fn ends_the_server(call: &Call) -> bool {
    let mut others = call.values("-L").chain(call.values("-S"));
    if others.any(|socket| socket.rsplit('/').next() != Some("default")) {
        return false;
    }
    let words = call.words();
    let starts = |at: usize| {
        let before = at.checked_sub(1).and_then(|at| words.get(at));
        before.is_none_or(|word| word.text.ends_with(';'))
    };
    // tmux takes the beginning of a name that only one command has.
    let ends = |text: &str| text.len() > 6 && "kill-server".starts_with(text.trim_end_matches(';'));
    words.iter().enumerate().any(|(at, word)| starts(at) && ends(&word.text))
}

const fn shut_down() -> Rule {
    rule("computer/shut-down", "turns the computer off or restarts it, with all that runs on it")
}

const SHUTDOWN: Tool = Tool::new(
    &["shutdown"],
    Grammar::new(
        Style::Gnu,
        "-h -H|--halt -P|--poweroff -p -r|--reboot -k -s -c --show --no-wall -o -n -q -f",
    ),
    &[shut_down()
        .on(&[on("").unless("-c|-k|-s|--show")])
        .source("shutdown(8), systemd: -c cancels, -k only warns, --show; macOS: -s sleeps")
        .stops(&["shutdown -h now", "sudo shutdown -r +5", "shutdown now", "shutdown"])
        .runs(&[
            "shutdown -c",
            "shutdown -k now",
            "shutdown --show",
            "shutdown --help",
            "sudo shutdown -s now",
            "./shutdown.sh",
            "npm run shutdown now",
            "xcrun simctl shutdown all",
        ])],
)
.common_word();

const REBOOT: Tool = Tool::new(
    &["reboot", "halt", "poweroff"],
    Grammar::new(
        Style::Gnu,
        "-f|--force -w|--wtmp-only -d|--no-wtmp -p|--poweroff --halt --reboot",
    ),
    &[shut_down()
        .on(&[on("").unless("--wtmp-only")])
        .source("halt(8), systemd: -w only writes a record; macOS reboot(8)")
        .stops(&["reboot", "sudo reboot -f", "halt -p", "sudo poweroff"])
        .runs(&["reboot --help", "reboot -w", "adb reboot bootloader", "vagrant halt web"])],
)
.common_word();

const SYSTEMCTL: Tool = Tool::new(
    &["systemctl"],
    Grammar::new(
        Style::Gnu,
        "-H|--host= -M|--machine= -t|--type= --state= -p|--property= -P= --job-mode= \
         --check-inhibitors= --kill-whom= --kill-value= -s|--signal= --what= --preset-mode= \
         --root= --image= --image-policy= -n|--lines= -o|--output= --firmware-setup= \
         --boot-loader-menu= --boot-loader-entry= --reboot-argument= --plain --timestamp= \
         --drop-in= --when= --message= --dry-run -f|--force --user",
    ),
    &[shut_down()
        .on(&[
            on("poweroff|reboot|halt|kexec|soft-reboot|rescue|emergency")
                .unless("--dry-run|--when=cancel|--when=show"),
            on("start|isolate").word(|word| {
                ["poweroff", "reboot", "halt", "kexec", "rescue", "emergency"]
                    .iter()
                    .any(|name| word.text.strip_suffix(".target") == Some(name))
            }),
        ])
        .source("systemctl(1) System Commands, --when, --dry-run")
        .stops(&[
            "systemctl poweroff",
            "sudo systemctl reboot -i",
            "systemctl isolate rescue.target",
        ])
        .runs(&[
            "systemctl restart nginx",
            "systemctl status reboot.target",
            "systemctl reboot --dry-run",
            "systemctl reboot --when=cancel",
            "systemctl --user stop halt",
        ])],
)
.common_word();

const INIT: Tool = Tool::new(
    &["init", "telinit"],
    Grammar::new(Style::Words, ""),
    &[shut_down()
        .on(&[on("0|6")])
        .source("telinit(8): 0 powers off, 6 reboots")
        .stops(&["init 0", "sudo telinit 6"])
        .runs(&["init", "telinit q", "npm init 0"])],
)
.common_word();

const LAUNCHCTL: Tool = Tool::new(
    &["launchctl"],
    Grammar::new(Style::Words, ""),
    &[shut_down()
        .on(&[on("reboot")])
        .source("launchctl(1) reboot [system|userspace|halt|logout|apps]")
        .stops(&["sudo launchctl reboot", "launchctl reboot logout"])
        .runs(&["launchctl list", "launchctl kickstart -k gui/501/com.example.reboot"])],
)
.common_word();
