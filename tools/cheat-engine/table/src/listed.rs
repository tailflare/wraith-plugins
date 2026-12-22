//! A table's records as Lua, which `lua/records.lua` makes the address list from.

use std::collections::HashMap;

use crate::keys;
use crate::table::{Entry, Hotkey};
use crate::wrs::quoted;

/// Lua's words for the address list and what's in it.
const WORDS: &[&str] = &["addresslist", "memrec", "memoryrecord", "tableentry"];

/// Whether `lua` looks at the table's records.
pub fn is_used(lua: &str) -> bool {
    let lower = lua.to_ascii_lowercase();
    WORDS.iter().any(|word| lower.contains(word))
}

/// Whether `lua` reads or changes a record's script.
pub fn uses_scripts(lua: &str) -> bool {
    let lower = lua.to_ascii_lowercase();
    lower
        .split(".script")
        .skip(1)
        .any(|rest| !rest.starts_with(|c: char| c.is_ascii_alphanumeric() || c == '_'))
        || lower.contains("getscript")
}

fn kind(entry: &Entry) -> Option<&'static str> {
    Some(match entry.kind.as_str() {
        "Byte" => "vtByte",
        "2 Bytes" => "vtWord",
        "4 Bytes" => "vtDword",
        "8 Bytes" => "vtQword",
        "Float" => "vtSingle",
        "Double" => "vtDouble",
        "String" => "vtString",
        "Array of byte" => "vtByteArray",
        "Binary" => "vtBinary",
        "Pointer" => "vtPointer",
        "Custom" => "vtCustom",
        "Auto Assembler Script" => "vtAutoAssembler",
        _ => return None,
    })
}

/// `hotkey` as Lua. None for an action of a kind there isn't.
fn hotkey(hotkey: &Hotkey, is_key: bool) -> Option<String> {
    let action = match hotkey.action.as_str() {
        "Toggle Activation" => "mrhToggleActivation",
        "Toggle Activation Allow Increase" => "mrhToggleActivationAllowIncrease",
        "Toggle Activation Allow Decrease" => "mrhToggleActivationAllowDecrease",
        "Activate" => "mrhActivate",
        "Deactivate" => "mrhDeactivate",
        "Set Value" => "mrhSetValue",
        "Increase Value" => "mrhIncreaseValue",
        "Decrease Value" => "mrhDecreaseValue",
        _ => return None,
    };
    let codes: Vec<String> = hotkey.keys.iter().map(ToString::to_string).collect();
    let mut parts = vec![format!("keys = {{ {} }}", codes.join(", ")), format!("action = {action}")];
    parts.extend(hotkey.id.map(|id| format!("id = {id}")));
    for (name, text) in [("value", &hotkey.value), ("description", &hotkey.description)] {
        if !text.is_empty() {
            parts.push(format!("{name} = {}", quoted(text)));
        }
    }
    if is_key {
        parts.push("is_key = true".into());
    }
    Some(format!("{{ {} }}", parts.join(", ")))
}

/// A record's tweak, by its path.
pub struct Listed {
    pub path: String,
    pub is_once: bool,
}

/// Whether its hotkeys only turn it on, so nothing's meant to turn it off.
pub fn only_activates(entry: &Entry) -> bool {
    !entry.hotkeys.is_empty() && entry.hotkeys.iter().all(|h| h.action == "Activate")
}

/// A script's Lua without the `assert(false)` it ends in, or null if it doesn't.
pub fn without_failing(lua: &str) -> Option<String> {
    let text = lua.trim_end().trim_end_matches(';').trim_end();
    let (before, last) = text.rsplit_once("assert(")?;
    // `beep` returns nothing
    let (does, rest) = ["beep()", "false", "nil"].iter().find_map(|x| Some((*x, last.strip_prefix(x)?)))?;
    let said = rest.strip_suffix(')')?.trim();
    let is_text = said.is_empty() || said.strip_prefix(',').is_some_and(|x| is_quoted(x.trim()));
    let starts = before.is_empty() || before.ends_with(|c: char| c.is_whitespace() || c == ';');
    let in_comment = before.rsplit('\n').next().is_some_and(|line| line.contains("--"));
    if !is_text || !starts || in_comment || before.contains("cheatTable.assemble") {
        return None;
    }
    Some(if does == "beep()" {
        format!("{before}beep()")
    } else {
        before.into()
    })
}

