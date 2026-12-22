//! Writes the tweaks as a `.wrs` file.

use crate::convert::{Held, Located, Lua, Patch};

/// What the file shows and holds, by namespace.
#[derive(Debug, Default)]
pub struct Part {
    pub name: String,
    pub title: String,
    pub is_group: bool,

    /// Runs once each time, rather than staying on.
    pub is_once: bool,

    /// Which of a group's switches switch what's in it: `none`, `on`, `off` or `both`.
    pub children: &'static str,
    pub key: Option<String>,
    pub located: Vec<Located>,
    pub held: Vec<Shown>,
    pub patches: Vec<Patch>,
    pub lua: Option<Lua>,

    /// Its record's id, or 0.
    pub record: i64,

    /// For the root, when anything has Lua.
    pub table: Option<Table>,
    pub parts: Vec<Part>,
}

/// What the table's Lua sees of it.
#[derive(Debug, Default)]
pub struct Table {
    pub title: String,

    /// Location text for each symbol.
    pub symbols: Vec<(String, String)>,

    /// As `listed::records` writes them.
    pub records: Vec<String>,

    /// Where each of its files is, by name.
    pub files: Vec<(String, String)>,

    /// Where each of its forms is.
    pub forms: Vec<String>,
}

/// A static, and how the player sees it.
#[derive(Debug, Clone)]
pub struct Shown {
    pub held: Held,

    /// Hidden without one.
    pub label: Option<String>,
    pub choices: Vec<String>,
}

