//! Cheat Engine's numbers to ours: its `10` is hex and `#10` decimal, where ours are `0x10` and `10`.

use crate::script::starts_with;

/// What a name in a script means.
pub enum Name {
    /// Nothing known, so a word that looks like hex is a number.
    Unknown,

    /// Written like this.
    Known(String),
}

/// Looks names up, and hears of what's unsure.
pub trait Names {
    fn find(&mut self, word: &str) -> Name;

    /// Like `add`, read as a number but maybe a name.
    fn ambiguous(&mut self, word: &str);

    /// Neither a name nor a number.
    fn unknown(&mut self, word: &str);
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Code,
    Data,
    Address,
}

#[derive(Clone, Copy)]
enum Cast {
    Float,
    Double,
    Int,
}

/// A number alone: hex, `#` decimal, or `$` or `0x` hex, with a sign or not.
pub fn parse(text: &str) -> Option<i64> {
    let text = text.trim();
    let (negative, text) = match text.strip_prefix('-') {
        Some(rest) => (true, rest.trim()),
        None => (false, text.strip_prefix('+').unwrap_or(text).trim()),
    };
    let value = if let Some(decimal) = text.strip_prefix('#') {
        return decimal.parse::<i64>().ok().map(|n| if negative { -n } else { n });
    } else if let Some(hex) = text.strip_prefix('$') {
        u64::from_str_radix(hex, 16)
    } else if starts_with(text, "0x") {
        u64::from_str_radix(&text[2..], 16)
    } else {
        u64::from_str_radix(text, 16)
    };
    let value = value.ok()? as i64;
    Some(if negative { value.wrapping_neg() } else { value })
}

/// Ours, in hex from 10.
pub fn format(value: i64) -> String {
    match value {
        i64::MIN..0 => format!("-{}", hex(value.unsigned_abs())),
        _ => hex(value as u64),
    }
}

/// `+0x10` or `-0x10`, to go after an address.
pub fn signed(value: i64) -> String {
    if value < 0 { format(value) } else { format!("+{}", format(value)) }
}

pub fn hex(value: u64) -> String {
    if value < 10 { value.to_string() } else { format!("0x{value:X}") }
}

