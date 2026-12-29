//! A whole table: its scripts as one `.wrs`, its records as rows, and a report of the rest.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use crate::convert::{self, Env, Failure, Held, Instruction, Located, Patch, Tweak, identifier};
use crate::records::{self, Places, Row};
use crate::saved::{self, Saved};
use crate::script::{self, Script, Statement};
use crate::table::{self, Entry, Table};
use crate::wrs::{self, Part, Shown};
use crate::{keys, listed, numbers, report};

/// What the plugin asks Wraith.
pub struct Wraith<'a> {
    /// Whether the game is x64.
    pub is_64: bool,

    /// The instructions in some bytes. None if they aren't all code.
    pub decode: &'a dyn Fn(&[u8]) -> Option<Vec<Instruction>>,

    /// Whether it assembles, or why not.
    pub assemble: &'a dyn Fn(&str) -> Result<(), String>,
}

#[derive(Debug, Default)]
pub struct Import {
    /// The table's name, as a namespace.
    pub name: String,

    /// The `.wrs` file, or empty when the table has no scripts that work.
    pub script: String,
    pub rows: Vec<Row>,

    /// The table's files and forms, by where in the project they go.
    pub assets: Vec<Saved>,
    pub needs_cheat_engine: bool,
    pub report: report::Report,
}

/// What's said of a script that Cheat Engine couldn't assemble either.
const BAD_ASM: &str = "its asm doesn't assemble";

/// Text as Lua's, over as many lines as it has.
fn long(text: &str) -> String {
    let mut equals = String::from("=");
    while text.contains(&format!("]{equals}]")) {
        equals.push('=');
    }
    format!("[{equals}[\n{text}]{equals}]")
}

/// A script, and its names in lower case.
struct Source<'a> {
    entry: &'a Entry,
    script: Script,
    own: BTreeSet<String>,
    registered: Vec<String>,
}

/// Reads `data`, a table called `file`. The error says why it isn't one.
pub fn import(file: &str, data: &[u8], wraith: &Wraith) -> Result<Import, String> {
    let table = table::read(data)?;
    let stem = file.rsplit(['/', '\\']).next().unwrap_or(file);
    let stem = stem.rsplit_once('.').map_or(stem, |(stem, _)| stem);
    let mut sources = Vec::new();
    for entry in &table.entries {
        find_scripts(entry, wraith.is_64, &mut sources);
    }
    let main = main_module(&table, wraith.is_64);
    let mut i = Importer {
        wraith,
        main,
        lua: table.lua.clone().unwrap_or_default(),
        root: Part {
            name: pascal(stem, "Table"),
            ..Default::default()
        },
        report: report::Report {
            table: stem.into(),
            scripts: sources.len(),
            skipped: table.skipped.clone(),
            ..Default::default()
        },
        sources,
        done: Vec::new(),
        symbols: BTreeMap::new(),
        shared: HashMap::new(),
        paths: HashMap::new(),
        tweaks: HashMap::new(),
        rows: Vec::new(),
        linked: HashMap::new(),
        address_words: BTreeSet::new(),
        lua_words: BTreeSet::new(),
    };
    for entry in &table.entries {
        entry.each(&mut |e| {
            let texts = e.address.iter().chain(&e.offsets);
            i.address_words
                .extend(texts.flat_map(|t| convert::words(t)).map(str::to_ascii_lowercase));
            if !e.choices.is_empty() {
                i.linked.entry(e.description.clone()).or_insert(&e.choices);
            }
        });
    }
    i.find_symbols(&table);
    i.convert_all();
    i.share();
    let mut root = std::mem::take(&mut i.root);
    let mut next = 0;
    let taken = root
        .located
        .iter()
        .map(|x| x.name.clone())
        .chain(root.held.iter().map(|x| x.held.name.clone()))
        .collect();
    root.parts = i.parts(&table.entries, &root.name, taken, &mut next);
    if let Some(lua) = &table.lua {
        root.lua = Some(convert::Lua {
            on: lua.clone(),
            off: String::new(),
        });
    }
    let mut next = 0;
    let mut rows = Vec::new();
    for entry in &table.entries {
        i.record(entry, None, 0, &mut Vec::new(), &mut next, &mut rows);
    }
    let needs_cheat_engine = has_lua(&root) || !table.forms.is_empty();
    let mut assets = Vec::new();
    if needs_cheat_engine {
        let mut seen = i.table(&table, stem);
        i.save(&table, &root.name, &mut seen, &mut assets);
        root.table = Some(seen);
    } else if !table.files.is_empty() {
        // Only Lua reads them
        i.report.skipped.push("Files".into());
    }
    i.report.needs_cheat_engine = needs_cheat_engine;
    i.report.rows = rows.iter().filter(|r| !r.is_group).count();
    let script = if root.parts.is_empty() && root.table.is_none() {
        String::new()
    } else {
        wrs::file(&root, needs_cheat_engine)
    };
    Ok(Import {
        name: root.name,
        script,
        rows,
        assets,
        needs_cheat_engine,
        report: i.report,
    })
}

