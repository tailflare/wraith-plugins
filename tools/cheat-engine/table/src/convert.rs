//! One Auto Assembler script to a tweak's statics and patches.

use std::collections::{BTreeSet, HashMap};

use crate::data::{Data, is_data};
use crate::numbers::{self, Name, Names, first_word, is_word};
use crate::script::{self, Line, Script, Statement};

/// Somewhere in the game, by name.
#[derive(Debug, Clone, PartialEq)]
pub struct Located {
    pub name: String,

    /// Location text, like `Sig("48 8B ??", FirstMatch)`.
    pub location: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Held {
    pub name: String,
    pub data: Data,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Patch {
    pub at: String,

    /// How many bytes it replaces, or 0 to go by `expect`.
    pub size: usize,
    pub expect: String,
    pub is_bytes: bool,
    pub lines: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Lua {
    pub on: String,
    pub off: String,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Tweak {
    pub located: Vec<Located>,
    pub held: Vec<Held>,
    pub patches: Vec<Patch>,
    pub lua: Option<Lua>,

    /// Other scripts' names it uses, in lower case.
    pub uses: BTreeSet<String>,

    /// Names only the table's Lua can have made.
    pub from_lua: BTreeSet<String>,

    /// What's different from Cheat Engine, or unsure.
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Default)]
pub struct Failure {
    pub why: String,

    /// What other scripts can still use.
    pub located: Vec<Located>,
}

pub struct Env<'a> {
    pub is_64: bool,

    /// The game's exe.
    pub main: Option<&'a str>,

    /// Other scripts' names, from lower case to ours.
    pub others: &'a HashMap<String, String>,

    /// Words in the table's Lua, in lower case, as it can name places while it runs.
    pub lua_words: &'a BTreeSet<String>,

    /// Words in the table's addresses, in lower case.
    pub address_words: &'a BTreeSet<String>,

    /// The instructions in some bytes, from Wraith's `Code.decode`. None if they aren't all code.
    pub decode: &'a dyn Fn(&[u8]) -> Option<Vec<Instruction>>,
}

#[derive(Debug, Clone, Copy)]
pub struct Instruction {
    pub length: usize,

    /// Whether it does the same from anywhere.
    pub is_movable: bool,
}

type Result<T> = std::result::Result<T, String>;

/// Its names for others, as it spells them.
pub fn registered(script: &Script) -> Vec<String> {
    let mut out = Vec::new();
    for line in &script.enable.lines {
        if let Statement::Call { name, args } = &line.statement {
            match name.as_str() {
                "registersymbol" | "registerlabel" => out.extend(script::names(args).map(String::from)),
                "globalalloc" => out.extend(args.first().cloned()),
                _ => {}
            }
        }
    }
    out
}

/// A name Skry takes, that isn't one of its words or a register.
pub fn identifier(name: &str) -> String {
    let mut out: String = name.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
    if out.starts_with(|c: char| c.is_ascii_digit()) || out.is_empty() {
        // A table can have both `2nd` and `_2nd`
        out.insert_str(0, "at_");
    }
    const WORDS: &[&str] = &[
        "namespace",
        "use",
        "const",
        "static",
        "fn",
        "async",
        "struct",
        "enum",
        "union",
        "error",
        "trait",
        "interface",
        "attribute",
        "bitfield",
        "type",
        "public",
        "private",
        "targets",
        "void",
        "bool",
        "string",
        "usize",
        "isize",
        "true",
        "false",
        "null",
        "from",
        "where",
        "in",
        "out",
        "return",
        "opaque",
        "handle",
        "library",
        "extern",
        "event",
        "component",
    ];
    let lower = out.to_ascii_lowercase();
    let is_number = |p: char| lower.strip_prefix(p).is_some_and(|n| n.parse::<u16>().is_ok());
    if WORDS.contains(&out.as_str())
        || matches!(lower.as_str(), "original" | "resume")
        || numbers::is_register(&out)
        || ['u', 'i', 'f'].into_iter().any(is_number)
    {
        out.push('_');
    }
    out
}

#[derive(Debug, Clone, PartialEq)]
enum Item {
    Label(String),
    Code(String),

    /// The bytes that are there, `readmem(at, size)`.
    Bytes(String, usize),

    /// The instruction that's there, `reassemble(at)`.
    Instruction(String),
}

#[derive(Debug)]
struct Site {
    at: String,
    items: Vec<Item>,
}

/// A part of the script's own memory, from one label to the next.
#[derive(Debug, Default)]
struct Segment {
    labels: Vec<String>,
    items: Vec<Item>,

    /// Which `alloc` it's in.
    cave: usize,
    is_data: bool,
}

/// What `[DISABLE]` says was there.
#[derive(Debug, Clone, PartialEq)]
enum Original {
    Unknown,
    Size(usize),
    Bytes(Vec<u8>),
    Code(Vec<String>),
}

struct Converter<'a> {
    env: &'a Env<'a>,
    defines: Vec<(String, String)>,

    /// Its own names, from lower case to ours.
    own: HashMap<String, String>,
    allocs: Vec<(String, usize)>,
    labels: BTreeSet<String>,
    registered: BTreeSet<String>,
    patterns: HashMap<String, String>,
    asserts: Vec<(String, String)>,

    /// Places `[DISABLE]` writes to, in lower case.
    restored: BTreeSet<String>,

    /// Its `define`s for others, as names for places.
    places: Vec<(String, String)>,

    /// Which segments patches have.
    reached: BTreeSet<usize>,
    out: Tweak,
}

/// Names as one place's code sees them.
struct Scope<'a> {
    main: Option<&'a str>,
    others: &'a HashMap<String, String>,
    own: &'a HashMap<String, String>,

    /// Labels that go back to the game.
    back: &'a [String],

    /// Labels right after other places, as addresses.
    away: &'a HashMap<String, String>,
    uses: BTreeSet<String>,
    ambiguous: Vec<String>,
    unknown: Vec<String>,
}

impl Names for Scope<'_> {
    fn find(&mut self, word: &str) -> Name {
        let key = word.to_ascii_lowercase();
        if self.back.contains(&key) {
            return Name::Known("resume".into());
        }
        if let Some(at) = self.away.get(&key) {
            return Name::Known(at.clone());
        }
        if let Some(name) = self.own.get(&key) {
            return Name::Known(name.clone());
        }
        if key == "$process"
            && let Some(main) = self.main
        {
            let plain = main.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.'));
            return Name::Known(if plain { main.into() } else { format!("\"{main}\"") });
        }
        if let Some(name) = self.others.get(&key) {
            self.uses.insert(key);
            return Name::Known(name.clone());
        }
        Name::Unknown
    }

    fn ambiguous(&mut self, word: &str) {
        self.ambiguous.push(word.into());
    }

    fn unknown(&mut self, word: &str) {
        self.unknown.push(word.into());
    }
}