pub fn is_hex(word: &str) -> bool {
    !word.is_empty() && word.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn is_word(ch: char) -> bool {
    ch.is_alphanumeric() || matches!(ch, '_' | '.' | '@' | '$' | '#' | '?' | '!')
}

/// Whether it's a module, like `game.exe`, or a section of one.
pub fn is_module(word: &str) -> bool {
    let lower = word.to_ascii_lowercase();
    lower.contains(".exe") || lower.contains(".dll")
}

pub fn is_register(word: &str) -> bool {
    let w = word.to_ascii_lowercase();
    const PLAIN: &[&str] = &[
        "al", "ah", "ax", "eax", "rax", "bl", "bh", "bx", "ebx", "rbx", "cl", "ch", "cx", "ecx", "rcx", "dl", "dh", "dx", "edx", "rdx",
        "si", "sil", "esi", "rsi", "di", "dil", "edi", "rdi", "bp", "bpl", "ebp", "rbp", "sp", "spl", "esp", "rsp", "ip", "eip", "rip",
        "cs", "ds", "es", "fs", "gs", "ss", "st",
    ];
    if PLAIN.contains(&w.as_str()) {
        return true;
    }
    let numbered = |prefix: &str, most: u8| {
        let digits = w.strip_prefix(prefix);
        digits.is_some_and(|d| !d.starts_with('+') && d.parse::<u8>().is_ok_and(|n| n <= most))
    };
    if let Some(rest) = w.strip_prefix('r') {
        let number = rest.trim_end_matches(['b', 'w', 'd']);
        if rest.len() - number.len() <= 1 && number.parse::<u8>().is_ok_and(|n| (8..16).contains(&n)) {
            return true;
        }
    }
    numbered("xmm", 31)
        || numbered("ymm", 31)
        || numbered("zmm", 31)
        || numbered("mm", 7)
        || numbered("st", 7)
        || numbered("cr", 8)
        || numbered("dr", 7)
}

fn is_reserved(word: &str) -> bool {
    const SIZES: &[&str] = &["byte", "word", "dword", "qword", "tbyte", "fword", "xmmword", "ymmword", "ptr"];
    is_register(word) || SIZES.iter().any(|s| s.eq_ignore_ascii_case(word))
}

/// The unit of `db`, `dw`, `dd` or `dq`.
pub fn data_unit(word: &str) -> Option<usize> {
    match word.to_ascii_lowercase().as_str() {
        "db" => Some(1),
        "dw" => Some(2),
        "dd" => Some(4),
        "dq" => Some(8),
        _ => None,
    }
}

/// Its first word, and the rest.
pub fn first_word(text: &str) -> (&str, &str) {
    let text = text.trim();
    let end = text.find([' ', '\t']).unwrap_or(text.len());
    (&text[..end], text[end..].trim())
}

/// An instruction, or data, as ours. `nop 3` is a line each.
pub fn statement(text: &str, is_64: bool, names: &mut dyn Names) -> Result<Vec<String>, String> {
    let bad = || format!("`{text}` isn't understood");
    let (mut word, mut rest) = first_word(text);
    let mut out = String::new();
    while ["lock", "rep", "repe", "repz", "repne", "repnz"].contains(&&*word.to_ascii_lowercase()) {
        out.push_str(word);
        out.push(' ');
        (word, rest) = first_word(rest);
    }
    let lower = word.to_ascii_lowercase();
    if lower == "nop" && !rest.is_empty() && !rest.contains(['[', ',']) && !is_register(rest) {
        let count = parse(rest).filter(|n| (1..=512).contains(n)).ok_or_else(bad)?;
        return Ok(vec!["nop".into(); count as usize]);
    }
    let is_jump = lower.starts_with('j') || lower == "call";
    let word = match lower.as_str() {
        "sal" => "shl",
        "jmp1" => "jmp",
        "pushfd" if is_64 => "pushfq",
        "popfd" if is_64 => "popfq",
        _ => word,
    };
    if is_jump {
        for size in ["short ", "near ", "far "] {
            if starts_with(rest, size) {
                rest = rest[size.len()..].trim();
            }
        }
    }
    let mode = if data_unit(word).is_some() { Mode::Data } else { Mode::Code };
    if has_nested(rest) {
        return Err(format!("`{text}` has a pointer in a pointer"));
    }
    if !matches!(mode, Mode::Data) && has_method(rest) {
        return Err(format!("`{text}` names a C# method"));
    }
    let mut operands = rewrite(rest, mode, names).ok_or_else(bad)?;
    if lower == "imul" {
        let parts = crate::script::split(&operands, ',');
        // Its `imul edx,10` is ours with the register twice
        if let [to, by] = &parts[..]
            && (by.starts_with(|c: char| c.is_ascii_digit()) || by.starts_with('-'))
        {
            operands = format!("{to},{to},{by}");
        }
    }
    if (lower == "push" || lower == "pop") && is_register(&operands) {
        // They're 8 bytes on x64, whatever it's called
        let narrow = operands.to_ascii_lowercase();
        if is_64 && let Some(number) = narrow.strip_suffix('d').filter(|r| r.starts_with('r')) {
            operands = number.into();
        } else if is_64 && let Some(name) = narrow.strip_prefix('e') {
            operands = format!("r{name}");
        }
    }
    out.push_str(word);
    if !operands.is_empty() {
        out.push(' ');
        out.push_str(&operands);
    }
    Ok(vec![out])
}

/// Whether it's read as it's assembled, like the inner of `[[game.exe+10]+8]`.
fn has_nested(text: &str) -> bool {
    let mut depth = 0;
    text.chars().any(|c| {
        depth += i32::from(c == '[') - i32::from(c == ']');
        depth > 1
    })
}

/// Whether it has `"Game.Player:Update"`, which isn't text as `db` has.
fn has_method(text: &str) -> bool {
    let mut parts = text.split('"').skip(1).step_by(2);
    parts.any(|p| {
        p.contains(':')
            && p.chars()
                .all(|c| c.is_alphanumeric() || matches!(c, ':' | '.' | '_' | '`' | '<' | '>'))
    })
}

/// Location text, like `[game.exe+0x10]+8`.
pub fn address(text: &str, names: &mut dyn Names) -> Result<String, String> {
    rewrite(text.trim(), Mode::Address, names).ok_or_else(|| format!("`{text}` isn't understood"))
}

/// Quotes a module whose name has spaces or dashes.
fn quote_modules(text: &str) -> String {
    let lower = text.to_ascii_lowercase();
    let mut out = String::new();
    let mut copied = 0;
    let mut quote = None;
    for (i, ch) in text.char_indices() {
        if let Some(q) = quote {
            if q == ch {
                quote = None;
            }
            continue;
        }
        if ch == '"' || ch == '\'' {
            quote = Some(ch);
        }
        // Slices by byte, as a name can have any letters before it
        let is_end = ch == '.' && [".exe", ".dll"].iter().any(|e| lower.as_bytes()[i..].starts_with(e.as_bytes()));
        if !is_end || i < copied {
            continue;
        }
        let in_name = |c: char| c.is_alphanumeric() || matches!(c, '_' | '.' | '-' | ' ' | '\'');
        let before = &text[copied..i];
        let start = before
            .char_indices()
            .rev()
            .take_while(|(_, c)| in_name(*c))
            .last()
            .map_or(i, |(at, _)| copied + at);
        let start = start + (text[start..i].len() - text[start..i].trim_start_matches([' ', '-']).len());
        let after = &text[i + 4..];
        let end = i
            + 4
            + after
                .find(|c: char| !(c.is_alphanumeric() || c == '_' || c == '.'))
                .unwrap_or(after.len());
        let module = &text[start..end];
        if module.contains(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '.'))
            || module.starts_with(|c: char| c.is_ascii_digit())
        {
            out.push_str(&text[copied..start]);
            out.push_str(&format!("\"{module}\""));
            copied = end;
        }
    }
    out.push_str(&text[copied..]);
    out
}

