//! English pronunciations from Misaki's US dictionary. No Python, external
//! text processor, executable model assets, or platform speech service.
use super::Result;
use serde::Deserialize;
use std::{
    borrow::{Borrow, Cow},
    collections::HashMap,
};

const BAD_DICT: &str = "Invalid Chotu US pronunciation dictionary";
const BAD_VOCAB: &str = "Invalid Chotu phoneme vocabulary";
const MAX_PHONES: usize = 509; // Keep both boundary IDs within the 511-token limit.

// Borrow the usual plain UTF-8 dictionary. Only JSON strings that need
// unescaping require an owned buffer, including escaped dictionary keys.
#[derive(Deserialize, Eq, Hash, PartialEq)]
#[serde(transparent)]
struct Key<'a>(#[serde(borrow)] Cow<'a, str>);

impl Borrow<str> for Key<'_> {
    fn borrow(&self) -> &str {
        self.0.as_ref()
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Reading<'a> {
    Direct(#[serde(borrow)] Cow<'a, str>),
    Variants {
        #[serde(rename = "DEFAULT", borrow)]
        default: Cow<'a, str>,
    },
}
type Dict<'a> = HashMap<Key<'a>, Reading<'a>>;

fn lookup<'a>(dict: &'a Dict<'_>, key: &str) -> Option<&'a str> {
    dict.get(key).map(|v| match v {
        Reading::Direct(s) | Reading::Variants { default: s } => s.as_ref(),
    })
}

// The gold lexicon contains stems but omits many regular inflections.
fn inflect(dict: &Dict<'_>, word: &str) -> Option<String> {
    for suffix in ["'s", "ies", "s", "es", "ied", "ed", "ing"] {
        let Some(root) = word.strip_suffix(suffix).filter(|s| !s.is_empty()) else {
            continue;
        };
        let base = match suffix {
            "ies" | "ied" => lookup(dict, &format!("{root}y")),
            "ed" | "ing" => lookup(dict, root).or_else(|| lookup(dict, &format!("{root}e"))),
            _ => lookup(dict, root),
        };
        let Some(base) = base else { continue };
        let last = base.chars().last()?;
        let ending = match suffix {
            "ing" => "ɪŋ",
            "ied" | "ed" => match last {
                't' | 'd' => "ᵻd",
                'p' | 'k' | 'f' | 'θ' | 's' | 'ʃ' | 'ʧ' => "t",
                _ => "d",
            },
            _ => match last {
                's' | 'z' | 'ʃ' | 'ʒ' | 'ʧ' | 'ʤ' => "ᵻz",
                'p' | 't' | 'k' | 'f' | 'θ' => "s",
                _ => "z",
            },
        };
        return Some(format!("{base}{ending}"));
    }
    None
}

fn word(dict: &Dict<'_>, raw: &str, out: &mut String) -> Result<()> {
    let lower = raw.to_lowercase();
    let mut title = lower.clone();
    if let Some(first) = title.get_mut(..1) {
        first.make_ascii_uppercase();
    }
    if !out.is_empty() {
        out.push(' ');
    }
    if let Some(phones) = lookup(dict, raw)
        .or_else(|| lookup(dict, &lower))
        .or_else(|| lookup(dict, &title))
    {
        out.push_str(phones);
    } else if let Some(phones) = inflect(dict, &lower) {
        out.push_str(&phones);
    } else {
        // Spell out unknown identifiers instead of dropping words.
        for (i, c) in raw.chars().filter(|c| *c != '\'').enumerate() {
            if !c.is_ascii_alphabetic() {
                return Err("Chotu needs English text".into());
            }
            if i > 0 {
                out.push(' ');
            }
            out.push_str(lookup(dict, &c.to_ascii_uppercase().to_string()).ok_or(BAD_DICT)?);
        }
    }
    Ok(())
}

const SMALL: [&str; 20] = [
    "zero",
    "one",
    "two",
    "three",
    "four",
    "five",
    "six",
    "seven",
    "eight",
    "nine",
    "ten",
    "eleven",
    "twelve",
    "thirteen",
    "fourteen",
    "fifteen",
    "sixteen",
    "seventeen",
    "eighteen",
    "nineteen",
];

fn cardinal(n: u32, words: &mut Vec<&'static str>) {
    const TENS: [&str; 10] = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    ];
    if n < 20 {
        words.push(SMALL[n as usize]);
        return;
    }
    if n < 100 {
        words.push(TENS[(n / 10) as usize]);
        if !n.is_multiple_of(10) {
            words.push(SMALL[(n % 10) as usize]);
        }
        return;
    }
    for (unit, label) in [
        (1_000_000_000, "billion"),
        (1_000_000, "million"),
        (1_000, "thousand"),
        (100, "hundred"),
    ] {
        if n >= unit {
            cardinal(n / unit, words);
            words.push(label);
            if !n.is_multiple_of(unit) {
                cardinal(n % unit, words);
            }
            return;
        }
    }
}