pub fn convert(script: &Script, env: &Env) -> std::result::Result<Tweak, Failure> {
    let mut c = Converter {
        env,
        defines: Vec::new(),
        own: HashMap::new(),
        allocs: Vec::new(),
        labels: BTreeSet::new(),
        registered: BTreeSet::new(),
        patterns: HashMap::new(),
        asserts: Vec::new(),
        places: Vec::new(),
        reached: BTreeSet::new(),
        restored: BTreeSet::new(),
        out: Tweak::default(),
    };
    match c.run(script) {
        Ok(()) => Ok(c.out),
        Err(why) => Err(Failure {
            why,
            located: c.out.located,
        }),
    }
}

/// The names in `text` outside quotes.
pub fn words(text: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut rest = text;
    while let Some(ch) = rest.chars().next() {
        if ch == '"' || ch == '\'' {
            rest = rest[1..].split_once(ch).map_or("", |(_, after)| after);
        } else if is_word(ch) {
            let end = rest.find(|c| !is_word(c)).unwrap_or(rest.len());
            out.push(&rest[..end]);
            rest = &rest[end..];
        } else {
            rest = &rest[ch.len_utf8()..];
        }
    }
    out
}

fn is_plain(name: &str) -> bool {
    !name.is_empty() && !name.starts_with(|c: char| c.is_ascii_digit()) && name.chars().all(|c| c.is_alphanumeric() || c == '_')
}

/// Where a jump or call goes, if it's written as one.
fn jump(text: &str) -> Option<(String, String)> {
    let (word, mut to) = first_word(text);
    let word = word.to_ascii_lowercase();
    if !(word.starts_with('j') || word == "call") {
        return None;
    }
    for size in ["short ", "near ", "far "] {
        if script::starts_with(to, size) {
            to = to[size.len()..].trim();
        }
    }
    Some((word, to.to_ascii_lowercase()))
}

fn leaves(item: Option<&Item>) -> bool {
    let Some(Item::Code(text)) = item else {
        return false;
    };
    let word = first_word(text).0.to_ascii_lowercase();
    matches!(word.as_str(), "jmp" | "jmp1" | "ret" | "retn")
}

fn is_nop(text: &str) -> bool {
    let (word, rest) = first_word(text);
    match word.to_ascii_lowercase().as_str() {
        "nop" => true,
        "db" => rest.split([' ', ',']).all(|b| b.is_empty() || b == "90"),
        _ => false,
    }
}

fn hex_bytes(bytes: &[u8]) -> String {
    let each: Vec<String> = bytes.iter().map(|b| format!("{b:02X}")).collect();
    each.join(" ")
}

impl<'a> Converter<'a> {
    fn run(&mut self, script: &Script) -> Result<()> {
        if script.has_c {
            return Err("it has C code".into());
        }
        self.lua(script)?;
        if script.has_try {
            self.note("what it does in {$except} is left out");
        }
        for line in script.enable.lines.iter().chain(&script.disable.lines) {
            if let Statement::Call { name, args } = &line.statement
                && name == "define"
                && let [name, value] = &args[..]
            {
                self.defines.push((name.to_ascii_lowercase(), value.clone()));
            }
        }
        for line in &script.enable.lines {
            if let Statement::Call { name, args } = &line.statement {
                let args: Vec<String> = args.iter().map(|a| self.defined(a)).collect();
                self.declare(name, &args, line)?;
            }
        }
        for line in &script.disable.lines {
            if let Statement::Place(at) = &line.statement {
                self.restored.insert(self.defined(at).to_ascii_lowercase());
            }
        }
        let (mut sites, mut caves) = self.blocks(&script.enable.lines)?;
        name_anonymous(&mut sites, &mut caves);
        for label in sites.iter().flat_map(|s| &s.items).chain(caves.iter().flatten()) {
            if let Item::Label(name) = label {
                self.own.entry(name.to_ascii_lowercase()).or_insert_with(|| identifier(name));
            }
        }
        let mut segments = segments(&self.allocs, caves);
        self.find_data(&sites, &mut segments);
        self.hold(&sites, &mut segments)?;
        for (name, at) in std::mem::take(&mut self.places) {
            let at = self.defined(&at);
            let location = self.address(&at)?;
            self.out.located.push(Located {
                name: identifier(&name),
                location,
            });
        }
        let restores = self.restores(&script.disable.lines, &sites, &segments)?;
        // Labels at a place's start are names for it, for the others too
        for site in &mut sites {
            while let Some(Item::Label(name)) = site.items.first().cloned() {
                site.items.remove(0);
                if !site.items.is_empty() || self.registered.contains(&name.to_ascii_lowercase()) {
                    let (location, name) = (self.address(&site.at)?, identifier(&name));
                    self.out.located.push(Located { name, location });
                }
            }
        }
        let trailing: Vec<Vec<String>> = sites.iter_mut().map(take_trailing).collect();
        let mut after = Vec::new();
        for (site, labels) in sites.iter().zip(&trailing) {
            let key = self.key(&site.at)?;
            let original = self.original(&key, &restores)?;
            let length = match original {
                Original::Size(n) => Some(n),
                Original::Bytes(b) => Some(b.len()),
                _ => jump_length(&site.items),
            };
            let at = length.and_then(|n| Some(format!("{}{}", self.address(&site.at).ok()?, numbers::signed(n as i64))));
            after.push(at.filter(|_| !labels.is_empty()));
        }
        for (i, site) in sites.iter().enumerate() {
            let others = trailing
                .iter()
                .zip(&after)
                .flat_map(|(labels, at)| labels.iter().filter_map(|l| Some((l.clone(), at.clone()?))));
            let away: HashMap<String, String> = others.filter(|(l, _)| !trailing[i].contains(l)).collect();
            self.site(site, &sites, &trailing[i], &away, &segments, &restores)?;
        }
        for (i, s) in segments.iter().enumerate() {
            if !s.is_data
                && !s.items.is_empty()
                && !self.reached.contains(&i)
                && let Some(label) = s.labels.iter().find(|l| self.is_read(l, &sites, &segments))
            {
                return Err(format!("{label} is filled in as it runs"));
            }
        }
        if self.out.patches.is_empty()
            && self.out.held.is_empty()
            && self.out.located.is_empty()
            && self.out.lua.is_none()
            && script.has_asm()
        {
            return Err("nothing it does is known".into());
        }
        Ok(())
    }