fn rewrite(text: &str, mode: Mode, names: &mut dyn Names) -> Option<String> {
    let text = quote_modules(text).replace("#-", "-#");
    let mut out = String::new();
    let mut rest = &text[..];
    // After `(float)`, a number is decimal
    let mut cast: Option<Cast> = None;
    let mut negative = false;
    while let Some(ch) = rest.chars().next() {
        if ch == '"' || ch == '\'' {
            let end = rest[1..].find(ch)? + 1;
            let inner = &rest[1..end];
            // `'Z'` is its number in code
            if mode == Mode::Code && ch == '\'' && (1..=8).contains(&inner.len()) {
                let value = inner.bytes().rev().fold(0u64, |v, b| v << 8 | b as u64);
                out.push_str(&hex(value));
            } else {
                out.push_str(&rest[..=end]);
            }
            rest = &rest[end + 1..];
            continue;
        }
        if ch == '(' {
            let casts = [("(float)", Cast::Float), ("(double)", Cast::Double), ("(int)", Cast::Int)];
            if let Some((name, to)) = casts.into_iter().find(|(name, _)| starts_with(rest, name)) {
                cast = Some(to);
                rest = rest[name.len()..].trim_start();
                negative = rest.starts_with('-');
                rest = rest.strip_prefix('-').unwrap_or(rest);
                continue;
            }
        }
        if !is_word(ch) {
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
            continue;
        }
        let end = rest.find(|c| !is_word(c)).unwrap_or(rest.len());
        let word = &rest[..end];
        rest = &rest[end..];
        if let Some(to) = cast.take() {
            let n: f64 = word.trim_start_matches('#').parse().ok()?;
            let n = if negative { -n } else { n };
            match (mode, to) {
                (_, Cast::Int) => out.push_str(&format!("{}", n as i64)),
                (Mode::Data, Cast::Float) => out.push_str(&format!("(float){n}")),
                (Mode::Data, Cast::Double) => out.push_str(&format!("(double){n}")),
                (_, Cast::Float) => out.push_str(&hex((n as f32).to_bits().into())),
                (_, Cast::Double) => out.push_str(&hex(n.to_bits())),
            }
            continue;
        }
        out.push_str(&number_or_name(word, names)?);
    }
    Some(out)
}

