//! What a table has saved in it: files, and forms as Delphi's own binary, which become Lua's tables.

use miniz_oxide::inflate::decompress_to_vec;
use roxmltree::Node;

use crate::wrs::quoted;

/// One of a table's, by its name.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Saved {
    pub name: String,
    pub data: Vec<u8>,
}

/// Each in `node`. Those that can't be read have their names put in `skipped`.
pub fn all(node: Node, skipped: &mut Vec<String>) -> Vec<Saved> {
    let mut out = Vec::new();
    for one in node.children().filter(Node::is_element) {
        let name = one.attribute("Name").unwrap_or(one.tag_name().name()).to_string();
        match read(one) {
            Some(data) => out.push(Saved { name, data }),
            None => skipped.push(format!("The file {name}")),
        }
    }
    out
}

/// `name` as a file's.
pub fn file_name(name: &str) -> String {
    let safe: String = name
        .chars()
        .map(|c| if c.is_control() || "\\/:*?\"<>|".contains(c) { '_' } else { c })
        .collect();
    let safe = safe.trim_start_matches('.').trim_end_matches(['.', ' ']);
    if safe.is_empty() { "file".into() } else { safe.into() }
}

/// Each number from 0 to 84.
const DIGITS: &[u8; 85] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%()*+,-./:;=?@[]^_{}";

fn from_85(text: &str) -> Option<Vec<u8>> {
    let digits: Option<Vec<u32>> = text
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .map(|b| DIGITS.iter().position(|d| *d == b).map(|i| i as u32))
        .collect();
    let mut out = Vec::new();
    for five in digits?.chunks(5) {
        let whole = (0..5).fold(0u32, |sum, i| sum.wrapping_mul(85).wrapping_add(*five.get(i).unwrap_or(&84)));
        out.extend(&whole.to_be_bytes()[..five.len() - 1]);
    }
    Some(out)
}

fn from_hex(text: &str) -> Option<Vec<u8>> {
    let digits: Option<Vec<u8>> = text
        .chars()
        .filter(|c| !c.is_whitespace())
        .map(|c| c.to_digit(16).map(|d| d as u8))
        .collect();
    let digits = digits.filter(|d| d.len() % 2 == 0)?;
    Some(digits.chunks(2).map(|two| two[0] << 4 | two[1]).collect())
}

/// What `node` holds: text for bytes, compressed, whose first four say how many there are.
pub fn read(node: Node) -> Option<Vec<u8>> {
    let text: String = node.children().filter_map(|n| n.text()).collect();
    let packed = match node.attribute("Encoding") {
        Some(how) if how.eq_ignore_ascii_case("ascii85") => from_85(&text)?,
        Some(_) => return None,
        None => from_hex(&text)?,
    };
    let mut data = decompress_to_vec(&packed).unwrap_or(packed);
    if let Some((size, rest)) = data.split_first_chunk::<4>()
        && u32::from_le_bytes(*size) as usize == rest.len()
    {
        data.drain(..4);
    }
    Some(data)
}

/// A saved form's file, or a form's own binary, as `form` gives it.
pub fn form_file(data: &[u8]) -> Result<String, String> {
    if data.starts_with(MAGIC) {
        return form(data);
    }
    let text = String::from_utf8_lossy(data);
    let document = roxmltree::Document::parse(text.trim_start_matches('\u{feff}')).map_err(|e| e.to_string())?;
    let all = document.descendants().filter(Node::is_element);
    let found = all.filter_map(read).find(|data| data.starts_with(MAGIC));
    form(&found.ok_or("it has no form")?)
}

const MAGIC: &[u8] = b"TPF0";

/// A form's binary as Lua that returns it.
pub fn form(data: &[u8]) -> Result<String, String> {
    let rest = data.strip_prefix(MAGIC).ok_or("it isn't a form")?;
    let mut reader = Reader { rest };
    let mut out = String::from("return ");
    reader.object(0, &mut out).ok_or("the form is cut short or damaged")?;
    out.push('\n');
    Ok(out)
}

struct Reader<'a> {
    rest: &'a [u8],
}

/// Bytes as Lua's text.
fn escaped(data: &[u8]) -> String {
    let mut out = String::from("\"");
    for b in data {
        match b {
            b'"' | b'\\' => out.extend(['\\', *b as char]),
            b' '..=b'~' => out.push(*b as char),
            _ => out.push_str(&format!("\\x{b:02X}")),
        }
    }
    out.push('"');
    out
}

fn indent(depth: usize) -> String {
    "    ".repeat(depth)
}