    fn note(&mut self, text: impl Into<String>) {
        let text = text.into();
        if !self.out.notes.contains(&text) {
            self.out.notes.push(text);
        }
    }

    fn lua(&mut self, script: &Script) -> Result<()> {
        let on = without_syntax_check(&script.enable.lua);
        let off = without_syntax_check(&script.disable.lua);
        if on.trim().is_empty() && off.trim().is_empty() {
            return Ok(());
        }
        let returns = |text: &str| {
            text.lines().any(|l| {
                l.trim_start()
                    .strip_prefix("return ")
                    .is_some_and(|v| !v.trim_start().starts_with("nil") && l.starts_with("return"))
            })
        };
        if returns(&on) || returns(&off) {
            return Err("its Lua returns asm to assemble".into());
        }
        self.out.lua = Some(Lua { on, off });
        Ok(())
    }

    /// `text` with the script's `define`s in place.
    fn defined(&self, text: &str) -> String {
        let mut text = text.to_string();
        // One can use another, but not itself
        for round in 0..4 {
            let mut out = String::new();
            let mut rest = &text[..];
            let mut changed = false;
            while let Some(ch) = rest.chars().next() {
                let end = if ch == '"' || ch == '\'' {
                    rest[1..].find(ch).map_or(rest.len(), |at| at + 2)
                } else if is_word(ch) {
                    rest.find(|c| !is_word(c)).unwrap_or(rest.len())
                } else {
                    ch.len_utf8()
                };
                let word = &rest[..end];
                let is_byte = round > 0 && numbers::is_hex(word);
                let found = self.defines.iter().find(|(name, _)| !is_byte && name.eq_ignore_ascii_case(word));
                changed |= found.is_some();
                out.push_str(found.map_or(word, |(_, value)| value));
                rest = &rest[end..];
            }
            text = out;
            if !changed {
                break;
            }
        }
        text
    }

    fn declare(&mut self, call: &str, args: &[String], line: &Line) -> Result<()> {
        let wrong = || format!("line {}'s {call} isn't understood", line.number);
        match call {
            "aobscan" | "aobscanmodule" | "aobscanregion" | "aobscanex" => {
                let [name, middle @ .., bytes] = args else {
                    return Err(wrong());
                };
                // As it's written first, since a `define` can be called `8b`
                let written = match &line.statement {
                    Statement::Call { args, .. } => args.last().and_then(|b| numbers::pattern(b)),
                    _ => None,
                };
                let pattern = written.or_else(|| numbers::pattern(bytes)).ok_or_else(wrong)?;
                let module = middle.first().map(|m| m.trim_matches('"'));
                let location = match module.filter(|m| call == "aobscanmodule" && m.to_ascii_lowercase().ends_with(".dll")) {
                    Some(m) => format!("Sig(\"{pattern}\", FirstMatch, Module(\"{m}\"))"),
                    None => format!("Sig(\"{pattern}\", FirstMatch)"),
                };
                if call != "aobscanmodule" {
                    self.note(format!("{call} only looks in the game's exe for {name}"));
                }
                let ours = identifier(name);
                if let Some(x) = self.out.located.iter().find(|x| x.name == ours) {
                    if x.location == location {
                        return Ok(());
                    }
                    return Err(format!("it scans for {name} twice"));
                }
                self.own.insert(name.to_ascii_lowercase(), ours.clone());
                self.patterns.insert(name.to_ascii_lowercase(), pattern);
                self.out.located.push(Located { name: ours, location });
            }
            "alloc" | "globalalloc" | "sharedalloc" | "kalloc" => {
                let name = args.first().ok_or_else(wrong)?;
                let size = args.get(1).map_or(Some(0x1000), |s| numbers::parse(s)).ok_or_else(wrong)?;
                self.allocs.push((name.clone(), size.max(0) as usize));
                self.own.insert(name.to_ascii_lowercase(), identifier(name));
            }
            "label" | "registerlabel" => {
                for name in script::names(args) {
                    self.labels.insert(name.to_ascii_lowercase());
                    self.own.insert(name.to_ascii_lowercase(), identifier(name));
                    if call == "registerlabel" {
                        self.registered.insert(name.to_ascii_lowercase());
                    }
                }
            }
            "registersymbol" => {
                // As it's written, since a `define` can be one
                let Statement::Call { args, .. } = &line.statement else {
                    return Err(wrong());
                };
                for name in script::names(args) {
                    let key = name.to_ascii_lowercase();
                    if let Some(at) = self.defines.iter().find(|(n, _)| *n == key).map(|(_, value)| value.clone()) {
                        self.places.push((name.into(), at));
                    }
                    self.registered.insert(key);
                }
            }
            "assert" => {
                let [at, bytes] = args else {
                    return Err(wrong());
                };
                self.asserts.push((at.clone(), numbers::pattern(bytes).ok_or_else(wrong)?));
            }
            "define" => {
                // The name would be its value by now
                let Statement::Call { args, .. } = &line.statement else {
                    return Err(wrong());
                };
                if args.len() != 2 {
                    return Err(wrong());
                }
            }
            "readmem" | "reassemble" | "dealloc" | "unregistersymbol" | "fullaccess" => {}
            "createthread" | "createthreadandwait" => return Err("it runs its code on a thread of its own".into()),
            "luacall" => return Err("it calls Lua with luacall".into()),
            _ => return Err(format!("it uses {call}, which there's nothing like here")),
        }
        Ok(())
    }

