//! Every row of the Swift rv's `CommandLineRedactionTests` and
//! `KeyRedactionCorpusTests`.

use super::command;

#[test]
fn credentials_are_hidden_in_every_form_they_travel_in() {
    for (text, shown, secret) in [
        (
            "curl -u bob:hunter2 https://api.example.com",
            "curl -u bob:[redacted] https://api.example.com",
            "hunter2",
        ),
        (
            "curl --user=bob:hunter2 https://api.example.com",
            "curl --user=bob:[redacted] https://api.example.com",
            "hunter2",
        ),
        (
            "git clone https://bob:hunter2@git.example.com/repo.git",
            "git clone https://bob:[redacted]@git.example.com/repo.git",
            "hunter2",
        ),
        (
            "git push https://bob:p@ss@git.example.com/r main",
            "git push https://bob:[redacted]@git.example.com/r main",
            "p@ss",
        ),
        ("mysql -phunter2 -u root shop", "mysql -p[redacted] -u root shop", "hunter2"),
        (
            "cd /srv && mysqldump -p'hunter2' shop",
            "cd /srv && mysqldump -p[redacted]' shop",
            "hunter2",
        ),
        ("pg_dump --password hunter2 shop", "pg_dump --password [redacted] shop", "hunter2"),
        ("deploy --api-key abc123 --env prod", "deploy --api-key [redacted] --env prod", "abc123"),
        (
            "curl -H 'X-Api-Key: abc123' https://api.example.com",
            "curl -H 'X-Api-Key: [redacted]' https://api.example.com",
            "abc123",
        ),
        (
            "curl -H 'X-Api-Key:abc123' https://api.example.com",
            "curl -H 'X-Api-Key:[redacted]' https://api.example.com",
            "abc123",
        ),
        (
            "curl -H \"Authorization: Basic Ym9iOmh1bnRlcjI=\" https://api.example.com",
            "curl -H \"Authorization: [redacted] [redacted]\" https://api.example.com",
            "Ym9iOmh1bnRlcjI=",
        ),
        (
            "curl --header=X-Auth-Token:abc123 https://api.example.com",
            "curl --header=X-Auth-Token:[redacted] https://api.example.com",
            "abc123",
        ),
        (
            "docker exec db mysql -phunter2 shop",
            "docker exec db mysql -p[redacted] shop",
            "hunter2",
        ),
        (
            "kubectl exec pod -- mysql -phunter2 shop",
            "kubectl exec pod -- mysql -p[redacted] shop",
            "hunter2",
        ),
        ("sh -c \"mysql -phunter2 shop\"", "sh -c \"mysql -p[redacted] shop\"", "hunter2"),
        ("sudo -u root mysql -phunter2 shop", "sudo -u root mysql -p[redacted] shop", "hunter2"),
        (
            "curl -ubob:hunter2 https://api.example.com",
            "curl -ubob:[redacted] https://api.example.com",
            "hunter2",
        ),
        (
            "sshpass -p hunter2 ssh host.example",
            "sshpass -p [redacted] ssh host.example",
            "hunter2",
        ),
        ("sshpass -phunter2 ssh host.example", "sshpass -p[redacted] ssh host.example", "hunter2"),
        (
            "redis-cli -h cache -a hunter2 get k",
            "redis-cli -h cache -a [redacted] get k",
            "hunter2",
        ),
        (
            "docker login -u bob -p hunter2 registry.example",
            "docker login -u bob -p [redacted] registry.example",
            "hunter2",
        ),
        (
            "gh auth login --token hunter2 --hostname h",
            "gh auth login --token [redacted] --hostname h",
            "hunter2",
        ),
        (
            "psql --password=\"hunter SECRETV7\" db",
            "psql --password=[redacted] [redacted]\" db",
            "SECRETV7",
        ),
        (
            "PGPASSWORD=\"pa ss SECRETV9\" psql",
            "PGPASSWORD=[redacted] [redacted] [redacted]\" psql",
            "SECRETV9",
        ),
        (
            "export API_TOKEN=\"part1 SECRETV10\"",
            "export API_TOKEN=[redacted] [redacted]\"",
            "SECRETV10",
        ),
        (
            "curl --user=\"bob:my hunter2\" https://x.example",
            "curl --user=\"bob:[redacted] [redacted]\" https://x.example",
            "hunter2",
        ),
        ("export SECRETS=\"a SECRETV11\"", "export SECRETS=[redacted] [redacted]\"", "SECRETV11"),
        (
            "DB_PASSWORDS=\"a SECRETV12\" ./migrate",
            "DB_PASSWORDS=[redacted] [redacted]\" ./migrate",
            "SECRETV12",
        ),
        (
            "API_KEYS=\"k1 SECRETV13\" ./serve",
            "API_KEYS=[redacted] [redacted]\" ./serve",
            "SECRETV13",
        ),
        (
            "git -c http.extraheader=\"Authorization: token abc123\" fetch",
            "git -c http.extraheader=\"Authorization: token [redacted]\" fetch",
            "abc123",
        ),
        // Not in the Swift tests.
        ("GITHUB_TOKEN=abc git push", "GITHUB_TOKEN=[redacted] git push", "abc"),
        ("PASSWORD2=hunter2 ./x", "PASSWORD2=[redacted] ./x", "hunter2 "),
        (
            "curl -H 'Authorization: Bearer abc'",
            "curl -H 'Authorization: Bearer [redacted]'",
            "abc",
        ),
        (
            "curl -H Authorization: Bearer abc x",
            "curl -H Authorization: Bearer [redacted] x",
            "abc",
        ),
        ("curl -H 'Cookie: a=1; b=2' x", "curl -H 'Cookie: [redacted] [redacted]' x", "b=2"),
        (
            "aws configure set aws_secret_access_key abc",
            "aws configure set aws_secret_access_key [redacted]",
            "abc",
        ),
        (
            "tool --password 'my long one' -v",
            "tool --password '[redacted] [redacted] [redacted]' -v",
            "long",
        ),
        (
            "curl -d '{\"a\": 1, \"password\": \"x \\\"y z\"}'",
            "curl -d '{\"a\": 1, \"password\": \"[redacted]\"}'",
            "y z",
        ),
        (
            "sh -c \"curl -d '{\\\"token\\\":\\\"x y\\\"}'\"",
            "sh -c \"curl -d '{\\\"token\\\":\\\"[redacted]\\\"}'\"",
            "x y",
        ),
        ("curl -d '{\"token\":\"cut off here", "curl -d '{\"token\":\"[redacted]", "cut off"),
    ] {
        let got = command(text);
        assert_eq!(got, shown, "{text}");
        assert!(!got.contains(secret), "{text}");
    }
    let key = "-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----";
    assert_eq!(command(&format!("echo '{key}' > k.pem")), "[redacted]");
}

