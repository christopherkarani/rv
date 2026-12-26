//! Takes the values that rv lent a server out of its answers.

use rmcp::ErrorData;
use rv_keys::scrub::Scrubber;
use serde::Serialize;
use serde::de::DeserializeOwned;

/// The answer without the values. One that can't be read without them is kept
/// back, and the app hears why: a value may also be a piece of the answer's
/// own form, such as a field's name.
pub(crate) fn clean<T>(answer: T, scrubber: &Scrubber) -> Result<T, ErrorData>
where
    T: Serialize + DeserializeOwned,
{
    let mut scrubber = scrubber.clone();
    let without = serde_json::to_vec(&answer).map(|text| scrubber.whole(&text));
    match without {
        Ok(_) if scrubber.found == 0 => Ok(answer),
        Ok(without) => serde_json::from_slice(&without).map_err(|_| kept_back()),
        Err(_) => Err(kept_back()),
    }
}

fn kept_back() -> ErrorData {
    ErrorData::internal_error("The answer held one of your keys, so rv kept it back.", None)
}

#[cfg(test)]
mod tests {
    use rmcp::model::{CallToolResult, ContentBlock};
    use rv_keys::{Key, KeyKind, Loan, Value};

    use super::*;

    fn scrubber(value: &str) -> Scrubber {
        let key =
            Key { name: "ACME".to_owned(), sites: Vec::new(), kind: KeyKind::Sent, which: None };
        Scrubber::new(&[Loan::new(key, Value::new(value.to_owned())).unwrap()])
    }

    fn says(text: &str) -> CallToolResult {
        CallToolResult::success(vec![ContentBlock::text(text)])
    }

    #[test]
    fn a_value_never_goes_on() {
        for value in ["a1B2c3D4e5F6g7H8i9", r#"a1"B2{c3}D4\e5,f6"#] {
            let scrubber = scrubber(value);
            assert_eq!(clean(says("hello"), &scrubber).unwrap(), says("hello"), "{value}");
            let answer = clean(says(&format!("key={value}.")), &scrubber).unwrap();
            let answer = serde_json::to_value(answer).unwrap();
            let text = answer["content"][0]["text"].as_str().unwrap();
            assert!(text.starts_with("key=") && !text.contains(value), "{text}");
        }
        // The name of the field that holds everything.
        let error = clean(says("hello"), &scrubber(r#""content":[{"type":"#)).unwrap_err();
        assert!(error.message.contains("kept it back"), "{error}");
    }
}