fn has_lua(part: &Part) -> bool {
    part.lua.is_some() || part.parts.iter().any(has_lua)
}

fn find_scripts<'a>(entry: &'a Entry, is_64: bool, out: &mut Vec<Source<'a>>) {
    if entry.is_script() {
        let script = script::parse(entry.script.as_deref().unwrap_or_default(), is_64);
        let own = declared(&script);
        let registered = convert::registered(&script);
        out.push(Source {
            entry,
            script,
            own,
            registered,
        });
    }
    for child in &entry.children {
        find_scripts(child, is_64, out);
    }
}

/// Every name a script makes, in lower case.
fn declared(script: &Script) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for line in &script.enable.lines {
        if let Statement::Call { name, args } = &line.statement {
            match name.as_str() {
                "label" => out.extend(script::names(args).map(str::to_ascii_lowercase)),
                n if n.contains("alloc") && n != "dealloc" || n.starts_with("aobscan") || n == "define" => {
                    out.extend(args.first().map(|a| a.to_ascii_lowercase()));
                }
                _ => {}
            }
        }
    }
    out
}

/// The exe the table names most.
fn main_module(table: &Table, is_64: bool) -> Option<String> {
    let mut counts: BTreeMap<String, (usize, String)> = BTreeMap::new();
    let mut count = |text: &str| {
        let lower = text.to_ascii_lowercase();
        for (at, _) in lower.match_indices(".exe") {
            let in_name = |c: char| c.is_alphanumeric() || matches!(c, '_' | '-' | '.' | ' ' | '\'');
            let start = lower[..at]
                .char_indices()
                .rev()
                .take_while(|(_, c)| in_name(*c))
                .last()
                .map_or(at, |(i, _)| i);
            let Some(name) = text.get(start..at + 4).map(str::trim) else {
                continue;
            };
            counts.entry(name.to_ascii_lowercase()).or_insert((0, name.into())).0 += 1;
        }
    };
    for entry in &table.entries {
        entry.each(&mut |e| {
            count(e.address.as_deref().unwrap_or_default());
            // Not from comments, which say it in sentences
            let script = script::parse(e.script.as_deref().unwrap_or_default(), is_64);
            for line in &script.enable.lines {
                match &line.statement {
                    Statement::Call { args, .. } => args.iter().for_each(|a| count(a)),
                    Statement::Place(text) => count(text),
                    Statement::Code(_) => {}
                }
            }
        });
    }
    let (_, (_, name)) = counts.into_iter().max_by_key(|(_, (n, _))| *n)?;
    Some(name)
}

