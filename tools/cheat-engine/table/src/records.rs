//! A table's addresses as rows of the address list.

use crate::numbers::{self, Name, Names};
use crate::table::Entry;

/// As `Wraith.ValueKind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Kind {
    I8,
    U8,
    I16,
    U16,
    #[default]
    I32,
    U32,
    I64,
    U64,
    F32,
    F64,
    Text,
    Utf16,
    Bytes,
}

/// As a `Wraith.ListRow`, whose depth says which group it's in.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Row {
    pub is_group: bool,
    pub label: String,
    pub location: String,
    pub kind: Kind,
    pub length: u32,
    pub is_hex: bool,

    /// Its number is stored big endian.
    pub is_big: bool,
    pub depth: u32,
}

/// What names in an address are, as location text.
pub trait Places {
    fn find(&mut self, name: &str) -> Option<String>;
}

struct Lookup<'a> {
    places: &'a mut dyn Places,
    unknown: Vec<String>,
}

impl Names for Lookup<'_> {
    fn find(&mut self, word: &str) -> Name {
        self.places.find(word).map_or(Name::Unknown, Name::Known)
    }

    fn ambiguous(&mut self, _: &str) {}

    fn unknown(&mut self, word: &str) {
        self.unknown.push(word.into());
    }
}

/// An address and the names in it that nothing defines.
pub struct Place {
    pub location: String,
    pub unknown: Vec<String>,
}

/// Where a record is, given where the one it's in is.
pub fn place(address: &str, offsets: &[String], parent: Option<&str>, places: &mut dyn Places) -> Result<Place, String> {
    let mut names = Lookup {
        places,
        unknown: Vec::new(),
    };
    let mut location = numbers::address(address, &mut names)?;
    if address.starts_with(['+', '-']) {
        let parent = parent.ok_or("it's relative to a record without an address")?;
        location = format!("{parent}{location}");
    }
    for offset in offsets {
        let offset = numbers::address(if offset.is_empty() { "0" } else { offset }, &mut names)?;
        let sign = if offset.starts_with(['+', '-']) { "" } else { "+" };
        location = match offset.as_str() {
            "0" | "+0" => format!("[{location}]"),
            _ => format!("[{location}]{sign}{offset}"),
        };
    }
    Ok(Place {
        location,
        unknown: names.unknown,
    })
}

/// How a record's value is read, and what that leaves out.
pub fn kind(entry: &Entry) -> (Kind, u32, Option<&'static str>) {
    let signed = entry.signed != Some(false);
    let pick = |i, u| if signed { i } else { u };
    match entry.kind.as_str() {
        "Byte" => (pick(Kind::I8, Kind::U8), 0, None),
        "2 Bytes" => (pick(Kind::I16, Kind::U16), 0, None),
        "4 Bytes" => (pick(Kind::I32, Kind::U32), 0, None),
        "8 Bytes" => (pick(Kind::I64, Kind::U64), 0, None),
        "Float" => (Kind::F32, 0, None),
        "Double" => (Kind::F64, 0, None),
        "String" if entry.unicode => (Kind::Utf16, entry.length.unwrap_or(0) * 2, None),
        "String" => (Kind::Text, entry.length.unwrap_or(0), None),
        "Array of byte" => (Kind::Bytes, entry.byte_length.unwrap_or(0), None),
        "Binary" => (Kind::U8, 0, Some("only some of its bits")),
        "Custom" => match big(entry) {
            Some("Float Big Endian") => (Kind::F32, 0, None),
            Some("2 Byte Big Endian") => (pick(Kind::I16, Kind::U16), 0, None),
            Some(_) => (pick(Kind::I32, Kind::U32), 0, None),
            None => (Kind::U32, 0, Some("a type of its own")),
        },
        _ => (Kind::U32, 0, Some("a type that isn't known")),
    }
}

/// The big endian type `entry` has, by its name there.
fn big(entry: &Entry) -> Option<&'static str> {
    let names = ["2 Byte Big Endian", "4 Byte Big Endian", "Float Big Endian"];
    names.into_iter().find(|n| entry.custom_type.eq_ignore_ascii_case(n))
}

pub fn is_big(entry: &Entry) -> bool {
    entry.kind == "Custom" && big(entry).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Fixture;

    impl Places for Fixture {
        fn find(&mut self, name: &str) -> Option<String> {
            (name == "pBase").then(|| "Kai.God.pBase".into())
        }
    }

    #[test]
    fn big_endian() {
        let of = |custom: &str, signed| {
            let entry = Entry {
                kind: "Custom".into(),
                custom_type: custom.into(),
                signed,
                ..Default::default()
            };
            (kind(&entry).0, is_big(&entry), kind(&entry).2.is_none())
        };
        assert_eq!(of("2 Byte Big Endian", Some(false)), (Kind::U16, true, true));
        assert_eq!(of("4 byte big endian", None), (Kind::I32, true, true));
        assert_eq!(of("Float Big Endian", None), (Kind::F32, true, true));
        assert_eq!(of("Mine", None), (Kind::U32, false, false));
    }

    #[test]
    fn places() {
        let at = |address: &str, offsets: &[&str], parent| {
            let offsets: Vec<String> = offsets.iter().map(|o| o.to_string()).collect();
            place(address, &offsets, parent, &mut Fixture).map(|p| (p.location, p.unknown.len()))
        };
        assert_eq!(at("pBase", &["8", "10"], None).unwrap().0, "[[Kai.God.pBase]+8]+0x10");
        assert_eq!(at("\"game.exe\"+1234", &["0"], None).unwrap().0, "[\"game.exe\"+0x1234]");
        assert_eq!(at("+10", &[], Some("[x]+8")).unwrap().0, "[x]+8+0x10");
        assert_eq!(at("pBase", &["-8"], None).unwrap().0, "[Kai.God.pBase]-8");
        assert_eq!(at("other", &[], None).unwrap().1, 1);
        assert!(at("+10", &[], None).is_err());
    }
}