fn number_or_name(word: &str, names: &mut dyn Names) -> Option<String> {
    if let Some(decimal) = word.strip_prefix('#') {
        decimal.parse::<f64>().ok()?;
        // A leading 0 would be read the same, but not as `00`
        let trimmed = decimal.trim_start_matches('0');
        return Some(if trimmed.is_empty() || trimmed.starts_with('.') {
            format!("0{trimmed}")
        } else {
            trimmed.into()
        });
    }
    if let Some(digits) = word.strip_prefix('$').filter(|d| is_hex(d)) {
        return Some(hex_text(digits));
    }
    if starts_with(word, "0x") && is_hex(&word[2..]) {
        return Some(hex_text(&word[2..]));
    }
    if is_reserved(word) {
        return Some(word.into());
    }
    if word.starts_with(|c: char| c.is_ascii_digit()) && word.contains('.') && word.parse::<f64>().is_ok() {
        return Some(word.into());
    }
    if let Name::Known(name) = names.find(word) {
        return Some(name);
    }
    if is_hex(word) {
        if word.len() >= 3 && !word.contains(|c: char| c.is_ascii_digit()) {
            names.ambiguous(word);
        }
        return Some(hex_text(word));
    }
    // Its `r8l` is ours with a b
    let low = word.to_ascii_lowercase();
    if let Some(register) = low
        .strip_suffix('l')
        .filter(|r| r.len() > 1 && is_register(r) && r.starts_with('r'))
    {
        return Some(format!("{register}b"));
    }
    if !is_module(word) {
        names.unknown(word);
    }
    Some(word.into())
}

fn hex_text(digits: &str) -> String {
    let digits = digits.trim_start_matches('0').to_ascii_uppercase();
    match digits.as_bytes() {
        [] => "0".into(),
        [b'0'..=b'9'] => digits,
        _ => format!("0x{digits}"),
    }
}