/// A title as a namespace's name.
fn pascal(title: &str, otherwise: &str) -> String {
    let mut out = String::new();
    let apostrophes: String = title.chars().filter(|c| *c != '\'').collect();
    for word in apostrophes.split(|c: char| !c.is_ascii_alphanumeric()).filter(|w| !w.is_empty()) {
        out.push(word.as_bytes()[0].to_ascii_uppercase() as char);
        out.push_str(&word[1..]);
    }
    if out.is_empty() {
        return otherwise.into();
    }
    if out.starts_with(|c: char| c.is_ascii_digit()) {
        out.insert_str(0, otherwise);
    }
    // Words the file means something else by
    const TAKEN: &[&str] = &[
        "Wraith",
        "Skry",
        "CheatEngine",
        "Tweak",
        "Group",
        "Children",
        "Key",
        "Label",
        "Choices",
        "Hidden",
        "Patch",
        "Inject",
        "At",
        "Sig",
        "Module",
        "FirstMatch",
        "None",
        "On",
        "Off",
        "Both",
    ];
    if TAKEN.contains(&out.as_str()) {
        out.push_str(otherwise);
    }
    identifier(&out)
}

struct Importer<'a> {
    wraith: &'a Wraith<'a>,
    main: Option<String>,

    /// The table's own Lua.
    lua: String,
    root: Part,
    sources: Vec<Source<'a>>,

    /// What each of `sources` became.
    done: Vec<Result<Tweak, Failure>>,

    /// The table's own symbols, as location text, by lower case.
    symbols: BTreeMap<String, Located>,

    /// Names in the root namespace, from lower case.
    shared: HashMap<String, String>,

    /// Each script's namespace.
    paths: HashMap<usize, String>,

    /// Each tweak's and group's path, like `MyGame/InfiniteHealth`.
    tweaks: HashMap<*const Entry, listed::Listed>,
    rows: Vec<Shown>,
    linked: HashMap<String, &'a Vec<(String, String)>>,

    /// Words in its addresses, in lower case.
    address_words: BTreeSet<String>,

    /// Words in its Lua, in lower case, as it can name places while it runs.
    lua_words: BTreeSet<String>,
    report: report::Report,
}

/// Where records' names are, seen from inside some scripts.
struct Seen<'a, 'b> {
    importer: &'b Importer<'a>,
    within: &'b [usize],
}

impl Places for Seen<'_, '_> {
    fn find(&mut self, name: &str) -> Option<String> {
        self.importer.place_of(name, self.within)
    }
}

fn grouped(location: &str) -> String {
    let is_one = location.starts_with("Sig(") || !location.contains(['+', '-', '*']);
    if is_one { location.into() } else { format!("({location})") }
}

impl<'a> Importer<'a> {
    fn find_symbols(&mut self, table: &Table) {
        for (name, address) in &table.symbols {
            match records::place(
                address,
                &[],
                None,
                &mut Seen {
                    importer: self,
                    within: &[],
                },
            ) {
                Ok(p) if p.unknown.is_empty() => {
                    self.symbols.insert(
                        name.to_ascii_lowercase(),
                        Located {
                            name: identifier(name),
                            location: p.location,
                        },
                    );
                }
                _ => self
                    .report
                    .records
                    .push(format!("The symbol {name}, at `{address}`, uses a name nothing defines.")),
            }
        }
    }

    /// Whether any of its Lua is `like` that, but for its files'.
    fn has_lua(&self, like: fn(&str) -> bool) -> bool {
        let scripts = self.sources.iter().flat_map(|s| [&s.script.enable.lua, &s.script.disable.lua]);
        scripts.chain([&self.lua]).any(|lua| like(lua))
    }

    /// Whether its Lua gets the table's records, which then have their hotkeys too.
    fn lists_records(&self) -> bool {
        self.has_lua(listed::is_used)
    }

    /// What its Lua sees of the table.
    fn table(&self, table: &Table, title: &str) -> wrs::Table {
        let registered = self.sources.iter().flat_map(|s| &s.registered);
        let names = registered.chain(table.symbols.iter().map(|(name, _)| name));
        let names: BTreeSet<&String> = names.filter(|n| !self.is_made_later(n)).collect();
        let symbols = names.into_iter().filter_map(|n| Some((n.clone(), self.place_of(n, &[])?)));
        let mut records = Vec::new();
        if self.lists_records() {
            let is_in_files = table.files.iter().any(|f| listed::uses_scripts(&String::from_utf8_lossy(&f.data)));
            let scripts = is_in_files || self.has_lua(listed::uses_scripts);
            listed::records(&table.entries, &self.tweaks, scripts, 0, &mut records);
        }
        wrs::Table {
            title: title.into(),
            symbols: symbols.collect(),
            records,
            ..Default::default()
        }
    }