    /// Its code by where it goes: places in the game, and each `alloc`'s.
    fn blocks(&mut self, lines: &[Line]) -> Result<(Vec<Site>, Vec<Vec<Item>>)> {
        let mut sites: Vec<Site> = Vec::new();
        let mut caves: Vec<Vec<Item>> = vec![Vec::new(); self.allocs.len()];
        // What's before any place goes in the first alloc
        let mut cave = (!self.allocs.is_empty()).then_some(0);
        let code: Vec<String> = lines
            .iter()
            .filter_map(|l| match &l.statement {
                Statement::Code(text) => Some(self.defined(text).to_ascii_lowercase()),
                _ => None,
            })
            .collect();
        let is_used = |name: &str| code.iter().any(|c| words(c).contains(&name));
        for line in lines {
            let item = match &line.statement {
                Statement::Place(at) => {
                    let at = self.defined(at);
                    let key = at.to_ascii_lowercase();
                    if let Some(i) = self.allocs.iter().position(|(name, _)| name.eq_ignore_ascii_case(&at)) {
                        if !caves[i].is_empty() {
                            return Err(format!("line {} puts more in {at}", line.number));
                        }
                        cave = Some(i);
                        continue;
                    }
                    let others = self.env.others.contains_key(&key);
                    let is_label = at == "@@"
                        || self.labels.contains(&key)
                        || (is_plain(&at) && !self.own.contains_key(&key) && !self.restored.contains(&key) && is_used(&key))
                        || (is_plain(&at)
                            && !self.own.contains_key(&key)
                            && !others
                            && !numbers::is_hex(&at)
                            && !self.restored.contains(&key));
                    if !is_label {
                        cave = None;
                        sites.push(Site { at, items: Vec::new() });
                        continue;
                    }
                    // Its own memory, though it never says so, as with some tables' own commands
                    if cave.is_none() && sites.is_empty() {
                        self.own.insert(key, identifier(&at));
                        self.allocs.push((at, 0x1000));
                        caves.push(Vec::new());
                        cave = Some(caves.len() - 1);
                        continue;
                    }
                    Item::Label(at)
                }
                Statement::Code(text) => {
                    let text = self.defined(text);
                    if first_word(&text).0.eq_ignore_ascii_case("align") {
                        continue;
                    }
                    Item::Code(text)
                }
                Statement::Call { name, args } if name == "readmem" => {
                    let size = args.get(1).and_then(|s| numbers::parse(&self.defined(s)));
                    let size = size
                        .filter(|s| (1..=0x1000).contains(s))
                        .ok_or(format!("line {}'s readmem isn't understood", line.number))?;
                    Item::Bytes(self.defined(&args[0]), size as usize)
                }
                Statement::Call { name, args } if name == "reassemble" && !args.is_empty() => Item::Instruction(self.defined(&args[0])),
                Statement::Call { .. } => continue,
            };
            match (cave, sites.last_mut()) {
                (Some(i), _) => caves[i].push(item),
                (None, Some(site)) => site.items.push(item),
                (None, None) if matches!(&item, Item::Code(text) if is_nop(text)) => {}
                (None, None) => return Err(format!("line {} doesn't say where it goes", line.number)),
            }
        }
        Ok((sites, caves))
    }

    /// Marks the segments that hold data rather than run.
    fn find_data(&self, sites: &[Site], segments: &mut [Segment]) {
        let mut targets = BTreeSet::new();
        let mut used = BTreeSet::new();
        for item in sites.iter().flat_map(|s| &s.items).chain(segments.iter().flat_map(|s| &s.items)) {
            if let Item::Code(text) = item {
                used.extend(words(text).into_iter().map(str::to_ascii_lowercase));
                targets.extend(jump(text).map(|(_, to)| to));
            }
        }
        for i in 0..segments.len() {
            let s = &segments[i];
            let is_target = s.labels.iter().any(|l| targets.contains(&l.to_ascii_lowercase()));
            let ran_into = i > 0
                && segments[i - 1].cave == s.cave
                && !segments[i - 1].is_data
                && !segments[i - 1].items.is_empty()
                && !leaves(segments[i - 1].items.last());
            let is_last = segments.get(i + 1).is_none_or(|n| n.cave != s.cave);
            let named = s
                .labels
                .iter()
                .map(|l| l.to_ascii_lowercase())
                .any(|l| used.contains(&l) || self.registered.contains(&l));
            segments[i].is_data = !is_target
                && if s.items.is_empty() {
                    is_last && named && !ran_into
                } else {
                    s.items.iter().all(|x| matches!(x, Item::Code(text) if is_data(text))) && !ran_into
                };
        }
    }

    /// Makes statics of the script's data.
    fn hold(&mut self, sites: &[Site], segments: &mut [Segment]) -> Result<()> {
        let code: Vec<String> = sites
            .iter()
            .flat_map(|s| &s.items)
            .chain(segments.iter().filter(|s| !s.is_data).flat_map(|s| &s.items))
            .filter_map(|x| match x {
                Item::Code(text) => Some(text.to_ascii_lowercase()),
                _ => None,
            })
            .collect();
        for i in 0..segments.len() {
            let s = &segments[i];
            // Its registered name, not the memory's
            let is_registered = |l: &&String| self.registered.contains(&l.to_ascii_lowercase());
            let first = s.labels.iter().find(is_registered).unwrap_or(&s.labels[0]).clone();
            let is_last = segments.get(i + 1).is_none_or(|n| n.cave != s.cave);
            let room = self.allocs[s.cave].1;
            if !s.is_data {
                continue;
            }
            let mut data = Data::default();
            for item in &s.items {
                if let Item::Code(text) = item {
                    for line in self.ours(text, &[], &HashMap::new())? {
                        data.add(&line)?;
                    }
                }
            }
            if s.items.is_empty() {
                data = Data::zeros(if s.labels.len() == 1 && [1, 2, 4].contains(&room) {
                    room
                } else {
                    8
                });
            }
            let name = self.own[&first.to_ascii_lowercase()].clone();
            for label in s.labels.clone() {
                self.own.insert(label.to_ascii_lowercase(), name.clone());
            }
            let past = s.labels.iter().filter_map(|l| reach(&code, &l.to_ascii_lowercase())).max();
            if let Some(past) = past.filter(|p| *p > data.size()) {
                if !is_last {
                    return Err(format!("it reads past {first}, into what's after it"));
                }
                data.grow(past.max(if room <= 0x1000 { room } else { 0 }));
            }
            self.out.held.push(Held { name, data });
        }
        // Space it only uses by name
        for (i, (name, size)) in self.allocs.clone().into_iter().enumerate() {
            let key = name.to_ascii_lowercase();
            let used = self.registered.contains(&key) || code.iter().any(|c| words(c).contains(&key.as_str()));
            if used && !segments.iter().any(|s| s.cave == i) {
                let name = self.own[&key].clone();
                self.out.held.push(Held {
                    name,
                    data: Data::zeros(size.max(1)),
                });
            }
        }
        Ok(())
    }

