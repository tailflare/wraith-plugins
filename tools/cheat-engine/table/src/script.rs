//! Splits an Auto Assembler script into statements, by `[ENABLE]` and `[DISABLE]`, and its Lua.

#[derive(Debug, Clone, PartialEq)]
pub enum Statement {
    /// `alloc(newmem, 1000)`, its name in lower case.
    Call { name: String, args: Vec<String> },

    /// `newmem:` or `"game.exe"+10:`, where what follows goes.
    Place(String),

    /// An instruction or data, as it's written.
    Code(String),
}

#[derive(Debug, Clone)]
pub struct Line {
    pub statement: Statement,

    /// From 1.
    pub number: usize,
}

#[derive(Debug, Default)]
pub struct Section {
    pub lines: Vec<Line>,
    pub lua: String,
}

#[derive(Debug, Default)]
pub struct Script {
    pub enable: Section,
    pub disable: Section,

    /// It had `{$try}`, whose `{$except}` part is left out.
    pub has_try: bool,

    /// It has C code.
    pub has_c: bool,
}

/// What's written as `name(...)`. Anything else like that is an instruction or a mistake.
const CALLS: &[&str] = &[
    "alloc",
    "aobscan",
    "aobscanex",
    "aobscanmodule",
    "aobscanregion",
    "assert",
    "createthread",
    "createthreadandwait",
    "dealloc",
    "define",
    "findmonomethod",
    "fullaccess",
    "globalalloc",
    "include",
    "kalloc",
    "label",
    "loadbinary",
    "loadlibrary",
    "luacall",
    "readmem",
    "reassemble",
    "registerlabel",
    "registersymbol",
    "sharedalloc",
    "unregistersymbol",
    "usemono",
];

#[derive(Clone, Copy, PartialEq)]
enum Part {
    Both,
    Enable,
    Disable,
}

/// Whether `text` starts with `with`, in any case.
pub fn starts_with(text: &str, with: &str) -> bool {
    text.get(..with.len()).is_some_and(|start| start.eq_ignore_ascii_case(with))
}

fn find_any_case(text: &str, what: &str) -> Option<usize> {
    text.to_ascii_lowercase().find(what)
}

/// `is_64` is the game, as `[64-bit]` and `[32-bit]` parts are for one or the other.
pub fn parse(source: &str, is_64: bool) -> Script {
    let mut script = Script::default();
    let mut part = Part::Both;
    let mut in_lua = false;
    // Lua before the sections goes on in both
    let mut starts_in_lua = false;
    let mut in_comment = false;
    let mut in_block = false;
    // After `{$except}`, to the end of its section
    let mut skipping = false;
    let mut is_other = false;
    for (index, line) in source.lines().enumerate() {
        if !in_comment && !in_block {
            let section = [("[ENABLE]", Part::Enable), ("[DISABLE]", Part::Disable)]
                .into_iter()
                .find(|(name, _)| line.trim().eq_ignore_ascii_case(name));
            if let Some((_, now)) = section {
                if part == Part::Both {
                    starts_in_lua = in_lua;
                }
                (part, skipping, in_lua, is_other) = (now, false, starts_in_lua, false);
                continue;
            }
            if let Some((bits, starts)) = bits(line.trim()) {
                if bits != is_64 {
                    is_other = starts;
                }
                continue;
            }
            if is_other {
                continue;
            }
        }
        let mut clean = String::new();
        let mut rest = line;
        while let Some(ch) = rest.chars().next() {
            if in_lua {
                let end = find_any_case(rest, "{$asm}");
                if !skipping {
                    script.add_lua(part, &rest[..end.unwrap_or(rest.len())]);
                }
                in_lua = end.is_none();
                rest = end.map_or("", |at| &rest[at + "{$asm}".len()..]);
            } else if in_block {
                in_block = !rest.contains("*/");
                rest = rest.split_once("*/").map_or("", |(_, after)| after);
            } else if in_comment {
                in_comment = !rest.contains('}');
                rest = rest.split_once('}').map_or("", |(_, after)| after);
            } else if ch == '"' || ch == '\'' {
                let end = rest[1..].find(ch).map_or(rest.len(), |at| at + 2);
                clean.push_str(&rest[..end]);
                rest = &rest[end..];
            } else if rest.starts_with("/*") {
                in_block = true;
                rest = &rest[2..];
            } else if rest.starts_with("//") {
                break;
            } else if let Some(after) = rest.strip_prefix("{$") {
                let (name, after) = after.split_once('}').unwrap_or((after, ""));
                rest = after;
                match name.to_ascii_lowercase().as_str() {
                    "try" => script.has_try = true,
                    "except" => skipping = true,
                    "lua" => in_lua = true,
                    "c" | "ccode" => script.has_c = true,
                    n if n.starts_with("ccode") || n.starts_with("luacode") => script.has_c = true,
                    _ => {}
                }
            } else {
                in_comment = ch == '{';
                if !in_comment {
                    clean.push(ch);
                }
                rest = &rest[ch.len_utf8()..];
            }
        }
        if in_lua && line.is_empty() && !skipping {
            script.add_lua(part, "");
        }
        if skipping {
            continue;
        }
        // `luacall(x)` is `x` between `{$lua}` and `{$asm}`
        if let Some(call) = lua_call(clean.trim()) {
            script.add_lua(part, call);
            continue;
        }
        for statement in statements(clean.trim()) {
            script.add(
                part,
                Line {
                    statement,
                    number: index + 1,
                },
            );
        }
    }
    script
}