    /// Puts the table's files and forms in `assets`, and where they are in `seen`.
    fn save(&mut self, table: &Table, name: &str, seen: &mut wrs::Table, assets: &mut Vec<Saved>) {
        for file in &table.files {
            let path = format!("assets/{name}/{}", saved::file_name(&file.name));
            seen.files.push((file.name.clone(), path.clone()));
            assets.push(Saved {
                name: path,
                data: file.data.clone(),
            });
        }
        for one in &table.forms {
            match saved::form(&one.data) {
                Ok(lua) => {
                    let path = format!("assets/{name}/forms/{}.lua", saved::file_name(&one.name));
                    seen.forms.push(path.clone());
                    assets.push(Saved {
                        name: path,
                        data: lua.into_bytes(),
                    });
                }
                Err(why) => self.report.skipped.push(format!("The form {}, as {why}", one.name)),
            }
        }
    }

    fn convert_all(&mut self) {
        // The first to register a name is whose others get
        let mut others: HashMap<String, String> = HashMap::new();
        for source in &self.sources {
            for name in &source.registered {
                others.entry(name.to_ascii_lowercase()).or_insert_with(|| identifier(name));
            }
        }
        for (key, symbol) in &self.symbols {
            others.entry(key.clone()).or_insert_with(|| symbol.name.clone());
        }
        let lua = self
            .sources
            .iter()
            .flat_map(|s| [&s.script.enable.lua, &s.script.disable.lua])
            .chain([&self.lua]);
        self.lua_words = lua
            .flat_map(|l| l.split(|c: char| !(c.is_alphanumeric() || c == '_')))
            .map(str::to_ascii_lowercase)
            .collect();
        for source in &self.sources {
            let mut seen = others.clone();
            seen.retain(|name, _| !source.own.contains(name));
            let env = Env {
                is_64: self.wraith.is_64,
                main: self.main.as_deref(),
                others: &seen,
                lua_words: &self.lua_words,
                address_words: &self.address_words,
                decode: self.wraith.decode,
            };
            let mut result = convert::convert(&source.script, &env);
            if let Ok(tweak) = &result {
                let names: Vec<&str> = tweak
                    .located
                    .iter()
                    .map(|x| x.name.as_str())
                    .chain(tweak.held.iter().map(|x| x.name.as_str()))
                    .collect();
                let others = tweak
                    .uses
                    .iter()
                    .map(|u| seen[u].as_str())
                    .chain(tweak.from_lua.iter().map(String::as_str));
                let names: Vec<&str> = names.into_iter().chain(others).collect();
                let bad = tweak
                    .patches
                    .iter()
                    .filter(|p| !p.is_bytes)
                    .find_map(|p| (self.wraith.assemble)(&placed(p, self.wraith.is_64, &names)).err());
                if let Some(why) = bad {
                    result = Err(Failure {
                        why: format!("{BAD_ASM}: {why}"),
                        located: tweak.located.clone(),
                    });
                }
            }
            self.done.push(result);
        }
        // One that uses what another couldn't bring can't work either, nor can one using that
        loop {
            let mut changed = false;
            for i in 0..self.done.len() {
                let Ok(tweak) = &self.done[i] else { continue };
                let Some(name) = tweak
                    .uses
                    .iter()
                    .find(|u| self.owner(u).is_none() && !self.symbols.contains_key(*u))
                else {
                    continue;
                };
                let from = self
                    .sources
                    .iter()
                    .find(|s| s.registered.iter().any(|r| r.eq_ignore_ascii_case(name)));
                let from = from.map_or("another script", |s| s.entry.description.as_str());
                self.done[i] = Err(Failure {
                    why: format!("it needs {name} from \"{from}\", which couldn't be converted"),
                    located: tweak.located.clone(),
                });
                changed = true;
            }
            if !changed {
                break;
            }
        }
    }

    fn located(&self, i: usize) -> &[Located] {
        match &self.done[i] {
            Ok(tweak) => &tweak.located,
            Err(failure) => &failure.located,
        }
    }