    fn scoped<T>(&mut self, back: &[String], away: &HashMap<String, String>, run: impl FnOnce(&mut Scope) -> Result<T>) -> Result<T> {
        let mut scope = Scope {
            main: self.env.main,
            others: self.env.others,
            own: &self.own,
            back,
            away,
            uses: BTreeSet::new(),
            ambiguous: Vec::new(),
            unknown: Vec::new(),
        };
        let result = run(&mut scope);
        let Scope {
            uses, ambiguous, unknown, ..
        } = scope;
        self.out.uses.extend(uses);
        for word in ambiguous {
            self.note(format!("`{word}` is read as a number"));
        }
        for word in unknown {
            if !self.env.lua_words.contains(&word.to_ascii_lowercase()) {
                return Err(format!("nothing in the table defines {word}"));
            }
            self.note(format!("{word} has to be made by the table's Lua first"));
            self.out.from_lua.insert(word);
        }
        result
    }

    fn ours(&mut self, text: &str, back: &[String], away: &HashMap<String, String>) -> Result<Vec<String>> {
        let is_64 = self.env.is_64;
        self.scoped(back, away, |s| numbers::statement(text, is_64, s))
    }

    fn address(&mut self, text: &str) -> Result<String> {
        self.scoped(&[], &HashMap::new(), |s| numbers::address(text, s))
    }

    /// Where `text` is, from a name, so two ways to write it are the same.
    fn key(&mut self, text: &str) -> Result<(String, i64)> {
        let text = self.address(text)?.to_ascii_lowercase().replace(['"', ' '], "");
        let mut offset = 0i64;
        let mut base = String::new();
        let mut start = 0;
        let mut depth = 0;
        for (i, ch) in text.char_indices().chain([(text.len(), '+')]) {
            match ch {
                '[' => depth += 1,
                ']' => depth -= 1,
                '+' | '-' if depth == 0 && i > start => {
                    let term = &text[start..i];
                    let digits = term.trim_start_matches(['+', '-']);
                    let n = match digits.strip_prefix("0x") {
                        Some(hex) => i64::from_str_radix(hex, 16).ok(),
                        None => digits.parse().ok(),
                    };
                    match n {
                        Some(n) if term.starts_with('-') => offset -= n,
                        Some(n) => offset += n,
                        None => base.push_str(term),
                    }
                    start = i;
                }
                _ => {}
            }
        }
        Ok((base, offset))
    }

    /// What `[DISABLE]` puts back, by place.
    fn restores(&mut self, lines: &[Line], sites: &[Site], segments: &[Segment]) -> Result<HashMap<(String, i64), Vec<Item>>> {
        let mut out: HashMap<(String, i64), Vec<Item>> = HashMap::new();
        let mut current: Option<(String, i64)> = None;
        let mut keys = Vec::new();
        for site in sites {
            keys.push(self.key(&site.at)?);
            for item in &site.items {
                let Item::Label(name) = item else { break };
                keys.push((identifier(name).to_ascii_lowercase(), 0));
            }
        }
        let is_mine = |base: &str| {
            segments
                .iter()
                .flat_map(|s| &s.labels)
                .any(|l| identifier(l).eq_ignore_ascii_case(base))
        };
        for line in lines {
            let item = match &line.statement {
                Statement::Place(at) => {
                    let at = self.defined(at);
                    let mut key = self.key(&at)?;
                    // Written by the name of a label at the place
                    if let Some(i) = sites.iter().position(|s| {
                        matches!(s.items.first(), Some(Item::Label(l)) if identifier(l).eq_ignore_ascii_case(&key.0)) && key.1 == 0
                    }) {
                        key = self.key(&sites[i].at)?;
                    }
                    let is_held = self.out.held.iter().any(|h| h.name.eq_ignore_ascii_case(&key.0));
                    if !keys.contains(&key) && !is_mine(&key.0) && !is_held {
                        // Going back to a label after its own code changes nothing
                        let near = keys.iter().any(|k| k.0 == key.0 && !key.0.is_empty());
                        if !near {
                            return Err(format!("turning it off writes to {at}, which turning it on doesn't"));
                        }
                        self.note(format!("turning it off also writes to {at}, which isn't done"));
                    }
                    current = Some(key);
                    continue;
                }
                Statement::Code(text) => Item::Code(self.defined(text)),
                Statement::Call { name, args } => match name.as_str() {
                    "readmem" => {
                        let size = args.get(1).and_then(|s| numbers::parse(&self.defined(s))).unwrap_or(0);
                        Item::Bytes(args[0].clone(), size.max(0) as usize)
                    }
                    "reassemble" => Item::Instruction(args.first().cloned().unwrap_or_default()),
                    "createthread" | "createthreadandwait" | "luacall" => return Err(format!("turning it off uses {name}")),
                    _ => continue,
                },
            };
            if let Some(key) = &current {
                out.entry(key.clone()).or_default().push(item);
            }
        }
        Ok(out)
    }

    fn original(&mut self, key: &(String, i64), restores: &HashMap<(String, i64), Vec<Item>>) -> Result<Original> {
        let items = restores.get(key).cloned().unwrap_or_default();
        if let [Item::Bytes(_, size)] = &items[..] {
            return Ok(Original::Size(*size));
        }
        let code: Vec<&String> = items
            .iter()
            .filter_map(|x| match x {
                Item::Code(text) => Some(text),
                _ => None,
            })
            .collect();
        if !items.is_empty() && code.len() == items.len() {
            if code.iter().all(|t| is_data(t) || is_nop(t)) {
                if let Some(bytes) = self.plain_bytes(&code)? {
                    return Ok(Original::Bytes(bytes));
                }
            } else if !code.iter().any(|t| is_data(t)) {
                let mut lines = Vec::new();
                for text in code {
                    lines.extend(self.ours(text, &[], &HashMap::new())?);
                }
                return Ok(Original::Code(lines));
            }
        }
        for (at, pattern) in self.asserts.clone() {
            if self.key(&at)? == *key {
                let bytes: Option<Vec<u8>> = pattern.split(' ').map(|b| u8::from_str_radix(b, 16).ok()).collect();
                if let Some(bytes) = bytes {
                    return Ok(Original::Bytes(bytes));
                }
            }
        }
        Ok(Original::Unknown)
    }