impl Script {
    fn add(&mut self, part: Part, line: Line) {
        if part != Part::Disable {
            self.enable.lines.push(line.clone());
        }
        if part != Part::Enable {
            self.disable.lines.push(line);
        }
    }

    fn add_lua(&mut self, part: Part, text: &str) {
        if text.trim().is_empty() && !text.is_empty() {
            return;
        }
        let text = text.trim_end();
        for (section, takes) in [(&mut self.enable, part != Part::Disable), (&mut self.disable, part != Part::Enable)] {
            if takes {
                section.lua.push_str(text);
                section.lua.push('\n');
            }
        }
    }

    pub fn has_asm(&self) -> bool {
        !self.enable.lines.is_empty() || !self.disable.lines.is_empty()
    }
}

/// Whether `[64-bit]`, `[/32-bit]` and such are for 64-bit games, and start or end.
fn bits(line: &str) -> Option<(bool, bool)> {
    match line.to_ascii_lowercase().as_str() {
        "[64-bit]" => Some((true, true)),
        "[/64-bit]" => Some((true, false)),
        "[32-bit]" => Some((false, true)),
        "[/32-bit]" => Some((false, false)),
        _ => None,
    }
}

/// What's in `luacall(...)`.
fn lua_call(line: &str) -> Option<&str> {
    let rest = starts_with(line, "luacall").then(|| line["luacall".len()..].trim_start())?;
    rest.strip_prefix('(')?.trim_end_matches(';').trim_end().strip_suffix(')')
}

/// A line can place code and have it, like `newmem: mov eax,1`.
fn statements(text: &str) -> Vec<Statement> {
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(at) = place_end(rest) {
        out.push(Statement::Place(rest[..at].trim().into()));
        rest = rest[at + 1..].trim();
    }
    if rest.is_empty() {
        return out;
    }
    out.push(call(rest).unwrap_or_else(|| Statement::Code(rest.into())));
    out
}

/// Where the `:` after a place is. Not the one in `fs:[30]`.
fn place_end(text: &str) -> Option<usize> {
    // `Game:Player:Update:` is a method's
    if let Some(name) = text.strip_suffix(':')
        && name.contains(':')
        && !name.contains([' ', '\t', '[', ',', '"'])
        && !name.starts_with(':')
        && !name.ends_with(':')
    {
        return Some(name.len());
    }
    let mut depth = 0;
    let mut quote = None;
    for (i, ch) in text.char_indices() {
        match (quote, ch) {
            (Some(q), _) => quote = (q != ch).then_some(q),
            (None, '"' | '\'') => quote = Some(ch),
            (None, '[' | '(') => depth += 1,
            (None, ']' | ')') => depth -= 1,
            (None, ',') => return None,
            (None, ':') if depth == 0 && i > 0 => {
                let name = text[..i].trim();
                let lower = name.to_ascii_lowercase();
                // A module's name can have spaces, like `Example Game.exe+10:`
                let is_place = !name.contains([' ', '\t']) || lower.contains(".exe") || lower.contains(".dll") || name.contains(['+', '"']);
                return is_place.then_some(i);
            }
            _ => {}
        }
    }
    None
}

fn call(text: &str) -> Option<Statement> {
    let (name, inner) = text.split_once('(')?;
    let name = name.trim().to_ascii_lowercase();
    if !CALLS.contains(&name.as_str()) {
        return None;
    }
    let inner = &inner[..inner.rfind(')')?];
    let args = split(inner, ',');
    Some(Statement::Call { name, args })
}