    fn held(&self, i: usize) -> &[Held] {
        self.done[i].as_ref().map_or(&[], |t| &t.held)
    }

    /// Whether script `i` has `name` for others.
    fn publishes(&self, i: usize, name: &str) -> bool {
        let source = &self.sources[i];
        if !source.registered.iter().any(|r| r.eq_ignore_ascii_case(name)) {
            return false;
        }
        let ours = identifier(name);
        let is = |n: &str| n.eq_ignore_ascii_case(&ours);
        self.located(i).iter().any(|x| is(&x.name)) || self.held(i).iter().any(|x| is(&x.name))
    }

    /// The first script that has `name` for others.
    fn owner(&self, name: &str) -> Option<usize> {
        (0..self.sources.len()).find(|i| self.publishes(*i, name))
    }

    /// Moves what scripts use of each other's into the root namespace, which they all see.
    fn share(&mut self) {
        let uses: BTreeSet<String> = self.done.iter().flatten().flat_map(|t| t.uses.clone()).collect();
        for name in uses {
            // Another one brought it along
            if self.shared.contains_key(&name.to_ascii_lowercase()) {
                continue;
            }
            let ours = identifier(&name);
            let is = |n: &str| n.eq_ignore_ascii_case(&ours);
            let Some(owner) = self.owner(&name) else {
                let symbol = self.symbols[&name].clone();
                self.shared.insert(name, symbol.name.clone());
                self.root.located.push(symbol);
                continue;
            };
            // Others that make the same one share it, as Cheat Engine has only one at a time
            if let Some(x) = self.located(owner).iter().find(|x| is(&x.name)).cloned() {
                for tweak in self.done.iter_mut().flatten() {
                    tweak
                        .located
                        .retain(|y| !y.name.eq_ignore_ascii_case(&x.name) || y.location != x.location);
                }
                self.shared.insert(name, x.name.clone());
                // One that goes by the owner's data brings it along
                let base = x.location.split(['+', '-']).next().unwrap_or_default().to_string();
                if let Some(held) = self.held(owner).iter().find(|h| h.name == base).cloned()
                    && let Ok(tweak) = &mut self.done[owner]
                {
                    tweak.held.retain(|h| h.name != base);
                    self.shared.insert(base.to_ascii_lowercase(), base);
                    self.root.held.push(Shown {
                        held,
                        label: None,
                        choices: Vec::new(),
                    });
                }
                self.root.located.push(x);
            } else if let Some(x) = self.held(owner).iter().find(|x| is(&x.name)).cloned() {
                for tweak in self.done.iter_mut().flatten() {
                    tweak
                        .held
                        .retain(|y| !y.name.eq_ignore_ascii_case(&x.name) || y.data.kind() != x.data.kind());
                }
                self.shared.insert(name, x.name.clone());
                self.root.held.push(Shown {
                    held: x,
                    label: None,
                    choices: Vec::new(),
                });
            }
        }
        // Statics find others only above them
        let names: Vec<String> = self.root.located.iter().map(|x| x.name.clone()).collect();
        self.root
            .located
            .sort_by_key(|x| names.iter().filter(|n| x.location.contains(n.as_str())).count());
    }

    fn choices(&self, entry: &Entry) -> Vec<String> {
        let link = entry.choices_link.as_ref().and_then(|l| self.linked.get(l).copied());
        let list = if entry.choices.is_empty() { link } else { Some(&entry.choices) };
        let mut seen = BTreeSet::new();
        let number = |value: &str| {
            if entry.hex {
                numbers::parse(value)
            } else {
                value.parse::<i64>().ok()
            }
        };
        let each = list
            .into_iter()
            .flatten()
            .filter_map(|(value, label)| Some((number(value)?, label)));
        each.filter(|(n, _)| seen.insert(*n))
            .map(|(n, label)| format!("{n}: {label}"))
            .collect()
    }