    /// The bytes of data and nops, or none if there's a name in them.
    fn plain_bytes(&mut self, code: &[&String]) -> Result<Option<Vec<u8>>> {
        let mut data = Data::default();
        for text in code {
            for line in self.ours(text, &[], &HashMap::new())? {
                let line = if line.eq_ignore_ascii_case("nop") { "db 0x90".into() } else { line };
                if data.add(&line).is_err() {
                    return Ok(None);
                }
            }
        }
        Ok(Some(data.bytes()))
    }

    fn site(
        &mut self,
        site: &Site,
        sites: &[Site],
        back: &[String],
        away: &HashMap<String, String>,
        segments: &[Segment],
        restores: &HashMap<(String, i64), Vec<Item>>,
    ) -> Result<()> {
        if site.items.is_empty() {
            return Ok(());
        }
        let at = self.address(&site.at)?;
        let key = self.key(&site.at)?;
        let original = self.original(&key, restores)?;
        let mut patch = Patch { at, ..Default::default() };

        let code: Option<Vec<&String>> = site
            .items
            .iter()
            .map(|x| match x {
                Item::Code(text) if is_data(text) || is_nop(text) => Some(text),
                _ => None,
            })
            .collect();
        if let Some(code) = code
            && let Some(bytes) = self.plain_bytes(&code)?
        {
            patch.is_bytes = true;
            match &original {
                Original::Bytes(was) if *was == bytes => self.note("it turns off to what it turns on to, so what's there isn't checked"),
                Original::Bytes(was) => patch.expect = hex_bytes(was),
                Original::Code(was) => patch.expect = was.join("\n"),
                _ => {}
            }
            patch.lines = vec![hex_bytes(&bytes)];
            self.out.patches.push(patch);
            return Ok(());
        }

        // `jmp newmem` and nops are only how Cheat Engine gets there
        let entry = match &site.items[..] {
            [Item::Code(text), rest @ ..] if rest.iter().all(|x| matches!(x, Item::Code(t) if is_nop(t))) => {
                let to = jump(text).filter(|(word, _)| word.starts_with("jmp")).map(|(_, to)| to);
                to.and_then(|to| {
                    segments
                        .iter()
                        .position(|s| !s.is_data && s.labels.iter().any(|l| l.eq_ignore_ascii_case(&to)))
                })
            }
            _ => None,
        };
        let length = match &original {
            Original::Size(n) => Some(*n),
            Original::Bytes(b) => Some(b.len()),
            _ if entry.is_some() => jump_length(&site.items),
            _ => None,
        };
        let copy = self.copy_of(&key, &original);
        let count = match &original {
            Original::Bytes(b) => (self.env.decode)(b).map(|x| x.len()),
            Original::Code(lines) => Some(lines.len()),
            _ => copy.as_ref().map(|c| c.lines.len()),
        };
        let mut lines = Vec::new();
        let mut parts: Vec<usize> = Vec::new();
        let mut body = Body {
            key: &key,
            length,
            copy,
            count,
            back,
            away,
        };
        if entry.is_none() {
            self.emit(&site.items, &mut body, &mut lines)?;
            lines.push("jmp resume".into());
        }
        // Everything it reaches, the entry's run first and the rest in order
        let mut reached = BTreeSet::new();
        let mut queue: Vec<usize> = entry.into_iter().collect();
        let refer = |items: &[Item], queue: &mut Vec<usize>| {
            for item in items {
                let Item::Code(text) = item else { continue };
                for word in words(text) {
                    let found = segments
                        .iter()
                        .position(|s| !s.is_data && s.labels.iter().any(|l| l.eq_ignore_ascii_case(word)));
                    queue.extend(found);
                }
            }
        };
        if entry.is_none() {
            refer(&site.items, &mut queue);
        }
        let falls = |i: usize| {
            (segments.get(i + 1).is_some_and(|n| n.cave == segments[i].cave) && !leaves(segments[i].items.last())).then_some(i + 1)
        };
        while let Some(i) = queue.pop() {
            if reached.insert(i) {
                refer(&segments[i].items, &mut queue);
                queue.extend(falls(i).filter(|n| !segments[*n].is_data));
            }
        }
        let mut next = entry;
        while let Some(i) = next.filter(|i| reached.contains(i) && !parts.contains(i)) {
            parts.push(i);
            next = falls(i);
        }
        parts.extend(reached.iter().filter(|i| !parts.contains(i)).copied().collect::<Vec<_>>());
        for (n, i) in parts.iter().enumerate() {
            let s = &segments[*i];
            self.reached.insert(*i);
            if let Some(label) = s.labels.iter().find(|l| self.is_read(l, sites, segments)) {
                return Err(format!("{label} is code that's used as data"));
            }
            for label in &s.labels {
                // Only those something names
                let named = parts.iter().map(|p| &segments[*p].items).chain([&site.items]).flatten();
                let is_named = named
                    .into_iter()
                    .any(|x| matches!(x, Item::Code(t) if words(t).iter().any(|w| w.eq_ignore_ascii_case(label))));
                let is_entry = Some(*i) == entry && n == 0;
                if is_named
                    && !(is_entry
                        && matches!(&site.items[0], Item::Code(t) if words(t).iter().any(|w| w.eq_ignore_ascii_case(label)))
                        && !segments_name(segments, &parts, label))
                {
                    lines.push(format!("{}:", self.own[&label.to_ascii_lowercase()]));
                }
            }
            self.emit(&s.items, &mut body, &mut lines)?;
            if let Some(after) = falls(*i)
                && parts.get(n + 1) != Some(&after)
            {
                if segments[after].is_data {
                    return Err(format!("its code runs into its data, {}", segments[after].labels[0]));
                }
                let label = &segments[after].labels[0];
                lines.push(format!("jmp {}", self.own[&label.to_ascii_lowercase()]));
                let labelled = format!("{}:", self.own[&label.to_ascii_lowercase()]);
                if !lines.contains(&labelled) {
                    return Err(format!("{label} is run into from two places"));
                }
            }
        }
        while lines.last().is_some_and(|l| l == "jmp resume") {
            lines.pop();
        }
        if lines.is_empty() {
            lines.push("nop".into());
        }
        match &original {
            Original::Code(was) if *was == lines => self.note("it turns off to what it turns on to, so what's there isn't checked"),
            Original::Code(was) => patch.expect = was.join("\n"),
            Original::Bytes(was) => patch.expect = hex_bytes(was),
            Original::Size(n) => patch.size = *n,
            Original::Unknown if entry.is_some() && !back.is_empty() => patch.size = length.unwrap_or(0),
            Original::Unknown => self.note(format!("it doesn't say what was at {}", patch.at)),
        }
        patch.lines = lines;
        self.out.patches.push(patch);
        Ok(())
    }