#[test]
fn assignments_and_known_keys_stay_hidden() {
    let token = format!("ghp_{}", "A".repeat(36));
    let shown = command(&format!("GITHUB_TOKEN={token} gh api --password=x user"));
    assert!(!shown.contains(&token) && !shown.contains("--password=x"), "{shown}");
}

#[test]
fn secrets_in_queries_and_forms_are_hidden() {
    for (text, shown) in [
        (
            "curl 'https://x.example/cb?state=1&access_token=abc123&x=2'",
            "curl 'https://x.example/cb?state=1&access_token=[redacted]&x=2'",
        ),
        (
            "curl -d 'user=bob&password=hunter2' https://x.example",
            "curl -d 'user=bob&password=[redacted]' https://x.example",
        ),
    ] {
        assert_eq!(command(text), shown);
    }
    let shown = command(
        "az storage list --connection-string \"DefaultEndpointsProtocol=https;AccountName=a;AccountKey=hunter2abc\"",
    );
    assert!(!shown.contains("hunter2abc"), "{shown}");
}

#[test]
fn ordinary_commands_are_unchanged() {
    for text in [
        "mkdir -p build && ls -u",
        "ssh -p 22 host.example",
        "git log --author bob",
        "git add -u .",
        "curl -H 'Content-Type: application/json' https://api.example.com",
        "docker login --password-stdin -u bob",
        "git clone ssh://git@github.com/org/repo.git",
        "mysql -p shop",
        "mysql -uroot -p shop",
        "llm --max-tokens 2048 prompt",
        "vault read --secret-id abc",
        "createuser --no-password bob",
        "deploy --token --verbose",
        "docker run --name mysql -p 3306:3306 mysql:8",
        "redis-cli -h cache -p 6379 ping",
        "grep -rn \"token\" src/",
        "git commit -m \"fix token refresh\"",
        "make basic test",
        "kubectl create token builder",
        "npm_config_loglevel=silent",
        "npm_config_loglevel=silent npm install",
        "--name sk-worker-0001",
        "docker run --name sk-worker-0001 alpine",
        "{\"author\":\"bob\"}",
        "curl -d '{\"author\":\"bob\"}' https://api.example.com",
        "curl -H 'Author: bob' https://api.example.com",
        "SSH_KEYS_DIR=/etc/ssh ./sync",
        // Commits, digests, UUIDs, versions, builds.
        "git checkout 3f2c9a1b7d4e5f60718293a4b5c6d7e8f9012345",
        "git show 3f2c9a1",
        "docker pull ghcr.io/org/app@sha256:9b2f4c1e0d3a5b6c7d8e9f00112233445566778899aabbccddeeff0011223344",
        "kubectl delete pod web-7f9c8d6b5-x2k4p",
        "rv log 123e4567-e89b-12d3-a456-426614174000",
        "pip install torch==2.5.1+cu121",
        "swift test --filter CommandLineRedactionTests",
        "swift test --filter ServiceRuntimeAnalyticsTests",
        "xcodebuild -scheme MyApp2 -destination 'platform=iOS Simulator,name=iPhone 16 Pro'",
        "ls ~/Library/Developer/Xcode/DerivedData/rv-abcdefghijklmnopqrstuvwxyz",
        "brew install python@3.12",
        "npm install @aws-sdk/client-s3@3.556.0",
        "cd /Users/me/CodingProjects/rv && git status",
        "gh pr view 804 --json title,body",
        "rustup target add x86_64-unknown-linux-gnu",
        "curl -fsSL https://rykanv.com/install | sh",
        "date +%Y%m%dT%H%M%SZ",
        "openssl dgst -sha256 Package.swift",
        // Not in the Swift tests.
        "ls sk-worker-1",
        "echo max_tokens=4",
        "make -j4",
        "  two  spaces\tand\na line\r\n",
        "ä \u{1F600} ñ",
        "",
        "echo \"a\\\"b\": 'c' \\",
        "://",
        "x ://@",
        "a=",
        "TOKEN= x",
    ] {
        assert_eq!(command(text), text);
    }
}

