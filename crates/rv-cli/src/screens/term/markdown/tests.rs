use super::*;

fn seen(text: &str, w: usize) -> Vec<String> {
    let lines = lines(text, w);
    assert!(lines.iter().all(|line| line.width() <= w), "{lines:#?}");
    lines.iter().map(|line| line.text().trim_end().to_owned()).collect()
}

#[test]
fn signs_become_what_they_mean() {
    let text = "## Done\n\nIt is **ready**, see `src/a.ts`.\n\n- one\n  - two\n1. three\n- [x] four\n\
                - [ ] five\n\n---\n> said\n> before";
    let should = [
        "Done",
        "It is ready, see src/a.ts.",
        "",
        "• one",
        "  • two",
        "1. three",
        "✓ four",
        "○ five",
        "",
        "────────────────────────────────",
        "",
        "│ said before",
    ];
    assert_eq!(seen(text, 32), should);
}

#[test]
fn a_sentence_keeps_its_looks() {
    let says = pieces("**now** *and* `a b`, __x__ snake_case_name 2 * 3 * 4 \\*", How::Plain);
    let should = [
        (How::Bold, "now"),
        (How::Plain, " "),
        (How::Italic, "and"),
        (How::Plain, " "),
        (How::Code, "a b"),
        (How::Plain, ", __x__ snake_case_name 2 * 3 * 4 *"),
    ];
    assert_eq!(says, should.map(|(how, text)| (how, text.to_owned())));
}

#[test]
fn a_link_says_where_it_leads() {
    assert_eq!(
        seen("see [the page](https://www.example.com/a/b).", 40),
        ["see the page example.com."]
    );
    assert_eq!(seen("see [example.com](https://example.com)", 40), ["see example.com"]);
    // A file is no place to go to from here.
    assert_eq!(seen("see [api.ts:12](src/api.ts#L12) [x] [", 40), ["see api.ts:12 [x] ["]);
}

#[test]
fn words_hang_below_the_words_of_their_point() {
    let text = "1. one two three four\nfive\n12. six seven eight nine";
    let should = ["1. one two three", "   four five", "12. six seven", "    eight nine"];
    assert_eq!(seen(text, 17), should);
    // A comma stays with the code before it.
    assert_eq!(seen("aaaa bbbb `cccc`, dd", 14), ["aaaa bbbb", "cccc, dd"]);
}

#[test]
fn code_goes_on_in_the_next_line() {
    let long = format!("```sh\nnpm run {}\n\n  two\n```\nafter", "x".repeat(20));
    let should = [" npm run xxxxxxx", "   xxxxxxxxxxxxx", "", "   two", "", "after"];
    assert_eq!(seen(&long, 17), should);
    // One that nobody closed ends with the answer, and its signs stay.
    assert_eq!(seen("```\n**a**\n# b", 17), [" **a**", " # b"]);
    assert_eq!(seen("````\n```\na\n```\n````\nb", 9), [" ```", " a", " ```", "", "b"]);
}

#[test]
fn a_table_has_columns_or_becomes_a_list() {
    let text = "| Build | Time | Why |\n|---|--:|---|\n| Linux | 6 min | a \\| b |\n| Mac | 11 min | it hung twice and then it worked |";
    let should = [
        "Build     Time   Why",
        "──────────────────────────────────────────────────────",
        "Linux    6 min   a | b",
        "Mac     11 min   it hung twice and then it worked",
    ];
    let wide = seen(text, 70);
    assert_eq!([&wide[0], &wide[2], &wide[3]], [should[0], should[2], should[3]]);
    let narrow = seen(text, 26);
    assert_eq!(narrow[..4], ["Linux", "  Time  6 min", "  Why   a | b", ""]);
    assert_eq!(
        narrow[4..],
        ["Mac", "  Time  11 min", "  Why   it hung twice and", "        then it worked"]
    );
    // Without the line below its head it is none.
    assert_eq!(seen("| a |\n| b |", 20), ["| a |", "| b |"]);
}

#[test]
fn nothing_in_it_gets_to_the_terminal() {
    let shown = seen("a\u{1b}[2Jb\n\n```\n\tc\r\u{7}\n```", 40).join("\n");
    assert!(!shown.replace('\n', "").contains(char::is_control), "{shown:?}");
}

#[test]
fn any_text_fits_and_ends() {
    let odd = "|\n||\n|-|\n#\n#######\n>\n>>\n- \n-\n1.\n1. \n***\n****a\n`\n``\n[a](\n[](x)\n[a](https://)\n* a *\n\
               _\n日本語日本語日本語日本語\n| 日本語日本語 | b | c | d |\n|--|--|--|--|\n| a |\n```";
    for w in 1..70 {
        for from in odd.char_indices().map(|(at, _)| at) {
            let wide = lines(&odd[from..], w.max(2));
            assert!(w < 12 || wide.iter().all(|line| line.width() <= w), "{w} {:?}", &odd[from..]);
        }
    }
    // Many signs that nothing closes take no time.
    let begun = std::time::Instant::now();
    for sign in ["[", "*a ", "_a ", "`", "**", "[a](b ", "| ", "- ", "> "] {
        lines(&sign.repeat(16 * 1024 / sign.len()), 100);
    }
    assert!(begun.elapsed() < std::time::Duration::from_secs(5), "{:?}", begun.elapsed());
}

#[test]
fn a_table_of_nothing_takes_no_time() {
    let begun = std::time::Instant::now();
    for (columns, rows) in [(8_000, 4_000), (2_500, 3_000), (30, 8_000), (2, 8_000)] {
        let head = "|".repeat(columns + 1);
        let text = format!("{head}\n{}|\n{}", "|-".repeat(columns), "|\n".repeat(rows));
        for w in [40, 100] {
            assert!(lines(&text, w).len() <= 2 * rows + 2, "{columns} {rows} {w}");
        }
    }
    assert!(begun.elapsed() < std::time::Duration::from_secs(20), "{:?}", begun.elapsed());
}