    /// Whether the script's own code or the table uses what's at `label`, a name in its code.
    fn is_read(&self, label: &str, sites: &[Site], segments: &[Segment]) -> bool {
        let key = label.to_ascii_lowercase();
        let by_table = self.env.lua_words.contains(&key) || self.env.address_words.contains(&key);
        self.registered.contains(&key) && by_table
            || sites
                .iter()
                .map(|s| &s.items)
                .chain(segments.iter().map(|s| &s.items))
                .any(|items| touches(items, label))
    }

    /// The code that was at a place, as lines that do the same from elsewhere.
    fn copy_of(&self, key: &(String, i64), original: &Original) -> Option<Copy> {
        match original {
            Original::Code(lines) => Some(Copy {
                size: None,
                lines: lines.clone(),
            }),
            Original::Bytes(bytes) => self.copied(bytes),
            Original::Size(n) => self.copied(self.scanned(key)?.get(..*n)?),
            Original::Unknown => None,
        }
    }

    /// The bytes at a place that a scan's pattern has, up to the first it doesn't know.
    fn scanned(&self, key: &(String, i64)) -> Option<Vec<u8>> {
        let (_, pattern) = self
            .patterns
            .iter()
            .find(|(name, _)| self.own[*name].eq_ignore_ascii_case(&key.0))?;
        let from = usize::try_from(key.1).ok()?;
        Some(
            pattern
                .split(' ')
                .skip(from)
                .map_while(|b| u8::from_str_radix(b, 16).ok())
                .collect(),
        )
    }

    /// The first instruction in `bytes`, which can end in the middle of one.
    fn first(&self, bytes: &[u8]) -> Option<Copy> {
        (1..=bytes.len().min(15)).find_map(|n| self.copied(&bytes[..n]).filter(|c| c.lines.len() == 1))
    }

    /// A line for each instruction. None if one depends on where it is.
    fn copied(&self, bytes: &[u8]) -> Option<Copy> {
        let mut lines = Vec::new();
        let mut at = 0;
        for x in (self.env.decode)(bytes)? {
            let each: Vec<String> = bytes.get(at..at + x.length)?.iter().map(|b| numbers::hex(*b as u64)).collect();
            lines.push(format!("db {}", each.join(", ")));
            at += x.length;
            if !x.is_movable {
                return None;
            }
        }
        (at == bytes.len()).then_some(Copy { size: Some(at), lines })
    }

    fn emit(&mut self, items: &[Item], body: &mut Body, lines: &mut Vec<String>) -> Result<()> {
        let mut i = 0;
        while i < items.len() {
            let goes_back = |c: &mut Self, item: Option<&Item>| -> Result<bool> {
                let Some(Item::Code(text)) = item else {
                    return Ok(item.is_none());
                };
                let Some((word, to)) = jump(text) else {
                    return Ok(false);
                };
                if word != "jmp" {
                    return Ok(false);
                }
                if body.back.contains(&to) {
                    return Ok(true);
                }
                let Some(length) = body.length else {
                    return Ok(false);
                };
                // Not one that's a register or unknown, which `key` has no answer for
                Ok(to.contains('+') && !to.contains('[') && c.key(&to)? == (body.key.0.clone(), body.key.1 + length as i64))
            };
            match &items[i] {
                Item::Label(name) => lines.push(format!("{}:", self.own[&name.to_ascii_lowercase()])),
                Item::Code(text) => {
                    if goes_back(self, Some(&items[i]))? {
                        lines.push("jmp resume".into());
                    } else {
                        lines.extend(self.ours(text, body.back, body.away)?);
                    }
                }
                copied @ (Item::Bytes(at, _) | Item::Instruction(at)) => {
                    let at = at.clone();
                    let key = self.key(&at)?;
                    if key != *body.key {
                        let lines_there = match copied {
                            Item::Bytes(_, size) => self.scanned(&key).and_then(|b| self.copied(b.get(..*size)?)),
                            _ => self.scanned(&key).and_then(|b| self.first(&b)),
                        };
                        lines.extend(lines_there.ok_or(format!("it copies the code at {at}"))?.lines);
                        i += 1;
                        continue;
                    }
                    let is_all = match copied {
                        Item::Bytes(_, size) => body.length.is_none_or(|n| n == *size),
                        _ => body.count.is_none_or(|n| n == 1),
                    };
                    if is_all && i + 1 < items.len() && goes_back(self, items.get(i + 1))? {
                        lines.push("jmp original".into());
                        i += 2;
                        continue;
                    }
                    let copy = body.copy.as_ref().filter(|c| match copied {
                        Item::Bytes(_, size) => c.size.is_none_or(|n| n == *size),
                        _ => c.lines.len() == 1,
                    });
                    match copy {
                        Some(copy) => lines.extend(copy.lines.clone()),
                        None => return Err(format!("it copies the code at {at} into the middle of its own")),
                    }
                }
            }
            i += 1;
        }
        Ok(())
    }
}

struct Body<'a> {
    key: &'a (String, i64),

    /// How many bytes are replaced, if it's known.
    length: Option<usize>,
    copy: Option<Copy>,

    /// How many instructions are replaced, if it's known.
    count: Option<usize>,
    back: &'a [String],
    away: &'a HashMap<String, String>,
}

struct Copy {
    size: Option<usize>,
    lines: Vec<String>,
}

/// Whether the code of `parts` names `label`.
fn segments_name(segments: &[Segment], parts: &[usize], label: &str) -> bool {
    parts
        .iter()
        .flat_map(|p| &segments[*p].items)
        .any(|x| matches!(x, Item::Code(t) if words(t).iter().any(|w| w.eq_ignore_ascii_case(label))))
}

/// How many bytes `jmp newmem` and the nops after it are, if that's all there is.
fn jump_length(items: &[Item]) -> Option<usize> {
    let [Item::Code(first), rest @ ..] = items else {
        return None;
    };
    jump(first).filter(|(word, _)| word.starts_with("jmp"))?;
    let mut length = 5;
    for item in rest {
        let Item::Code(text) = item else { return None };
        let (word, count) = first_word(text);
        length += match word.to_ascii_lowercase().as_str() {
            "nop" => usize::try_from(numbers::parse(count).unwrap_or(1)).ok()?,
            "db" if is_nop(text) => count.split([' ', ',']).filter(|b| !b.is_empty()).count(),
            _ => return None,
        };
    }
    Some(length)
}