    /// The tweaks in `entries`. `next` is which script is next, as they were found.
    fn parts(&mut self, entries: &'a [Entry], path: &str, mut taken: BTreeSet<String>, next: &mut usize) -> Vec<Part> {
        let mut out = Vec::new();
        for entry in entries {
            if !entry.has_scripts() {
                continue;
            }
            let index = entry.is_script().then(|| {
                *next += 1;
                *next - 1
            });
            let is_group = entry.children.iter().any(Entry::has_scripts);
            let title = title(entry);
            let base = pascal(&title, if is_group { "Group" } else { "Tweak" });
            let mut name = base.clone();
            for n in 2.. {
                if taken.insert(name.to_ascii_lowercase()) {
                    break;
                }
                name = format!("{base}{n}");
            }
            let path = format!("{path}.{name}");
            let mut part = Part {
                name,
                record: entry.id.unwrap_or(0),
                title: title.clone(),
                is_group,
                children: match (entry.activate_children, entry.deactivate_children) {
                    (true, true) => "both",
                    (true, false) => "on",
                    (false, true) => "off",
                    (false, false) => "none",
                },
                ..Default::default()
            };
            let mut is_done = false;
            if let Some(i) = index {
                self.paths.insert(i, path.clone());
                match std::mem::replace(&mut self.done[i], Err(Failure::default())) {
                    Ok(tweak) => {
                        is_done = tweak != Tweak::default() || is_group;
                        if !is_done {
                            self.report.failed.push(report::Failed {
                                title: title.clone(),
                                why: "it doesn't do anything".into(),
                                source: String::new(),
                            });
                        }
                        if !tweak.notes.is_empty() {
                            self.report.notes.push((title.clone(), tweak.notes.clone()));
                        }
                        self.done[i] = Ok(tweak.clone());
                        part.located = tweak.located;
                        part.held = tweak
                            .held
                            .into_iter()
                            .map(|held| Shown {
                                held,
                                label: None,
                                choices: Vec::new(),
                            })
                            .collect();
                        part.patches = tweak.patches;
                        part.lua = tweak.lua;
                        self.label(entry, &mut part.held);
                    }
                    Err(failure) if self.runs_as_is(i, &failure) => {
                        is_done = true;
                        let text = entry.script.as_deref().unwrap_or_default();
                        part.lua = Some(convert::Lua {
                            on: format!("cheatTable.assemble({i}, {}, memrec)", long(text)),
                            off: format!("cheatTable.disassemble({i}, memrec)"),
                        });
                        let note = format!("it's run as Cheat Engine would, as {}", failure.why);
                        self.report.notes.push((title.clone(), vec![note]));
                        self.done[i] = Err(failure);
                    }
                    Err(failure) => {
                        let source = entry.script.clone().unwrap_or_default();
                        self.report.failed.push(report::Failed {
                            title: title.clone(),
                            why: failure.why.clone(),
                            source,
                        });
                        self.done[i] = Err(failure);
                    }
                }
                // Its key says it's pressed, not switched
                part.is_once = !is_group
                    && listed::only_activates(entry)
                    && part.located.is_empty()
                    && part.held.is_empty()
                    && part.patches.is_empty()
                    && part.lua.as_ref().is_some_and(|x| x.off.trim().is_empty());
                // Nor one that always fails at its end, to untick itself. It's never turned off
                if !is_group && part.located.is_empty() && part.held.is_empty() && part.patches.is_empty() {
                    if let Some(on) = part.lua.as_ref().and_then(|x| listed::without_failing(&x.on)) {
                        part.lua = Some(convert::Lua { on, off: String::new() });
                        part.is_once = true;
                    }
                }
                part.key = self.key(entry, &title, part.is_once);
            }
            let taken = part.located.iter().map(|x| &x.name).chain(part.held.iter().map(|x| &x.held.name));
            let taken = taken.map(|n| n.to_ascii_lowercase()).collect();
            part.parts = self.parts(&entry.children, &path, taken, next);
            if is_done || !part.parts.is_empty() {
                let listed = listed::Listed {
                    path: path.replace('.', "/"),
                    is_once: part.is_once,
                };
                self.tweaks.insert(entry, listed);
                out.push(part);
            }
        }
        out
    }