/// A byte pattern like `48 8B ?? 05`. Half a byte becomes a whole `??`.
pub fn pattern(text: &str) -> Option<String> {
    let mut digits = String::new();
    for token in text.split([' ', '\t', ',']).filter(|t| !t.is_empty()) {
        if token.len() == 1 {
            digits.push(if matches!(token, "?" | "*") { '?' } else { '0' });
        }
        digits.push_str(token);
        if digits.len() % 2 != 0 {
            return None;
        }
    }
    let mut out = Vec::new();
    for pair in digits.as_bytes().chunks(2) {
        if pair.iter().any(|b| matches!(b, b'?' | b'*' | b'x' | b'X')) {
            out.push("??".to_string());
        } else if pair.iter().all(u8::is_ascii_hexdigit) {
            out.push(String::from_utf8_lossy(pair).to_ascii_uppercase());
        } else {
            return None;
        }
    }
    (!out.is_empty()).then(|| out.join(" "))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Fixture {
        ambiguous: Vec<String>,
        unknown: Vec<String>,
    }

    impl Names for Fixture {
        fn find(&mut self, word: &str) -> Name {
            match word {
                "newmem" | "bad" | "GodMode" | "code" => Name::Known(word.into()),
                "pbase" => Name::Known("pBase".into()),
                _ => Name::Unknown,
            }
        }
        fn ambiguous(&mut self, word: &str) {
            self.ambiguous.push(word.into());
        }
        fn unknown(&mut self, word: &str) {
            self.unknown.push(word.into());
        }
    }

    #[test]
    fn instructions() {
        for (theirs, ours) in [
            ("mov eax, [rdi+00000290]", "mov eax, [rdi+0x290]"),
            ("mov eax,10", "mov eax,0x10"),
            ("mov eax,#12", "mov eax,12"),
            ("mov r11d,#-9999999", "mov r11d,-9999999"),
            ("sub rsp,$28", "sub rsp,0x28"),
            ("mov rax,[rcx+rdx*8+10]", "mov rax,[rcx+rdx*8+0x10]"),
            ("lea rcx,[game.exe+1234]", "lea rcx,[game.exe+0x1234]"),
            ("jmp \"My Game.exe\"+04C", "jmp \"My Game.exe\"+0x4C"),
            ("mov rax,[My Game-x64.exe+10]", "mov rax,[\"My Game-x64.exe\"+0x10]"),
            ("mov rax,[pbase]", "mov rax,[pBase]"),
            ("rep movsb", "rep movsb"),
            ("lock xadd [rcx],eax", "lock xadd [rcx],eax"),
            ("mov dword ptr [rax+10],(float)100", "mov dword ptr [rax+0x10],0x42C80000"),
            ("mov [rax],(float)-1", "mov [rax],0xBF800000"),
            ("mov rax,(double)1", "mov rax,0x3FF0000000000000"),
            ("cmp byte ptr [eax+91],'Z'", "cmp byte ptr [eax+0x91],0x5A"),
            ("dd (float)-1.5", "dd (float)-1.5"),
            ("dq (int)1711", "dq 1711"),
            ("db 90 90 EB", "db 0x90 0x90 0xEB"),
            ("db 'hi',0", "db 'hi',0"),
            ("fld st(1)", "fld st(1)"),
            ("mov [rsp+20],r14l", "mov [rsp+0x20],r14b"),
            ("jmp short newmem", "jmp newmem"),
            ("jmp far newmem", "jmp newmem"),
            ("push r8d", "push r8"),
            ("push ebx", "push rbx"),
            ("sal eax,2", "shl eax,2"),
            ("imul edx,#100", "imul edx,edx,100"),
            ("imul edx,ecx", "imul edx,ecx"),
            ("jmp bad", "jmp bad"),
            ("mov cl,dl", "mov cl,dl"),
            ("mov al,C8", "mov al,0xC8"),
        ] {
            assert_eq!(statement(theirs, true, &mut Fixture::default()).unwrap(), [ours], "{theirs}");
        }
        assert_eq!(statement("nop 10", true, &mut Fixture::default()).unwrap().len(), 16);
        assert!(statement("mov eax,#", true, &mut Fixture::default()).is_err());
    }

    #[test]
    fn pushes_on_x86_stay() {
        assert_eq!(statement("push ebx", false, &mut Fixture::default()).unwrap(), ["push ebx"]);
    }

    #[test]
    fn unsure_words_are_told() {
        let mut names = Fixture::default();
        assert_eq!(statement("mov eax,BEEF", true, &mut names).unwrap(), ["mov eax,0xBEEF"]);
        assert_eq!(statement("call somefunc", true, &mut names).unwrap(), ["call somefunc"]);
        statement("mov ah,FF", true, &mut names).unwrap();
        assert_eq!((names.ambiguous, names.unknown), (vec!["BEEF".into()], vec!["somefunc".into()]));
    }

    #[test]
    fn addresses_and_patterns() {
        let mut names = Fixture::default();
        for (theirs, ours) in [
            ("[[GodMode]+10]+8", "[[GodMode]+0x10]+8"),
            ("My Game.exe+1D3", "\"My Game.exe\"+0x1D3"),
            ("Game-Win64-Shipping.exe+50", "\"Game-Win64-Shipping.exe\"+0x50"),
            ("03AA00A0", "0x3AA00A0"),
            ("+297990", "+0x297990"),
        ] {
            assert_eq!(address(theirs, &mut names).unwrap(), ours);
        }
        assert_eq!(pattern("7C??488B").unwrap(), "7C ?? 48 8B");
        assert_eq!(pattern("48 8b ** xx 4? 5").unwrap(), "48 8B ?? ?? ?? 05");
        assert_eq!(pattern("0F4"), None);
        assert_eq!((parse("-10"), parse("#10"), parse("x")), (Some(-16), Some(10), None));
        assert_eq!(format(-16), "-0x10");
    }
}