fn take_trailing(site: &mut Site) -> Vec<String> {
    let mut out = Vec::new();
    while let Some(Item::Label(name)) = site.items.last() {
        out.push(name.to_ascii_lowercase());
        site.items.pop();
    }
    out
}

fn segments(allocs: &[(String, usize)], caves: Vec<Vec<Item>>) -> Vec<Segment> {
    let mut out: Vec<Segment> = Vec::new();
    for (cave, items) in caves.into_iter().enumerate() {
        if items.is_empty() {
            continue;
        }
        out.push(Segment {
            labels: vec![allocs[cave].0.clone()],
            cave,
            ..Default::default()
        });
        for item in items {
            let last = out.last_mut().unwrap();
            match item {
                Item::Label(name) if last.items.is_empty() => last.labels.push(name),
                Item::Label(name) => out.push(Segment {
                    labels: vec![name],
                    cave,
                    ..Default::default()
                }),
                item => last.items.push(item),
            }
        }
    }
    // Data after the last jump is never run or named, like who made it
    for s in &mut out {
        let code = |x: &Item| !matches!(x, Item::Code(text) if is_data(text));
        if let Some(last) = s.items.iter().rposition(code).filter(|i| leaves(s.items.get(*i))) {
            s.items.truncate(last + 1);
        }
    }
    out
}

/// Whether `items` read or write memory at `label`.
fn touches(items: &[Item], label: &str) -> bool {
    items.iter().any(|x| {
        matches!(x, Item::Code(text) if text.split_once('[').is_some_and(|(_, at)| words(at).iter().any(|w| w.eq_ignore_ascii_case(label))))
    })
}

/// Gives each `@@:` a name, for the `@f` and `@b` that mean the next and the last.
fn name_anonymous(sites: &mut [Site], caves: &mut [Vec<Item>]) {
    let mut count = 0;
    for items in sites.iter_mut().map(|s| &mut s.items).chain(caves) {
        for item in items {
            match item {
                Item::Label(name) if name == "@@" => {
                    count += 1;
                    *name = format!("anon{count}");
                }
                Item::Code(text) => {
                    if let Some((_, to)) = jump(text).filter(|(_, to)| to == "@f" || to == "@b") {
                        let n = if to == "@f" { count + 1 } else { count };
                        let at = text.to_ascii_lowercase().rfind(&to).unwrap();
                        text.replace_range(at.., &format!("anon{n}"));
                    }
                }
                _ => {}
            }
        }
    }
}

/// How many bytes from `name` the code uses, if it says.
fn reach(code: &[String], name: &str) -> Option<usize> {
    let mut most = None;
    for text in code {
        let mut from = 0;
        while let Some(at) = text[from..].find(name).map(|a| a + from) {
            from = at + name.len();
            if text[..at].ends_with(is_word) || !text[from..].starts_with('+') {
                continue;
            }
            let rest = &text[from + 1..];
            let end = rest.find(|c| !is_word(c)).unwrap_or(rest.len());
            if let Some(n) = numbers::parse(&rest[..end]).filter(|_| !numbers::is_register(&rest[..end])) {
                most = most.max(Some(n.max(0) as usize + 4));
            }
        }
    }
    most
}

fn without_syntax_check(lua: &str) -> String {
    let is_check = |line: &&str| {
        let line: String = line.chars().filter(|c| !matches!(c, ' ' | '\t' | '(' | ')' | ';')).collect();
        !line.eq_ignore_ascii_case("ifsyntaxcheckthenreturnend")
    };
    let lines: Vec<&str> = lua.lines().filter(is_check).collect();
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Stands in for `Code.decode`, with a few instructions.
    fn decode(bytes: &[u8]) -> Option<Vec<Instruction>> {
        let mut out = Vec::new();
        let mut at = 0;
        while at < bytes.len() {
            let (length, is_movable) = match bytes[at] {
                0x89 => (6, true),
                0x90 => (1, true),
                0xE8 => (5, false),
                _ => return None,
            };
            out.push(Instruction { length, is_movable });
            at += length;
        }
        Some(out)
    }

    fn converted(cave: &str, was: &str) -> std::result::Result<Vec<Patch>, String> {
        let text = format!(
            "[ENABLE]\naobscanmodule(HP,game.exe,{was})\nalloc(newmem,$100,HP)\nlabel(return)\n\
             newmem:\n{cave}\njmp return\nHP:\njmp newmem\nnop\nreturn:\n[DISABLE]\nHP:\ndb {was}\n"
        );
        let env = Env {
            is_64: true,
            main: Some("game.exe"),
            others: &HashMap::new(),
            lua_words: &BTreeSet::new(),
            address_words: &BTreeSet::new(),
            decode: &decode,
        };
        convert(&script::parse(&text, true), &env).map(|t| t.patches).map_err(|f| f.why)
    }

    #[test]
    fn an_injection_is_a_patch() {
        let patches = converted("mov [rbx+98],(float)100", "89 83 98 00 00 00").unwrap();
        assert_eq!(
            patches,
            [Patch {
                at: "HP".into(),
                expect: "89 83 98 00 00 00".into(),
                lines: vec!["mov [rbx+0x98],0x42C80000".into()],
                ..Default::default()
            }]
        );
    }

    #[test]
    fn copies_of_the_code_that_was_there() {
        let one = "89 83 98 00 00 00";
        // All of it at the end is the original, wherever it depends on being
        assert_eq!(converted("nop\nreassemble(HP)", one).unwrap()[0].lines, ["nop", "jmp original"]);
        assert_eq!(
            converted("nop\nreadmem(HP,5)", "E8 01 02 03 04").unwrap()[0].lines,
            ["nop", "jmp original"]
        );
        // In the middle it's copied, if it can be
        assert_eq!(
            converted("reassemble(HP)\nnop", one).unwrap()[0].lines,
            ["db 0x89, 0x83, 0x98, 0, 0, 0", "nop"]
        );
        assert!(converted("reassemble(HP)\nnop", "E8 01 02 03 04").is_err());
        // Only the first of two isn't all of it
        assert!(converted("reassemble(HP)", "89 83 98 00 00 00 90").is_err());
    }
}