/// Whether `text` is one string and nothing else.
fn is_quoted(text: &str) -> bool {
    let inner = |q: char| text.strip_prefix(q).and_then(|x| x.strip_suffix(q)).is_some_and(|x| !x.contains(q));
    inner('"') || inner('\'')
}

/// Which of its hotkeys is the key Wraith has for it.
pub fn key_of(entry: &Entry, is_once: bool) -> Option<usize> {
    let fits = |h: &Hotkey| (h.action == "Toggle Activation" || is_once && h.action == "Activate") && keys::chord(&h.keys).is_some();
    entry.hotkeys.iter().position(fits)
}

/// The lines of `entries`, a record to each. `tweaks` has those that are one, and `scripts` says to have their text.
pub fn records(entries: &[Entry], tweaks: &HashMap<*const Entry, Listed>, scripts: bool, depth: usize, out: &mut Vec<String>) {
    let indent = "    ".repeat(depth);
    for entry in entries {
        let mut parts = Vec::new();
        if let Some(id) = entry.id {
            parts.push(format!("id = {id}"));
        }
        parts.push(format!("description = {}", quoted(&entry.description)));
        parts.extend(kind(entry).map(|k| format!("type = {k}")));
        if let Some(address) = entry.address.as_deref().filter(|_| !entry.is_script()) {
            parts.push(format!("address = {}", quoted(address)));
        }
        if !entry.offsets.is_empty() {
            // As the file has them, the last followed first
            let offsets: Vec<String> = entry.offsets.iter().rev().map(|o| quoted(o)).collect();
            parts.push(format!("offsets = {{ {} }}", offsets.join(", ")));
        }
        let size = match entry.kind.as_str() {
            "Array of byte" => entry.byte_length,
            "Binary" => entry.bits.map(|(_, count)| count),
            _ => entry.length,
        };
        parts.extend(size.map(|n| format!("size = {n}")));
        parts.extend(entry.bits.map(|(first, _)| format!("first_bit = {first}")));
        for (is, name) in [
            (entry.unicode, "wide"),
            (entry.hex, "hex"),
            (entry.signed == Some(true), "signed"),
            (entry.group_header, "is_header"),
        ] {
            if is {
                parts.push(format!("{name} = true"));
            }
        }
        if !entry.custom_type.is_empty() {
            parts.push(format!("custom = {}", quoted(&entry.custom_type)));
        }
        if !entry.options.is_empty() {
            parts.push(format!("options = {}", quoted(&format!("[{}]", entry.options.join(",")))));
        }
        if !entry.choices.is_empty() {
            let lines: Vec<String> = entry.choices.iter().map(|(value, label)| format!("{value}:{label}")).collect();
            parts.push(format!("choices = {}", quoted(&lines.join("\n"))));
        }
        parts.extend(entry.choices_link.as_ref().map(|l| format!("link = {}", quoted(l))));
        let tweak = tweaks.get(&std::ptr::from_ref(entry));
        parts.extend(tweak.map(|t| format!("tweak = {}", quoted(&t.path))));
        if tweak.is_some_and(|t| t.is_once) {
            parts.push("is_once = true".into());
        }
        if let Some(text) = entry.script.as_ref().filter(|_| scripts) {
            parts.push(format!("script = {}", quoted(text)));
        }
        let key = tweak.and_then(|t| key_of(entry, t.is_once));
        let hotkeys = entry.hotkeys.iter().enumerate().filter_map(|(i, h)| hotkey(h, key == Some(i)));
        let hotkeys: Vec<String> = hotkeys.collect();
        if !hotkeys.is_empty() {
            parts.push(format!("hotkeys = {{ {} }}", hotkeys.join(", ")));
        }
        let start = format!("{indent}{{ {}", parts.join(", "));
        if entry.children.is_empty() {
            out.push(format!("{start} }},"));
            continue;
        }
        out.push(format!("{start},"));
        records(&entry.children, tweaks, scripts, depth + 1, out);
        out.push(format!("{indent}}},"));
    }
}