impl<'a> Reader<'a> {
    fn take(&mut self, count: usize) -> Option<&'a [u8]> {
        let (first, rest) = self.rest.split_at_checked(count)?;
        self.rest = rest;
        Some(first)
    }

    fn array<const N: usize>(&mut self) -> Option<[u8; N]> {
        self.take(N)?.try_into().ok()
    }

    fn byte(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }

    fn count(&mut self) -> Option<usize> {
        Some(u32::from_le_bytes(self.array()?) as usize)
    }

    fn short(&mut self) -> Option<String> {
        let len = self.byte()? as usize;
        Some(String::from_utf8_lossy(self.take(len)?).into_owned())
    }

    /// Whether what's next is the end of a list, which it then passes.
    fn ends(&mut self) -> Option<bool> {
        let ends = *self.rest.first()? == 0;
        if ends {
            self.rest = &self.rest[1..];
        }
        Some(ends)
    }

    fn object(&mut self, depth: usize, out: &mut String) -> Option<()> {
        // Says it's inherited, or where among the others it goes
        if self.rest.first()? & 0xF0 == 0xF0 {
            let flags = self.byte()?;
            if flags & 2 != 0 {
                self.value(depth, &mut String::new())?;
            }
        }
        let (class, name) = (self.short()?, self.short()?);
        let inner = indent(depth + 1);
        out.push_str(&format!("{{\n{inner}class = {}, name = {},\n", quoted(&class), quoted(&name)));
        self.properties(depth + 1, out)?;
        while !self.ends()? {
            out.push_str(&inner);
            self.object(depth + 1, out)?;
            out.push_str(",\n");
        }
        out.push_str(&format!("{}}}", indent(depth)));
        Some(())
    }

    fn properties(&mut self, depth: usize, out: &mut String) -> Option<()> {
        while !self.ends()? {
            let name = self.short()?;
            out.push_str(&format!("{}{{ {}, ", indent(depth), quoted(&name)));
            self.value(depth, out)?;
            out.push_str(" },\n");
        }
        Some(())
    }

    fn value(&mut self, depth: usize, out: &mut String) -> Option<()> {
        let kind = self.byte()?;
        let said = match kind {
            0 | 13 => "nil".into(),
            1 => {
                out.push_str("list = { ");
                while !self.ends()? {
                    self.value(depth, out)?;
                    out.push_str(", ");
                }
                "}".into()
            }
            2 => (self.byte()? as i8).to_string(),
            3 => i16::from_le_bytes(self.array()?).to_string(),
            4 => i32::from_le_bytes(self.array()?).to_string(),
            5 => real(extended(self.array()?)),
            6 => {
                let len = self.byte()? as usize;
                escaped_text(self.take(len)?)
            }
            7 => format!("name = {}", quoted(&self.short()?)),
            8 => "false".into(),
            9 => "true".into(),
            10 => {
                let len = self.count()?;
                format!("data = {}", escaped(self.take(len)?))
            }
            11 => {
                let mut names = Vec::new();
                loop {
                    match self.short()? {
                        name if name.is_empty() => break,
                        name => names.push(quoted(&name)),
                    }
                }
                format!("set = {{ {} }}", names.join(", "))
            }
            12 | 20 => {
                let len = self.count()?;
                escaped_text(self.take(len)?)
            }
            14 => {
                out.push_str("items = {\n");
                while !self.ends()? {
                    // Some say their number first
                    if *self.rest.first()? != 1 {
                        self.value(depth, &mut String::new())?;
                    }
                    self.byte()?;
                    out.push_str(&format!("{}{{\n", indent(depth + 1)));
                    self.properties(depth + 2, out)?;
                    out.push_str(&format!("{}}},\n", indent(depth + 1)));
                }
                format!("{}}}", indent(depth))
            }
            15 => real(f32::from_le_bytes(self.array()?).into()),
            16 => real(i64::from_le_bytes(self.array()?) as f64 / 10000.0),
            17 => real(f64::from_le_bytes(self.array()?)),
            18 | 21 => {
                let len = self.count()?.checked_mul(2)?;
                let units: Vec<u16> = self.take(len)?.chunks(2).map(|two| u16::from_le_bytes([two[0], two[1]])).collect();
                escaped_text(String::from_utf16_lossy(&units).as_bytes())
            }
            19 | 22 => i64::from_le_bytes(self.array()?).to_string(),
            _ => return None,
        };
        out.push_str(&said);
        Some(())
    }
}

