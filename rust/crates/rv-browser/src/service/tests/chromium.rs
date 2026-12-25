//! What the browser of a box promises, against a real Chromium.

use super::world::{SITE, World};
use super::*;

fn text(answer: &Value) -> &str {
    answer["content"][0]["text"].as_str().unwrap()
}

fn is_no(answer: &Value) -> bool {
    answer["isError"] == true
}

#[test]
#[ignore = "needs RV_CHROMIUM and root"]
fn an_agent_uses_a_site_and_never_has_its_login() {
    let home = tempfile::tempdir().unwrap();
    let world = World::new(home.path().join("box"));
    let [logins, other] = two(home.path());
    let browser = Browser::new(logins.clone()).unwrap();
    let socket = home.path().join(SOCKET);
    let running = browser.start(world.command(), &[&world.hash], &socket).unwrap();
    let mut claude = End::new(browser.connect("claude").unwrap());

    // Its own pages: everything.
    assert!(text(&claude.call("open", &json!({"url": world.shop}))).contains("Shop"));
    let page = claude.call("read", &json!({}));
    assert!(text(&page).contains("heading \"Pricing\""), "{page}");
    let field = text(&page).lines().find(|line| line.contains("textbox")).unwrap();
    let reference: u64 =
        field.trim().trim_start_matches('[').split(']').next().unwrap().parse().unwrap();
    claude.call("type", &json!({"ref": reference, "text": "Ann"}));
    let button = text(&page).lines().find(|line| line.contains("\"Buy\"")).unwrap();
    let reference: u64 =
        button.trim().trim_start_matches('[').split(']').next().unwrap().parse().unwrap();
    claude.call("click", &json!({"ref": reference}));
    let title = claude.call("run_script", &json!({"script": "document.title"}));
    assert!(text(&title).contains("hi Ann"), "{title}");
    let console = claude.call("console", &json!({}));
    assert!(text(&console).contains("clicked Ann") && text(&console).contains("w1"), "{console}");
    let picture = claude.call("screenshot", &json!({"save": true}));
    assert_eq!(picture["content"][1]["type"], "image");
    let saved = text(&picture).split("Saved as ").nth(1).unwrap().trim();
    assert!(std::fs::read(saved).unwrap().starts_with(b"\x89PNG\r\n\x1a\n"));
    for address in ["file:///etc/passwd", "javascript:alert(1)", "chrome://version"] {
        assert!(is_no(&claude.call("open", &json!({"url": address}))), "{address}");
    }

    // A person watches, and takes over.
    let mut person = End::watch(&socket);
    let state = person.wait("state");
    assert_eq!((&state["driver"], &state["agent"]), (&json!("agent"), &json!("claude")));
    assert!(state["address"].as_str().unwrap().contains(&world.shop));
    assert!(person.wait("frame").as_str().unwrap().len() > 1000);
    person.say(&json!({"do": "take"}));
    while person.wait("state")["driver"] != "you" {}
    let waits = thread::spawn(move || (claude.call("screenshot", &json!({})), claude));
    thread::sleep(Duration::from_millis(500));
    assert!(!waits.is_finished(), "the agent does not wait for the person");
    person.say(&json!({"do": "give"}));
    let (answer, mut claude) = waits.join().unwrap();
    assert!(!is_no(&answer), "{answer}");

    // And signs in to a site, through a page of somebody else.
    person.say(&json!({"do": "share", "site": SITE}));
    while person.wait("state")["driver"] != "signin" {}
    person.say(&json!({"do": "done"}));
    assert_eq!(person.wait("unsigned"), SITE);
    person.say(&json!({"do": "open", "url": "https://sso.corp.test/ok"}));
    while !person.wait("state")["address"].as_str().unwrap().ends_with("/home") {}
    thread::sleep(Duration::from_millis(500));
    person.say(&json!({"do": "done"}));
    assert_eq!(person.wait("shared"), SITE);
    assert_eq!(browser.sites(), [SITE]);
    let kept = other.all().unwrap()[SITE].to_string();
    assert!(kept.contains("SITESECRET") && kept.contains("LOCALSECRET"), "{kept}");
    assert!(!kept.contains("COMPANYSECRET"), "{kept}");

    let opened = claude.call("open", &json!({"url": format!("https://{SITE}/home")}));
    let page = claude.call("read", &json!({}));
    let seen = format!("{opened}{page}");
    assert!(seen.contains("Signed in here"), "{seen}");
    for script in ["document.cookie", "localStorage.tok"] {
        assert!(is_no(&claude.call("run_script", &json!({"script": script}))));
    }
    assert!(is_no(&claude.call("console", &json!({}))));
    assert!(!seen.contains("SECRET"), "{seen}");
    world.company.lock().unwrap().clear();
    claude.call("open", &json!({"url": "https://sso.corp.test/"}));
    let company = world.company.lock().unwrap().clone();
    assert!(!company.is_empty() && !company.iter().any(|all| all.contains("COMPANYSECRET")));
    drop(running);

    // The next box is signed in, until the person signs out.
    let browser = Browser::new(other).unwrap();
    let socket = home.path().join("2.sock");
    let _running = browser.start(world.command(), &[&world.hash], &socket).unwrap();
    let mut codex = End::new(browser.connect("codex").unwrap());
    assert_eq!(browser.sites(), [SITE]);
    let address = json!({"url": format!("https://{SITE}/home")});
    let is_in = |codex: &mut End| {
        codex.call("open", &address);
        codex.call("read", &json!({})).to_string().contains("Signed in here")
    };
    assert!(is_in(&mut codex));
    let mut person = End::watch(&socket);
    person.say(&json!({"do": "forget", "site": SITE}));
    assert_eq!(person.wait("forgot"), SITE);
    assert!(logins.sites().is_empty() && !is_in(&mut codex));
}

/// A certificate that rv did not make stays a wall.
#[test]
#[ignore = "needs RV_CHROMIUM and root"]
fn only_rvs_own_certificates_are_taken() {
    let home = tempfile::tempdir().unwrap();
    let world = World::new(home.path().join("box"));
    let browser = Browser::signed_out(nowhere(home.path()));
    let socket = home.path().join(SOCKET);
    let other = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    let _running = browser.start(world.command(), &[other], &socket).unwrap();
    let mut claude = End::new(browser.connect("claude").unwrap());
    let opened = claude.call("open", &json!({"url": format!("https://{SITE}/home")}));
    assert!(opened.to_string().contains("ERR_CERT"), "{opened}");
}

/// At the site of a key that it lends, rv answers itself.
#[test]
#[ignore = "needs RV_CHROMIUM and root"]
fn a_site_whose_key_is_lent_opens() {
    let home = tempfile::tempdir().unwrap();
    let world = World::new(home.path().join("box"));
    let proxy = world.through_the_proxy();
    let page = json!({"url": format!("https://{SITE}/")});
    for (trusts, wanted) in [(proxy.own_key_hash(), "Sign in"), (None, "ERR_CERT")] {
        let browser = Browser::signed_out(nowhere(home.path()));
        let socket = home.path().join(wanted);
        let trusts: Vec<&str> = trusts.into_iter().collect();
        let _running = browser.start(world.command(), &trusts, &socket).unwrap();
        let mut claude = End::new(browser.connect("claude").unwrap());
        let opened = claude.call("open", &page);
        assert!(opened.to_string().contains(wanted), "{opened}");
    }
}