pub fn quoted(text: &str) -> String {
    let mut out = String::from("\"");
    for ch in text.chars() {
        match ch {
            '"' | '\\' => out.extend(['\\', ch]),
            '\n' => out.push_str("\\n"),
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// The whole file. `root` is only its namespace.
pub fn file(root: &Part, needs_cheat_engine: bool) -> String {
    let mut out = format!("namespace {};\nuse Wraith;\n", root.name);
    if needs_cheat_engine {
        out.push_str("use CheatEngine;\n");
    }
    contents(root, 0, true, &mut out);
    out
}

fn line(out: &mut String, depth: usize, text: &str) {
    if !text.is_empty() {
        out.push_str(&"    ".repeat(depth));
        out.push_str(text);
    }
    out.push('\n');
}

fn part(p: &Part, depth: usize, out: &mut String) {
    let kind = if p.is_group { "Group" } else { "Tweak" };
    let mode = if p.is_once { ", once" } else { "" };
    let mut attributes = vec![format!("{kind}({}{mode})", quoted(&p.title))];
    if p.is_group {
        attributes.push(format!("Children({})", p.children));
    }
    if let Some(key) = &p.key {
        attributes.push(format!("Key({})", quoted(key)));
    }
    line(out, depth, &format!("[{}]", attributes.join(", ")));
    line(out, depth, &format!("namespace {} {{", p.name));
    let start = out.len();
    contents(p, depth + 1, false, out);
    // The first thing in it needs no blank line
    if out[start..].starts_with('\n') {
        out.remove(start);
    }
    line(out, depth, "}");
}

fn contents(p: &Part, depth: usize, is_root: bool, out: &mut String) {
    if !p.located.is_empty() || !p.held.is_empty() {
        out.push('\n');
    }
    for x in &p.located {
        let place = if x.location.starts_with("Sig(") {
            x.location.clone()
        } else {
            quoted(&x.location)
        };
        line(out, depth, &format!("[At({place})] static {}: u8;", x.name));
    }
    for x in &p.held {
        let mut attributes = Vec::new();
        match &x.label {
            Some(label) => attributes.push(format!("Label({})", quoted(label))),
            None if !is_root => attributes.push("Hidden".into()),
            None => {}
        }
        if !x.choices.is_empty() {
            let each: Vec<String> = x.choices.iter().map(|c| quoted(c)).collect();
            attributes.push(format!("Choices({{{}}})", each.join(", ")));
        }
        let attributes = if attributes.is_empty() {
            String::new()
        } else {
            format!("[{}] ", attributes.join(", "))
        };
        line(
            out,
            depth,
            &format!(
                "{attributes}static {}: {} = {};",
                x.held.name,
                x.held.data.kind(),
                x.held.data.value()
            ),
        );
    }
    for x in &p.patches {
        let mut attribute = format!("Patch({}", quoted(&x.at));
        if x.size > 0 {
            attribute += &format!(", size: {}", x.size);
        }
        if !x.expect.is_empty() {
            attribute += &format!(", expect: {}", quoted(&x.expect));
        }
        out.push('\n');
        line(out, depth, &format!("[{attribute})]"));
        line(out, depth, &format!("code {} {{", if x.is_bytes { "bytes" } else { "asm" }));
        let has_labels = x.lines.iter().any(|l| l.ends_with(':'));
        for l in &x.lines {
            line(out, depth + if has_labels && !l.ends_with(':') { 2 } else { 1 }, l);
        }
        line(out, depth, "}");
    }
    if let Some(table) = &p.table {
        out.push('\n');
        whole_table(table, p.lua.as_ref(), depth, out);
    } else if let Some(lua) = &p.lua {
        out.push('\n');
        line(out, depth, "code lua {");
        // Before its globals are the table's, as it's found in the block's own
        if !lua.off.trim().is_empty() {
            line(out, depth + 1, "function stop()");
            line(out, depth + 2, "local _ENV = _G");
            called(
                &format!("cheatTable.off({}, function(memrec)", p.record),
                &lua.off,
                "end)",
                depth + 2,
                out,
            );
            line(out, depth + 1, "end");
        }
        if !lua.on.trim().is_empty() {
            line(out, depth + 1, "local _ENV = _G");
            let start = format!("cheatTable.on({}, function(memrec)", p.record);
            called(&start, &lua.on, "end)", depth + 1, out);
        }
        line(out, depth, "}");
    }
    for x in &p.parts {
        out.push('\n');
        part(x, depth, out);
    }
}

/// `lua` as a function's code, between `start` and `end`.
fn called(start: &str, lua: &str, end: &str, depth: usize, out: &mut String) {
    line(out, depth, start);
    for l in lua.trim_matches('\n').lines() {
        line(out, depth + 1, l.trim_end());
    }
    line(out, depth, end);
}

fn whole_table(table: &Table, lua: Option<&Lua>, depth: usize, out: &mut String) {
    line(out, depth, "code lua {");
    line(out, depth + 1, "function stop() cheatTable.close() end");
    line(out, depth + 1, "local _ENV = _G");
    line(out, depth + 1, "cheatTable.open({");
    line(out, depth + 2, &format!("name = {},", quoted(&table.title)));
    if !table.symbols.is_empty() {
        line(out, depth + 2, "symbols = {");
        for (name, location) in &table.symbols {
            line(out, depth + 3, &format!("[{}] = {},", quoted(name), quoted(location)));
        }
        line(out, depth + 2, "},");
    }
    if !table.files.is_empty() {
        line(out, depth + 2, "files = {");
        for (name, path) in &table.files {
            line(out, depth + 3, &format!("[{}] = {},", quoted(name), quoted(path)));
        }
        line(out, depth + 2, "},");
    }
    if !table.forms.is_empty() {
        let paths: Vec<String> = table.forms.iter().map(|path| quoted(path)).collect();
        line(out, depth + 2, &format!("forms = {{ {} }},", paths.join(", ")));
    }
    if !table.records.is_empty() {
        line(out, depth + 2, "records = {");
        for record in &table.records {
            line(out, depth + 3, record);
        }
        line(out, depth + 2, "},");
    }
    if let Some(lua) = lua {
        called("run = function()", &lua.on, "end,", depth + 2, out);
    }
    line(out, depth + 1, "})");
    line(out, depth, "}");
}