/// The parts of `text` between each `by` that isn't in quotes or brackets.
pub fn split(text: &str, by: char) -> Vec<String> {
    let mut out = Vec::new();
    let mut depth = 0;
    let mut quote = None;
    let mut start = 0;
    for (i, ch) in text.char_indices() {
        match (quote, ch) {
            (Some(q), _) => quote = (q != ch).then_some(q),
            (None, '"' | '\'') => quote = Some(ch),
            (None, '[' | '(') => depth += 1,
            (None, ']' | ')') => depth -= 1,
            (None, _) if ch == by && depth == 0 => {
                out.push(text[start..i].trim().to_string());
                start = i + ch.len_utf8();
            }
            _ => {}
        }
    }
    let last = text[start..].trim();
    if !last.is_empty() || !out.is_empty() {
        out.push(last.to_string());
    }
    out
}

/// `registersymbol(a b, c)` names each of them.
pub fn names(args: &[String]) -> impl Iterator<Item = &str> {
    args.iter().flat_map(|a| a.split_whitespace())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn code(text: &str) -> Statement {
        Statement::Code(text.into())
    }

    #[test]
    fn sections_comments_and_lua() {
        let s = parse(
            "{ Game: kai.exe\n  Author: someone }\ndefine(bytes,48 8B 05)\n[ENABLE]\n\
             aobscanmodule(INJECT,kai.exe,48 8B 05) // should be unique\n\
             newmem: mov eax,1 /* one\n two */\n  mov rax,fs:[30]\n  db 'a // b'\n\
             {$lua}\nprint(\"{x}\")\n{$asm}\n[DISABLE]\nINJECT:\n  db 48 8B 05\n{\n// ORIGINAL\n}\n",
            true,
        );
        let on: Vec<_> = s.enable.lines.iter().map(|l| l.statement.clone()).collect();
        assert_eq!(
            on[1],
            Statement::Call {
                name: "aobscanmodule".into(),
                args: vec!["INJECT".into(), "kai.exe".into(), "48 8B 05".into()],
            }
        );
        assert_eq!(on[2], Statement::Place("newmem".into()));
        assert_eq!(on[3..], [code("mov eax,1"), code("mov rax,fs:[30]"), code("db 'a // b'")]);
        assert_eq!(s.enable.lua.trim(), "print(\"{x}\")");
        assert_eq!(s.disable.lines.len(), 3);
        assert_eq!(s.disable.lines[1].number, 14);
    }

    #[test]
    fn parts_for_the_other_size_are_left_out() {
        let text = "a:\n[64-bit]\nmov rax,1\n[/64-bit]\n[32-bit]\nmov eax,2\n{$lua}\nx()\n{$asm}\n[/32-bit]\nret\n";
        for (is_64, line) in [(true, "mov rax,1"), (false, "mov eax,2")] {
            let s = parse(text, is_64);
            let on: Vec<_> = s.enable.lines.iter().map(|l| l.statement.clone()).collect();
            assert_eq!(on, [Statement::Place("a".into()), code(line), code("ret")]);
            assert_eq!(s.enable.lua.is_empty(), is_64);
        }
    }

    #[test]
    fn a_method_is_a_place() {
        let s = parse("Game.Player:Update+1a:\na: b:\nusemono()\n", true);
        let on: Vec<_> = s.enable.lines.iter().map(|l| l.statement.clone()).collect();
        let place = |text: &str| Statement::Place(text.into());
        assert_eq!(on[..3], [place("Game.Player:Update+1a"), place("a"), place("b")]);
        assert!(matches!(&on[3], Statement::Call { name, .. } if name == "usemono"));
    }

    #[test]
    fn a_lua_call_is_lua() {
        let s = parse("[ENABLE]\nLuaCall(on(1, \"a\"))\n[DISABLE]\nluacall( off() );\n", true);
        assert_eq!((s.enable.lua.as_str(), s.disable.lua.as_str()), ("on(1, \"a\")\n", " off()\n"));
        assert!(!s.has_asm());
    }

    #[test]
    fn lua_before_the_sections_goes_on_in_both() {
        let s = parse("{$lua}\nlocal a = 1\n[ENABLE]\non(a)\n[DISABLE]\noff(a)\n", true);
        assert_eq!(
            (s.enable.lua.as_str(), s.disable.lua.as_str()),
            ("local a = 1\non(a)\n", "local a = 1\noff(a)\n")
        );
        assert!(!s.has_asm());
        let s = parse("[ENABLE]\n{$lua}\non()\n[DISABLE]\na:\nnop\n", true);
        assert_eq!(s.disable.lines.len(), 2);
    }

    #[test]
    fn what_except_does_is_left_out() {
        let s = parse("[ENABLE]\n{$try}\na:\nnop\n{$except}\nb:\nnop\n[DISABLE]\na:\n", true);
        assert!(s.has_try);
        assert_eq!(s.enable.lines.len(), 2);
        assert_eq!(s.disable.lines.len(), 1);
    }
}