/// Text stays readable, unless it isn't UTF-8.
fn escaped_text(data: &[u8]) -> String {
    match str::from_utf8(data) {
        Ok(text) if !text.chars().any(|c| c.is_control() && c != '\n') => quoted(text),
        _ => escaped(data),
    }
}

/// As Lua reads it.
fn real(v: f64) -> String {
    if v.is_finite() { format!("{v:?}") } else { "0.0".into() }
}

/// An x87 ten-byte float.
fn extended(b: [u8; 10]) -> f64 {
    let whole = u64::from_le_bytes(b[..8].try_into().expect("eight")) as f64;
    let top = u16::from_le_bytes([b[8], b[9]]);
    let size = whole * 2f64.powi((top & 0x7FFF) as i32 - 16383 - 63);
    if top & 0x8000 != 0 { -size } else { size }
}

#[cfg(test)]
mod tests {
    use super::*;
    use miniz_oxide::deflate::compress_to_vec;

    fn to_85(data: &[u8]) -> String {
        let mut out = String::new();
        for four in data.chunks(4) {
            let mut all = [0; 4];
            all[..four.len()].copy_from_slice(four);
            let mut whole = u32::from_be_bytes(all);
            let mut five = [0; 5];
            for d in five.iter_mut().rev() {
                *d = DIGITS[(whole % 85) as usize];
                whole /= 85;
            }
            out.push_str(str::from_utf8(&five[..four.len() + 1]).unwrap());
        }
        out
    }

    fn packed(data: &[u8]) -> Vec<u8> {
        let mut all = (data.len() as u32).to_le_bytes().to_vec();
        all.extend(data);
        compress_to_vec(&all, 6)
    }

    fn short(text: &str) -> Vec<u8> {
        let mut out = vec![text.len() as u8];
        out.extend(text.bytes());
        out
    }

    /// A form with a button and a list with two columns.
    fn sample() -> Vec<u8> {
        let mut b = b"TPF0".to_vec();
        for x in [
            short("TCEForm"),
            short("Main"),
            short("Left"),
            vec![3, 0x2C, 1],
            short("Caption"),
            vec![6],
            short("It's \"mine\""),
            short("BorderStyle"),
            vec![7],
            short("bsDialog"),
            short("Visible"),
            vec![9],
            vec![0],
            short("TCEButton"),
            short("Go"),
            short("Anchors"),
            vec![11],
            short("akTop"),
            short("akLeft"),
            vec![0],
            short("Items.Strings"),
            vec![1, 6],
            short("a"),
            vec![6],
            short("b"),
            vec![0],
            short("Columns"),
            vec![14, 1],
            short("Width"),
            vec![2, 90, 0, 0],
            short("Glyph"),
            vec![10, 2, 0, 0, 0, 0xFF, b'x'],
            vec![0, 0],
            vec![0],
        ] {
            b.extend(x);
        }
        b
    }

    const SAMPLE: &str = r#"return {
    class = "TCEForm", name = "Main",
    { "Left", 300 },
    { "Caption", "It's \"mine\"" },
    { "BorderStyle", name = "bsDialog" },
    { "Visible", true },
    {
        class = "TCEButton", name = "Go",
        { "Anchors", set = { "akTop", "akLeft" } },
        { "Items.Strings", list = { "a", "b", } },
        { "Columns", items = {
            {
                { "Width", 90 },
            },
        } },
        { "Glyph", data = "\xFFx" },
    },
}
"#;

    #[test]
    fn a_form_is_lua() {
        assert_eq!(form(&sample()).unwrap(), SAMPLE);
        let short = sample();
        assert!(form(&short[..short.len() - 1]).is_err());
    }

    #[test]
    fn what_is_saved_is_read_in_either_encoding() {
        let data = sample();
        let new = format!(
            "<F><Main Class=\"TCEForm\" Encoding=\"Ascii85\">{}</Main></F>",
            to_85(&packed(&data))
        );
        assert_eq!(form_file(new.as_bytes()).unwrap(), SAMPLE);
        let hex: String = packed(&data).iter().map(|b| format!("{b:02X}")).collect();
        assert_eq!(form_file(format!("<F><Main>{hex}</Main></F>").as_bytes()).unwrap(), SAMPLE);
        assert_eq!(form_file(&data).unwrap(), SAMPLE);
        assert!(form_file(b"<F/>").is_err());
    }

    #[test]
    fn an_extended_is_a_float() {
        assert_eq!(extended([0, 0, 0, 0, 0, 0, 0, 0xC0, 0, 0x40]), 3.0);
        assert_eq!(extended([0; 10]), 0.0);
    }
}
