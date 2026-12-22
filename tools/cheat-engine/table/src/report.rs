//! What an import did and didn't bring, for the player.

use std::collections::BTreeMap;

#[derive(Debug, Default)]
pub struct Failed {
    pub title: String,
    pub why: String,
    pub source: String,
}

#[derive(Debug, Default)]
pub struct Report {
    pub table: String,
    pub scripts: usize,
    pub rows: usize,
    pub needs_cheat_engine: bool,
    pub failed: Vec<Failed>,

    /// What's different or unsure, by script.
    pub notes: Vec<(String, Vec<String>)>,

    /// About the addresses.
    pub records: Vec<String>,

    /// Which addresses use each name that nothing defines.
    pub undefined: BTreeMap<String, Vec<String>>,

    /// Parts of the table, like `Structures`.
    pub skipped: Vec<String>,
}

impl Report {
    /// One line of how it went.
    pub fn summary(&self) -> String {
        let done = self.scripts - self.failed.len();
        let scripts = if self.scripts == 1 { "script" } else { "scripts" };
        let addresses = if self.rows == 1 { "address" } else { "addresses" };
        format!("{done} of {} {scripts} and {} {addresses} imported", self.scripts, self.rows)
    }

    pub fn has_more(&self) -> bool {
        !(self.failed.is_empty()
            && self.notes.is_empty()
            && self.records.is_empty()
            && self.undefined.is_empty()
            && self.skipped.is_empty()
            && !self.needs_cheat_engine)
    }

    /// As Markdown.
    pub fn text(&self) -> String {
        let mut out = format!("# {}\n\n{}.\n", self.table, self.summary());
        if self.needs_cheat_engine {
            out.push_str("\nIt has Lua for Cheat Engine, which needs the Cheat Engine plugin to run.\n");
        }
        if !self.failed.is_empty() {
            out.push_str("\n## Not converted\n");
            for f in &self.failed {
                out.push_str(&format!("\n### {}\n\n{}.\n", f.title, capital(&f.why)));
                if !f.source.trim().is_empty() {
                    out.push_str("\n````\n");
                    out.push_str(f.source.trim());
                    out.push_str("\n````\n");
                }
            }
        }
        if !self.notes.is_empty() {
            out.push_str("\n## Worth checking\n\n");
            for (title, notes) in &self.notes {
                for note in notes {
                    out.push_str(&format!("- {title}: {note}.\n"));
                }
            }
        }
        if !self.records.is_empty() || !self.undefined.is_empty() {
            out.push_str("\n## Addresses and hotkeys\n\n");
            for (name, used) in &self.undefined {
                out.push_str(&format!(
                    "- Nothing in the table defines {name}, which these use: {}.\n",
                    used.join(", ")
                ));
            }
            for line in &self.records {
                out.push_str(&format!("- {line}\n"));
            }
        }
        if !self.skipped.is_empty() {
            out.push_str(&format!("\n## Left out of the table\n\n{}.\n", self.skipped.join(", ")));
        }
        out
    }
}

fn capital(text: &str) -> String {
    let mut chars = text.chars();
    chars.next().map_or(String::new(), |c| c.to_uppercase().chain(chars).collect())
}