    /// Shows a tweak's values that records in it are for.
    fn label(&mut self, entry: &Entry, held: &mut [Shown]) {
        for child in &entry.children {
            if child.is_script() {
                continue;
            }
            let address = child.address.as_deref().unwrap_or_default().trim_matches('"');
            if child.offsets.is_empty()
                && let Some(x) = held
                    .iter_mut()
                    .find(|x| x.label.is_none() && x.held.name.eq_ignore_ascii_case(&identifier(address)))
            {
                let unit = x.held.data.size();
                x.held.data.show_as(
                    (child.kind == "Float" && unit == 4) || (child.kind == "Double" && unit == 8),
                    child.signed == Some(true),
                );
                x.label = Some(title(child));
                if x.held.data.is_whole() {
                    x.choices = self.choices(child);
                }
                self.rows.push(x.clone());
            }
            self.label(child, held);
        }
    }

    fn key(&mut self, entry: &Entry, title: &str, is_once: bool) -> Option<String> {
        let key = listed::key_of(entry, is_once);
        for (i, hotkey) in entry.hotkeys.iter().enumerate() {
            if key != Some(i) && !self.lists_records() {
                self.report
                    .records
                    .push(format!("\"{title}\" has a hotkey, {}, which isn't set.", hotkey.action));
            }
        }
        keys::chord(&entry.hotkeys[key?].keys)
    }

    /// Location text for `name`, by the nearest script to `within` that has it.
    fn place_of(&self, name: &str, within: &[usize]) -> Option<String> {
        if name == "$process" {
            return self.main.as_ref().map(|m| format!("\"{m}\""));
        }
        let key = name.to_ascii_lowercase();
        let near = within.iter().rev().copied().find(|i| self.publishes(*i, name));
        let Some(owner) = near.or_else(|| self.owner(name)) else {
            // What's shared isn't its script's any more
            if let Some(shared) = self.shared.get(&key) {
                return self.root_place(shared).or_else(|| Some(format!("{}.{shared}", self.report_root())));
            }
            let there = self.symbols.get(&key).map(|x| grouped(&x.location));
            return there.or_else(|| self.is_made_later(name).then(|| name.into()));
        };
        let ours = identifier(name);
        if let Some(x) = self.located(owner).iter().find(|x| x.name.eq_ignore_ascii_case(&ours)) {
            // A place can go by another one's name
            return Some(grouped(&x.location));
        }
        if let Some(shared) = self.shared.get(&key) {
            return self.root_place(shared).or_else(|| Some(format!("{}.{shared}", self.report_root())));
        }
        let held = self.held(owner).iter().find(|x| x.name.eq_ignore_ascii_case(&ours))?;
        Some(format!("{}.{}", self.paths.get(&owner)?, held.name))
    }

    /// Whether script `i` can only be run by the plugin, from its text.
    fn runs_as_is(&self, i: usize, failure: &Failure) -> bool {
        !self.sources[i].script.has_c && !failure.why.starts_with(BAD_ASM)
    }

    /// Whether `name` is only known once a script that's run as it is registers it.
    fn is_made_later(&self, name: &str) -> bool {
        let makes = |i: &usize| {
            let made = &self.sources[*i].registered;
            made.iter().any(|r| r.eq_ignore_ascii_case(name)) && self.done[*i].as_ref().is_err_and(|f| self.runs_as_is(*i, f))
        };
        self.owner(name).is_none() && !self.symbols.contains_key(&name.to_ascii_lowercase()) && (0..self.sources.len()).any(|i| makes(&i))
    }

    fn root_place(&self, name: &str) -> Option<String> {
        self.root.located.iter().find(|x| x.name == name).map(|x| grouped(&x.location))
    }

    fn report_root(&self) -> String {
        pascal(&self.report.table, "Table")
    }