fn phonemes(dict: &Dict<'_>, text: &str) -> Result<String> {
    let mut out = String::new();
    let mut chars = text
        .chars()
        .map(|c| if c == '’' { '\'' } else { c })
        .peekable();
    while let Some(c) = chars.next() {
        match c {
            c if c.is_alphabetic() => {
                let mut token = c.to_string();
                while let Some(ch) = chars.next_if(|x| x.is_alphabetic() || *x == '\'') {
                    token.push(ch);
                }
                word(dict, token.trim_end_matches('\''), &mut out)?;
            }
            '0'..='9' => {
                let mut digits = c.to_string();
                while let Some(d) = chars.next_if(char::is_ascii_digit) {
                    digits.push(d);
                }
                let mut words = Vec::new();
                if let Ok(n) = digits.parse::<u32>()
                    && !digits.starts_with('0')
                {
                    cardinal(n, &mut words);
                } else {
                    words.extend(digits.bytes().map(|d| SMALL[(d - b'0') as usize]));
                }
                if chars.peek() == Some(&'.')
                    && chars.clone().nth(1).is_some_and(|d| d.is_ascii_digit())
                {
                    chars.next();
                    words.push("point");
                    while let Some(d) = chars.next_if(char::is_ascii_digit) {
                        words.push(SMALL[(d as u8 - b'0') as usize]);
                    }
                }
                for w in words {
                    word(dict, w, &mut out)?;
                }
            }
            '%' => word(dict, "percent", &mut out)?,
            '&' => word(dict, "and", &mut out)?,
            '+' => word(dict, "plus", &mut out)?,
            '-' if chars.peek().is_some_and(char::is_ascii_digit) => word(dict, "minus", &mut out)?,
            '.' | ',' | '?' | '!' | ';' | ':' | '…' | '—'
                if !out.is_empty() && !out.ends_with(['.', ',', '?', '!', ';', ':', '…', '—']) =>
            {
                out.push(c)
            }
            _ => {}
        }
    }
    if out.is_empty() {
        return Err("Chotu needs spoken words or numbers".into());
    }
    Ok(out)
}

fn encode(vocab: &HashMap<char, i64>, phones: &str) -> Result<Vec<Vec<i64>>> {
    let mut prompts = Vec::new();
    let mut rest = phones;
    while !rest.is_empty() {
        // Split long utterances at a sentence or word boundary. Never cut a
        // phoneme sequence mid-word or silently truncate an oversized input.
        let mut end = rest.len();
        if let Some((max, c)) = rest.char_indices().nth(MAX_PHONES) {
            let prefix = &rest[..max + c.len_utf8()];
            end = prefix
                .match_indices(". ")
                .chain(prefix.match_indices("? "))
                .chain(prefix.match_indices("! "))
                .map(|(i, _)| i + 1)
                .max()
                .or_else(|| prefix.rfind(' '))
                .ok_or("Chotu word too long")?;
        }
        let mut ids = vec![0];
        for c in rest[..end].chars() {
            ids.push(*vocab.get(&c).ok_or(BAD_VOCAB)?);
        }
        ids.push(0);
        prompts.push(ids);
        rest = rest[end..].trim_start();
    }
    Ok(prompts)
}

