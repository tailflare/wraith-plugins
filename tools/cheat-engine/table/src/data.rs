//! `dd 1`, `db 'text',0` and so on as a static's type and value.

use crate::numbers::{self, data_unit, first_word};
use crate::script::split;

#[derive(Debug, Clone, PartialEq)]
enum Value {
    Whole(i64),
    Real(f64),
    Text(String),
}

/// What a label in a script holds.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Data {
    values: Vec<(usize, Value)>,
}

/// Whether it's data, or space for some.
pub fn is_data(text: &str) -> bool {
    let (word, _) = first_word(text);
    data_unit(word).is_some() || space_unit(word).is_some() || word.eq_ignore_ascii_case("align")
}

fn space_unit(word: &str) -> Option<usize> {
    match word.to_ascii_lowercase().as_str() {
        "resb" => Some(1),
        "resw" => Some(2),
        "resd" => Some(4),
        "resq" => Some(8),
        _ => None,
    }
}

impl Data {
    /// `size` bytes of zeros.
    pub fn zeros(size: usize) -> Data {
        let unit = if [1, 2, 4, 8].contains(&size) { size } else { 1 };
        Data {
            values: vec![(unit, Value::Whole(0)); size / unit],
        }
    }

    /// Adds one of `is_data`'s, with its numbers ours. The error says why it can't be.
    pub fn add(&mut self, text: &str) -> Result<(), String> {
        let (word, rest) = first_word(text);
        if word.eq_ignore_ascii_case("align") {
            return Ok(());
        }
        if let Some(unit) = space_unit(word) {
            let count = whole(rest).filter(|n| (0..=0x10_0000).contains(n));
            let count = count.ok_or_else(|| format!("`{text}` isn't understood"))?;
            self.values.extend(vec![(unit, Value::Whole(0)); count as usize]);
            return Ok(());
        }
        let unit = data_unit(word).ok_or_else(|| format!("`{text}` isn't data"))?;
        let by_comma = split(rest, ',');
        let parts = if by_comma.len() > 1 { by_comma } else { split(rest, ' ') };
        for part in parts.iter().filter(|p| !p.is_empty()) {
            self.values.push((unit, value(part, unit)?));
        }
        Ok(())
    }

    pub fn size(&self) -> usize {
        self.values.iter().map(|(unit, v)| v.size(*unit)).sum()
    }

    /// Makes it at least `size`, with zeros.
    pub fn grow(&mut self, size: usize) {
        if let Some(more) = size.checked_sub(self.size()) {
            self.values.extend(vec![(1, Value::Whole(0)); more]);
        }
    }

    pub fn bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        for (unit, value) in &self.values {
            match value {
                Value::Text(text) => out.extend(text.bytes()),
                _ => out.extend(&value.bits(*unit).to_le_bytes()[..*unit]),
            }
        }
        out
    }

    /// Its type in Skry.
    pub fn kind(&self) -> String {
        let kind = self.unit_kind();
        match self.count() {
            1 => kind.into(),
            n => format!("[{n}]{kind}"),
        }
    }

    /// Its value in Skry.
    pub fn value(&self) -> String {
        if self.count() != 1 && self.bytes().iter().all(|b| *b == 0) {
            return "{}".into();
        }
        let kind = self.unit_kind();
        let each: Vec<String> = match kind {
            "u8" => self.bytes().iter().map(u8::to_string).collect(),
            "f32" | "f64" => {
                let real = |(unit, v): &(usize, Value)| v.real(*unit).to_string();
                self.values.iter().map(real).collect()
            }
            _ if kind.starts_with('i') => self.values.iter().map(|(_, v)| v.whole().to_string()).collect(),
            _ => self.values.iter().map(|(unit, v)| shown(v.bits(*unit))).collect(),
        };
        match each.len() {
            1 => each[0].clone(),
            _ => format!("{{ {} }}", each.join(", ")),
        }
    }

    pub fn is_whole(&self) -> bool {
        self.count() == 1 && !self.unit_kind().starts_with('f')
    }

    /// Has one number shown as a record shows it, as a float or with a sign.
    pub fn show_as(&mut self, float: bool, signed: bool) {
        let [(unit, value)] = &mut self.values[..] else {
            return;
        };
        let bits = value.bits(*unit);
        match (&value, *unit) {
            (Value::Whole(_), 4 | 8) if float => *value = Value::Real(real_of(bits, *unit)),
            (Value::Whole(_), _) if signed && !float => {
                let shift = 64 - *unit * 8;
                let n = (bits << shift) as i64 >> shift;
                // Told apart from an unsigned one only when it's negative
                *value = Value::Whole(n);
            }
            _ => {}
        }
    }

    fn unit_kind(&self) -> &'static str {
        let unit = self.values.first().map_or(1, |(unit, _)| *unit);
        let same = self.values.iter().all(|(u, _)| *u == unit);
        let has = |is: fn(&Value) -> bool| self.values.iter().any(|(_, v)| is(v));
        if !same || has(|v| matches!(v, Value::Text(_))) {
            return "u8";
        }
        // Infinity isn't written as a float, so it's its bits
        if self
            .values
            .iter()
            .any(|(u, v)| matches!(v, Value::Real(_)) && !real_of(v.bits(*u), *u).is_finite())
        {
            return if unit == 4 { "u32" } else { "u64" };
        }
        let negative = has(|v| matches!(v, Value::Whole(n) if *n < 0));
        match (unit, has(|v| matches!(v, Value::Real(_))), negative) {
            (4, true, _) => "f32",
            (8, true, _) => "f64",
            (1, _, true) if self.values.len() == 1 => "i8",
            (2, _, false) => "u16",
            (2, _, true) => "i16",
            (4, _, false) => "u32",
            (4, _, true) => "i32",
            (8, _, false) => "u64",
            (8, _, true) => "i64",
            _ => "u8",
        }
    }

    fn count(&self) -> usize {
        match self.unit_kind() {
            "u8" => self.size(),
            _ => self.values.len(),
        }
    }
}