/// A small seeded generator: the same keys on every run.
struct Seeded(u64);

impl Seeded {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let z = (self.0 ^ (self.0 >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        let z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn string(&mut self, count: usize, from: &str) -> String {
        let letters = from.as_bytes();
        (0..count)
            .map(|_| char::from(letters[(self.next() % letters.len() as u64) as usize]))
            .collect()
    }
}

const LETTERS: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
const CAPITALS: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0234567";
const HEX: &str = "0123456789abcdef";

/// One fake key for each issuer. No whole key is in the source.
fn keys(random: &mut Seeded) -> Vec<String> {
    // The start, how many letters follow, and which. A real key's tail holds a
    // digit and a letter.
    let shapes = [
        ("ghp_", 36, LETTERS),
        ("gho_", 36, LETTERS),
        ("ghu_", 36, LETTERS),
        ("ghs_", 36, LETTERS),
        ("ghr_", 36, LETTERS),
        ("sk-", 48, LETTERS),
        ("sk-proj-", 64, LETTERS),
        ("sk-ant-api03-", 80, LETTERS),
        (concat!("sk_", "live_"), 24, LETTERS),
        (concat!("rk_", "live_"), 24, LETTERS),
        ("whsec_", 32, LETTERS),
        ("glpat-", 20, LETTERS),
        ("glptt-", 40, LETTERS),
        ("AKIA", 16, CAPITALS),
        ("ASIA", 16, CAPITALS),
        ("AIza", 35, LETTERS),
        ("ya29.", 60, LETTERS),
        ("dop_v1_", 64, HEX),
        ("hvs.", 90, LETTERS),
        ("fo1_", 43, LETTERS),
        ("sbp_", 40, HEX),
        ("napi_", 64, LETTERS),
        ("pscale_tkn_", 43, LETTERS),
        ("nfp_", 36, LETTERS),
        ("rnd_", 32, LETTERS),
        ("tskey-", 40, LETTERS),
        ("dckr_pat_", 27, LETTERS),
        ("pul-", 40, HEX),
        ("ops_", 60, LETTERS),
        ("hf_", 34, LETTERS),
        ("gsk_", 52, LETTERS),
        ("r8_", 37, LETTERS),
        ("pplx-", 48, LETTERS),
        ("xai-", 80, LETTERS),
        ("lsv2_pt_", 50, LETTERS),
        ("shpat_", 32, HEX),
        ("lin_api_", 40, LETTERS),
        ("ntn_", 46, LETTERS),
        ("secret_", 43, LETTERS),
        ("PMAK-", 59, LETTERS),
        ("dapi", 32, HEX),
        ("sntryu_", 64, HEX),
        ("glsa_", 40, LETTERS),
        ("phx_", 43, LETTERS),
        ("figd_", 40, LETTERS),
        ("sq0atp-", 22, LETTERS),
        ("EAAA", 60, LETTERS),
        ("ATATT", 60, LETTERS),
        ("ATBB", 32, LETTERS),
        ("AGE-SECRET-KEY-1", 58, CAPITALS),
        ("npm_", 36, LETTERS),
        ("pypi-", 80, LETTERS),
        // No start at all: left to the look of random letters.
        ("Q7", 38, LETTERS),
        ("a1", 30, HEX),
        ("f9", 46, HEX),
    ];
    let mut keys: Vec<String> = shapes
        .iter()
        .map(|(start, length, from)| {
            let two = if *from == CAPITALS { "7Q" } else { "7a" };
            let two = if matches!(*start, "Q7" | "a1" | "f9") { "" } else { two };
            format!("{start}{two}{}", random.string(length - two.len(), from))
        })
        .collect();
    let mut letters = |count| random.string(count, LETTERS);
    keys.push(format!("github_pat_11A{}_{}", letters(22), letters(59)));
    keys.push(format!("xoxb-1234567890-{}", letters(24)));
    keys.push(format!("xapp-1-A0{}", letters(30)));
    keys.push(format!("SG.{}.{}", letters(22), letters(43)));
    keys.push(format!("eyJ{}.eyJ{}.{}", "hbGciOiJIUzI1NiJ9", letters(40), letters(43)));
    keys
}

#[test]
fn every_known_key_is_hidden_wherever_it_travels() {
    let places = [
        "deploy KEY",
        "deploy --value KEY --env prod",
        "FOO=KEY ./run",
        "export SETTING=KEY",
        "curl -H 'X-Custom: KEY' https://api.example.com",
        "curl https://api.example.com/v1?foo=1&k=KEY",
        "curl -d '{\"value\":\"KEY\"}' https://api.example.com",
        "curl -d 'a=1&b=KEY' https://api.example.com",
        "echo KEY | gh auth login --with-token",
        "sh -c \"deploy 'KEY'\"",
        "printf '%s' \"KEY\" > /tmp/x",
        "git remote add origin https://KEY@github.com/org/repo.git",
    ];
    let mut random = Seeded(17);
    let mut rows = 0;
    // Ten different keys of each shape in each place.
    for place in places.iter().cycle().take(places.len() * 10) {
        for key in keys(&mut random) {
            let shown = command(&place.replace("KEY", &key));
            assert!(longest_common(&shown, &key) < 12, "{key} in {place}: {shown}");
            rows += 1;
        }
    }
    assert_eq!(rows, 60 * 12 * 10);
}

fn longest_common(text: &str, key: &str) -> usize {
    let (text, key) = (text.as_bytes(), key.as_bytes());
    (0..key.len())
        .flat_map(|from| (from + 1..=key.len()).map(move |to| (from, to)))
        .filter(|(from, to)| to - from == 12)
        .filter(|(from, to)| text.windows(12).any(|w| w == &key[*from..*to]))
        .count()
        .min(1)
        * 12
}

#[test]
fn nearly_all_random_keys_are_hidden() {
    for length in [20, 24, 32, 40, 64, 344, 2_000] {
        let mut random = Seeded(length as u64);
        let trials = if length > 100 { 100 } else { 2_000 };
        let hidden = (0..trials)
            .filter(|_| {
                let key = random.string(length, LETTERS);
                !command(&format!("deploy --value {key}")).contains(&key)
            })
            .count();
        let least = if length >= 32 { 97 } else { 90 };
        assert!(hidden * 100 >= trials * least, "{length}: {hidden} of {trials}");
    }
}

#[test]
fn any_text_is_read_without_harm() {
    let pieces = [
        "'",
        "\"",
        "\\",
        "=",
        ":",
        "://",
        "@",
        "&",
        "?",
        ";",
        "|",
        " ",
        "\n",
        "-u",
        "-H",
        "--password",
        "token",
        "Bearer",
        "ä",
        "\u{1F600}",
        "\u{0}",
        "{",
        "}",
        "x",
        "PASSWORD",
        "mysql",
        "-p",
        "[redacted]",
        "sk-",
        "\r\n",
        "\u{a0}",
    ];
    let mut random = Seeded(7);
    for _ in 0..20_000 {
        let count = random.next() % 12;
        let text: String =
            (0..count).map(|_| pieces[(random.next() % pieces.len() as u64) as usize]).collect();
        let once = command(&text);
        // What is hidden stays hidden, and nothing is made longer again and
        // again when a log is read back.
        assert!(command(&once).len() <= once.len() + 64, "{text:?}");
    }
    // Twice as much text takes about twice as long: an agent that waits too
    // long for the hook runs the command.
    for piece in [
        "a",
        "\"",
        "a=b?token=",
        "://",
        "word ",
        "-x ",
        "-p ",
        "mysql ",
        "TOKEN=abc ",
        "aB1",
        "{\"a\":",
        "x = f(a, b)\n",
        "eyJ/",
        "sk-a",
        "' ",
        "-H ",
        "a@b:c ",
    ] {
        let start = std::time::Instant::now();
        let _ = command(&piece.repeat(300_000 / piece.len()));
        assert!(start.elapsed().as_secs() < 3, "{piece:?} takes {:?}", start.elapsed());
    }
}

#[test]
fn no_key_is_shorter_than_the_shortest() {
    let shortest = super::keys::KNOWN
        .iter()
        .flat_map(|(starts, _, least, _)| starts.iter().map(move |start| start.len() + least))
        .min();
    assert_eq!(shortest, Some(super::keys::SHORTEST));
}