pub(super) fn prompts(vocab: &[u8], lexicon: &[u8], text: &str) -> Result<Vec<Vec<i64>>> {
    if text.len() > 1024 || text.trim().is_empty() {
        return Err("Chotu needs 1 to 1024 UTF-8 bytes of text".into());
    }
    let vocab: HashMap<char, i64> = serde_json::from_slice(vocab).map_err(|_| BAD_VOCAB)?;
    if !vocab.values().all(|id| (1..=177).contains(id)) {
        return Err(BAD_VOCAB.into());
    }
    let dict: Dict = serde_json::from_slice(lexicon).map_err(|_| BAD_DICT)?;
    if dict.is_empty()
        || dict.values().any(|r| {
            let (Reading::Direct(s) | Reading::Variants { default: s }) = r;
            s.is_empty() || s.len() > 256 || s.contains(char::is_whitespace)
        })
    {
        return Err(BAD_DICT.into());
    }
    encode(&vocab, &phonemes(&dict, text)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escaped_ipa_and_words_match_literal_utf8() {
        let literal = r#"{"café":"kə","yes":{"DEFAULT":"jˈɛs"}}"#;
        let escaped = br#"{"caf\u00e9":"k\u0259","yes":{"DEFAULT":"j\u02c8\u025bs"}}"#;
        let vocab = br#"{"k":53,"\u0259":83," ":16,"j":52,"\u02c8":156,"\u025b":86,"s":61}"#;
        let expected = prompts(vocab, literal.as_bytes(), "Café yes").unwrap();
        assert_eq!(expected, [vec![0, 53, 83, 16, 52, 156, 86, 61, 0]]);
        assert_eq!(prompts(vocab, escaped, "Café yes").unwrap(), expected);
        assert!(prompts(vocab, br#"{"yes":"\ud800"}"#, "yes").is_err());
    }

    #[test]
    fn use_default_readings_regular_endings_and_spelled_identifiers() {
        let dict = serde_json::from_str(
            r#"{
            "read":{"VBD":"ɹˈɛd","DEFAULT":"ɹˈid"}, "file":"fˈIl", "test":"tˈɛst",
            "change":"ʧˈAnʤ", "pass":"pˈæs", "save":"sˈAv", "P":"pˈi", "Z":"zˈi",
            "can't":"kˈænt"
        }"#,
        )
        .unwrap();
        assert_eq!(
            phonemes(&dict, "PZ can’t read files. Tests passed!").unwrap(),
            "pˈi zˈi kˈænt ɹˈid fˈIlz. tˈɛsts pˈæst!"
        );
        assert_eq!(
            phonemes(&dict, "Saving changes, tested.").unwrap(),
            "sˈAvɪŋ ʧˈAnʤᵻz, tˈɛstᵻd."
        );
    }

    #[test]
    fn read_cardinals_fraction_digits_and_leading_zeroes() {
        let dict = serde_json::from_str(
            r#"{
            "zero":"z", "two":"t", "forty":"f", "point":"p", "percent":"s", "minus":"m"
        }"#,
        )
        .unwrap();
        assert_eq!(
            phonemes(&dict, "-42.02% 002").unwrap(),
            "m f t p z t s z z t"
        );
        let mut words = Vec::new();
        cardinal(100_013, &mut words);
        assert_eq!(words, ["one", "hundred", "thousand", "thirteen"]);
    }

    #[test]
    fn pad_each_prompt_and_split_unicode_at_sentence_or_word_boundaries() {
        let dict = r#"{"yes":"ʒʒ"}"#.as_bytes();
        let vocab = r#"{"ʒ":12," ":16,".":4}"#.as_bytes();
        let groups = prompts(vocab, dict, &format!("Yes. {}", "yes ".repeat(250))).unwrap();
        assert_eq!(groups.len(), 3);
        assert_eq!(groups[0], [0, 12, 12, 4, 0]);
        assert!(
            groups
                .iter()
                .all(|p| p.len() <= 511 && p.first() == Some(&0) && p.last() == Some(&0))
        );
        assert_eq!(groups.concat().iter().filter(|id| **id == 12).count(), 502);
        let plain = "yes ".repeat(200);
        let groups = prompts(vocab, dict, &plain).unwrap();
        assert_eq!(groups[0].len(), 511);
        assert_eq!(groups[1].len(), 91);
    }

    #[test]
    fn reject_bad_assets_unreadable_or_overlong_input() {
        let dict = br#"{"hello":"h"}"#;
        let vocab = br#"{"h":50}"#;
        assert_eq!(prompts(vocab, dict, "hello").unwrap(), [vec![0, 50, 0]]);
        for text in ["  ", "...", "🌍", "你好", &"x".repeat(1025)] {
            assert!(prompts(vocab, dict, text).is_err());
        }
        assert!(prompts(vocab, br#"{"hello":{"VBD":"h"}}"#, "hello").is_err());
        assert!(prompts(vocab, br#"{"hello":""}"#, "hello").is_err());
        assert!(prompts(vocab, br#"{"hello":"xx"}"#, "hello").is_err());
        assert!(prompts(br#"{"h":178}"#, dict, "hello").is_err());
        assert!(prompts(br#"{"h":0}"#, dict, "hello").is_err());
    }
}