impl Value {
    fn size(&self, unit: usize) -> usize {
        match self {
            Value::Text(text) => text.len(),
            _ => unit,
        }
    }

    fn whole(&self) -> i64 {
        match self {
            Value::Whole(n) => *n,
            _ => 0,
        }
    }

    fn bits(&self, unit: usize) -> u64 {
        match self {
            Value::Whole(n) if unit < 8 => *n as u64 & ((1 << (unit * 8)) - 1),
            Value::Whole(n) => *n as u64,
            Value::Real(n) if unit == 4 => (*n as f32).to_bits().into(),
            Value::Real(n) => n.to_bits(),
            Value::Text(_) => 0,
        }
    }

    fn real(&self, unit: usize) -> f64 {
        match self {
            Value::Real(n) => *n,
            _ => real_of(self.bits(unit), unit),
        }
    }
}

fn real_of(bits: u64, unit: usize) -> f64 {
    match unit {
        // By its text, so 1.1 isn't 1.10000002
        4 => f32::from_bits(bits as u32).to_string().parse().unwrap_or(0.0),
        _ => f64::from_bits(bits),
    }
}

/// Big ones in hex, as they're addresses or bits.
fn shown(n: u64) -> String {
    match n {
        0..0x10000 => n.to_string(),
        _ => numbers::hex(n),
    }
}

/// One of ours, decimal or `0x`.
fn whole(text: &str) -> Option<i64> {
    let (negative, digits) = match text.trim().strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text.trim()),
    };
    let n = match digits.strip_prefix("0x") {
        Some(hex) => u64::from_str_radix(hex, 16).ok()?,
        None => digits.parse().ok()?,
    } as i64;
    Some(if negative { n.wrapping_neg() } else { n })
}

fn value(text: &str, unit: usize) -> Result<Value, String> {
    if let Some(quote) = text.chars().next().filter(|c| matches!(c, '"' | '\'')) {
        return Ok(Value::Text(text.trim_matches(quote).into()));
    }
    let cast = text.strip_prefix("(float)").or_else(|| text.strip_prefix("(double)"));
    if let Some(n) = cast.or(Some(text).filter(|t| t.contains('.')))
        && let Ok(n) = n.parse()
        && unit >= 4
    {
        return Ok(Value::Real(n));
    }
    whole(text)
        .map(Value::Whole)
        .ok_or_else(|| format!("its data has `{text}`, which isn't a plain value"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn data(lines: &[&str]) -> Data {
        let mut d = Data::default();
        for l in lines {
            d.add(l).unwrap();
        }
        d
    }

    #[test]
    fn types_and_values() {
        for (lines, kind, value) in [
            (&["dd 0"][..], "u32", "0"),
            (&["dd (float)1.5"], "f32", "1.5"),
            (&["dq (double)2"], "f64", "2"),
            (&["dd -1"], "i32", "-1"),
            (&["dq 0x7FF012345678"], "u64", "0x7FF012345678"),
            (&["db 1 2 0x3"], "[3]u8", "{ 1, 2, 3 }"),
            (&["db 0,0"], "[2]u8", "{}"),
            (&["db 'hi',0"], "[3]u8", "{ 104, 105, 0 }"),
            (&["dd 1.5", "dd 0"], "[2]f32", "{ 1.5, 0 }"),
            (&["dd 1", "dq 0"], "[12]u8", "{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }"),
            (&["resd 4"], "[4]u32", "{}"),
            (&["dq (double)Inf"], "u64", "0x7FF0000000000000"),
        ] {
            let d = data(lines);
            assert_eq!((d.kind().as_str(), d.value().as_str()), (kind, value), "{lines:?}");
        }
        assert!(Data::default().add("dq somewhere").is_err());
        assert_eq!((Data::zeros(8).kind(), Data::zeros(64).kind()), ("u64".into(), "[64]u8".into()));
    }

    #[test]
    fn shown_as_a_record_does() {
        let mut d = data(&["dd 0x3F800000"]);
        d.show_as(true, false);
        assert_eq!((d.kind().as_str(), d.value().as_str()), ("f32", "1"));
        let mut d = data(&["dd 0xFFFFFFFF"]);
        d.show_as(false, true);
        assert_eq!((d.kind().as_str(), d.value().as_str()), ("i32", "-1"));
        let mut d = data(&["db 1"]);
        d.grow(4);
        assert_eq!(d.kind(), "[4]u8");
    }
}
