//! The TeamTalk line format: every edge case, plus property tests (any
//! line written can be read back the same; nothing at all makes the parser
//! panic).

use ng_tt::line::{Line, Value};
use proptest::prelude::*;

#[test]
fn keys_values_and_spacing() {
    let l = Line::parse("  cmd   a=1\tb=\"two\"   c=[]  d=x-y  e  f=  ").unwrap();
    assert_eq!(l.name, "cmd");
    assert_eq!(l.get("a"), Some(&Value::Int(1)));
    assert_eq!(l.str("b"), Some("two"));
    assert_eq!(l.list("c"), Some(&[][..]));
    assert_eq!(l.str("d"), Some("x-y"));
    assert_eq!(l.str("e"), Some(""), "a key alone is an empty string");
    assert_eq!(l.str("f"), Some(""), "a key with nothing after = is empty");
}

#[test]
fn numbers() {
    let l = Line::parse("n a=-5 b=0 c=9223372036854775807 d=9223372036854775808 e=1.5 f=+3 g=007").unwrap();
    assert_eq!(l.int("a"), Some(-5));
    assert_eq!(l.int("b"), Some(0));
    assert_eq!(l.int("c"), Some(i64::MAX));
    assert_eq!(
        l.get("d"),
        Some(&Value::Str("9223372036854775808".into())),
        "too big: a word"
    );
    assert_eq!(l.str("e"), Some("1.5"));
    assert_eq!(l.int("f"), Some(3));
    assert_eq!(l.int("g"), Some(7));
    // int() reads numbers given as strings too; text() reads ints.
    let l = Line::parse(r#"n a="42" b=7"#).unwrap();
    assert_eq!(l.int("a"), Some(42));
    assert_eq!(l.text("b"), "7");
    assert_eq!(l.text("missing"), "");
    assert_eq!(l.int("missing"), None);
}

#[test]
fn strings_and_escapes() {
    let l = Line::parse(
        r#"m a="" b="q\"uote" c="back\\slash" d="nl\nand\rcr" e="other \t escape" f="ünïcödé 🎵" g="a=b c=d""#,
    )
    .unwrap();
    assert_eq!(l.str("a"), Some(""));
    assert_eq!(l.str("b"), Some("q\"uote"));
    assert_eq!(l.str("c"), Some("back\\slash"));
    assert_eq!(l.str("d"), Some("nl\nand\rcr"));
    assert_eq!(
        l.str("e"),
        Some("other t escape"),
        "an unknown escape is the character itself"
    );
    assert_eq!(l.str("f"), Some("ünïcödé 🎵"));
    assert_eq!(l.str("g"), Some("a=b c=d"));
}

#[test]
fn lists() {
    let l = Line::parse("x a=[1,2,3] b=[ 4 , 5 ] c=[-1] d=[1,,2]").unwrap();
    assert_eq!(l.list("a"), Some(&[1, 2, 3][..]));
    assert_eq!(l.list("b"), Some(&[4, 5][..]));
    assert_eq!(l.list("c"), Some(&[-1][..]));
    assert_eq!(l.list("d"), Some(&[1, 2][..]), "empty items are skipped");
    assert!(Line::parse("x a=[1,x]").is_err(), "a list of numbers only");
    assert!(Line::parse("x a=[1,2").is_err(), "unterminated");
    assert_eq!(Line::parse("x a=[1]").unwrap().int("a"), None, "a list isn't an int");
}

#[test]
fn unreadable_lines() {
    for bad in [
        "",
        "   ",
        "=x",
        "1abc",
        "x 1a=2",
        "x a=\"open",
        "x a=\"ends with backslash\\",
        "x a=[",
        "HTTP/1.1 200 OK",
    ] {
        assert!(Line::parse(bad).is_err(), "{bad:?} should not parse");
    }
}

#[test]
fn line_endings_are_dropped() {
    assert_eq!(Line::parse("ok\r\n").unwrap().name, "ok");
    assert_eq!(Line::parse("ok\n").unwrap().name, "ok");
    assert_eq!(Line::parse("ok\r").unwrap().name, "ok");
}

#[test]
fn identifiers() {
    assert_eq!(Line::parse("a_b-c1 x_y-2=1").unwrap().name, "a_b-c1");
    assert_eq!(Line::parse("a_b x_y-2=1").unwrap().int("x_y-2"), Some(1));
    assert!(Line::parse("-a").is_err());
}

#[test]
fn setting_replaces_and_keeps_order() {
    let mut l = Line::new("x").with("a", 1).with("b", "two");
    l.set("a", 3);
    assert_eq!(l.to_string(), "x a=3 b=\"two\"");
    assert!(l.has("b") && !l.has("c"));
}

#[test]
fn json_both_ways() {
    let l = Line::parse(r#"useraccount username="u" usertype=1 opchannels=[1,2]"#).unwrap();
    assert_eq!(
        l.to_json(),
        serde_json::json!({ "type": "useraccount", "username": "u", "usertype": 1, "opchannels": [1, 2] })
    );
    use serde_json::json;
    assert_eq!(Value::from_json(&json!(5)), Some(Value::Int(5)));
    assert_eq!(Value::from_json(&json!("s")), Some(Value::Str("s".into())));
    assert_eq!(Value::from_json(&json!(true)), Some(Value::Int(1)));
    assert_eq!(Value::from_json(&json!(false)), Some(Value::Int(0)));
    assert_eq!(Value::from_json(&json!([1, 2])), Some(Value::List(vec![1, 2])));
    for bad in [json!(1.5), json!(null), json!({}), json!(["a"]), json!(u64::MAX)] {
        assert_eq!(Value::from_json(&bad), None, "{bad}");
    }
}

fn ident() -> impl Strategy<Value = String> {
    "[a-z_][a-z0-9_-]{0,12}"
}

fn value() -> impl Strategy<Value = Value> {
    prop_oneof![
        any::<i64>().prop_map(Value::Int),
        any::<String>().prop_map(Value::Str),
        proptest::collection::vec(any::<i64>(), 0..6).prop_map(Value::List),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(2000))]

    #[test]
    fn written_lines_read_back_the_same(name in ident(), params in proptest::collection::vec((ident(), value()), 0..8)) {
        let mut line = Line::new(&name);
        for (k, v) in params {
            line.set(&k, v);
        }
        let text = line.to_string();
        prop_assert!(!text.contains('\n') && !text.contains('\r'), "one line: {text:?}");
        let back = Line::parse(&text).map_err(|e| TestCaseError::fail(format!("{e}: {text}")))?;
        prop_assert_eq!(back, line);
    }

    #[test]
    fn nothing_makes_the_parser_panic(text in any::<String>()) {
        let _ = Line::parse(&text);
    }

    #[test]
    fn nothing_made_of_protocol_characters_makes_it_panic(text in r#"[a-z=" \[\],\\\-0-9\r\n\t]{0,60}"#) {
        if let Ok(l) = Line::parse(&text) {
            // Whatever it read can be written and read again.
            let again = Line::parse(&l.to_string()).unwrap();
            prop_assert_eq!(again.name, l.name);
        }
    }
}