    /// Adds the rows of `entry` and what's in it.
    fn record(&mut self, entry: &Entry, parent: Option<&str>, depth: u32, within: &mut Vec<usize>, next: &mut usize, out: &mut Vec<Row>) {
        let is_script = entry.is_script();
        if is_script {
            within.push(*next);
            *next += 1;
        }
        let label = title(entry);
        let mut row = None;
        let mut location = None;
        if let Some(address) = entry.address.as_deref().filter(|_| !is_script) {
            let place = records::place(address, &entry.offsets, parent, &mut Seen { importer: self, within });
            match place {
                Ok(place) => {
                    let is_shown = entry.offsets.is_empty() && self.is_labelled(address, within);
                    let is_nowhere = place.location == "0" && entry.offsets.is_empty();
                    if !place.unknown.is_empty() {
                        for name in place.unknown.iter().filter(|n| !self.lua_words.contains(&n.to_ascii_lowercase())) {
                            let used = self.report.undefined.entry(name.clone()).or_default();
                            used.push(label.clone());
                        }
                    }
                    if !is_shown && !is_nowhere && !entry.group_header {
                        let (kind, length, lost) = records::kind(entry);
                        if let Some(lost) = lost {
                            self.report.records.push(format!("\"{label}\" is {lost}, so it shows as a number."));
                        }
                        if !entry.hotkeys.is_empty() && !self.lists_records() {
                            self.report.records.push(format!("\"{label}\" has hotkeys, which aren't set."));
                        }
                        row = Some(Row {
                            is_group: false,
                            label: label.clone(),
                            location: place.location.clone(),
                            kind,
                            length,
                            is_hex: entry.hex,
                            is_big: records::is_big(entry),
                            depth,
                        });
                    }
                    location = Some(place.location);
                }
                Err(why) => self
                    .report
                    .records
                    .push(format!("\"{label}\", at `{address}`, isn't in the list: {why}.")),
            }
        }
        // A group's own address comes first in it
        let at = out.len();
        out.push(Row {
            is_group: true,
            label,
            depth,
            ..Default::default()
        });
        let has_children = !entry.children.is_empty();
        if let Some(mut row) = row {
            row.depth += u32::from(has_children);
            out.push(row);
        }
        for child in &entry.children {
            self.record(child, location.as_deref(), depth + 1, within, next, out);
        }
        if !has_children || out.len() == at + 1 {
            out.remove(at);
        } else if out.len() == at + 2 && !out[at + 1].is_group && out[at + 1].label == out[at].label {
            out.remove(at);
            out[at].depth = depth;
        }
        if is_script {
            within.pop();
        }
    }

    /// Whether a tweak shows the value at `address` itself.
    fn is_labelled(&self, address: &str, within: &[usize]) -> bool {
        let ours = identifier(address.trim_matches('"'));
        within.last().is_some_and(|i| {
            self.held(*i).iter().any(|x| x.name.eq_ignore_ascii_case(&ours))
                && self.rows.iter().any(|r| r.held.name.eq_ignore_ascii_case(&ours))
        })
    }
}

fn title(entry: &Entry) -> String {
    let title = entry.description.trim();
    if title.is_empty() { "Unnamed".into() } else { title.into() }
}

/// A patch's asm with addresses for its names, so it assembles away from the game.
fn placed(patch: &Patch, is_64: bool, names: &[&str]) -> String {
    let base: u64 = if is_64 { 0x1_4000_0000 } else { 0x40_0000 };
    let mut out = Vec::new();
    for line in &patch.lines {
        let mut text = String::new();
        let mut rest = &line[..];
        while let Some(ch) = rest.chars().next() {
            let end = if ch == '"' {
                rest[1..].find('"').map_or(rest.len(), |at| at + 2)
            } else if numbers::is_word(ch) {
                rest.find(|c| !numbers::is_word(c)).unwrap_or(rest.len())
            } else {
                ch.len_utf8()
            };
            let word = &rest[..end];
            let known = names.iter().position(|n| *n == word);
            let is_place = matches!(word, "resume" | "original") || (numbers::is_module(word) && !line.starts_with("db"));
            match known {
                Some(n) => text.push_str(&numbers::hex(base + 0x1000 + n as u64 * 0x100)),
                None if is_place => text.push_str(&numbers::hex(base + 0x1000)),
                None => text.push_str(word),
            }
            rest = &rest[end..];
        }
        out.push(text);
    }
    out.join("\n")
}
