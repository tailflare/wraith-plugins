//! `COVERAGE.md`: all that Cheat Engine has, from `coverage/cheat-engine.json`, and what of it works here, from `coverage/wraith.json`.
//! `lua/missing.lua` has why each that doesn't isn't there, for Lua that uses it.
//! `cargo test` checks all of it and that both are up to date. `WRITE=1 cargo test --test coverage` writes them.

use std::collections::{BTreeMap, HashMap};
use std::fmt::Write;
use std::fs;
use std::path::PathBuf;

use serde_json::Value;

/// How far each is, and what the page says of it.
const STATUSES: &[(&str, &str, &str)] = &[
    ("done", "Done", "Works"),
    ("mostly", "Done, with limits", "Does what tables use it for"),
    ("planned", "To do", "Wraith has all it takes"),
    ("partly", "To do, partly", "Will do what tables use it for, not all of it"),
    ("needs", "Needs more of Wraith", "Wraith's API has to grow first"),
    ("later", "Later", "Possible, but few tables use it"),
    ("ignored", "Ignored", "Does nothing, or gives a harmless answer"),
    ("no", "No", "Raises an error that says why"),
];

struct Name {
    /// As `wraith.json` has it, like `Timer.Interval` or `aa:alloc`.
    key: String,
    tables: u64,
}

struct Group<'a> {
    area: &'a str,
    status: &'a str,
    how: &'a str,
    names: Vec<&'a Name>,
}

fn folder() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..")
}

fn json(name: &str) -> Value {
    let text = fs::read_to_string(folder().join("coverage").join(name)).unwrap();
    serde_json::from_str(&text).unwrap()
}

fn text<'a>(value: &'a Value, key: &str) -> &'a str {
    value[key].as_str().unwrap()
}

fn names(engine: &Value) -> Vec<Name> {
    let mut out = Vec::new();
    let mut add = |before: &str, from: &Value| {
        for (name, tables) in from.as_object().unwrap() {
            out.push(Name {
                key: format!("{before}{name}"),
                tables: tables.as_u64().unwrap(),
            });
        }
    };
    for section in ["functions", "scripts", "variables", "lua"] {
        add("", &engine[section]);
    }
    add("aa:", &engine["autoAssembler"]);
    for (class, members) in engine["classes"].as_object().unwrap() {
        add(&format!("{class}."), members);
    }
    out
}

/// Each of ours with the names it's for. Fails unless every name is in exactly one.
fn groups<'a>(ours: &'a Value, names: &'a [Name]) -> Vec<Group<'a>> {
    let known: HashMap<&str, &Name> = names.iter().map(|n| (n.key.as_str(), n)).collect();
    let mut times: HashMap<&str, usize> = HashMap::new();
    let mut wrong = Vec::new();
    let mut out = Vec::new();
    for group in ours.as_array().unwrap() {
        let mut of = Vec::new();
        for given in group["names"].as_array().unwrap() {
            let given = given.as_str().unwrap();
            let before = of.len();
            match given.strip_suffix('*') {
                Some(class) => of.extend(names.iter().filter(|n| n.key.starts_with(class))),
                None => of.extend(known.get(given)),
            }
            if of.len() == before {
                wrong.push(format!("Cheat Engine has no {given}"));
            }
        }
        for name in &of {
            *times.entry(&name.key).or_default() += 1;
        }
        let status = text(group, "status");
        if !STATUSES.iter().any(|s| s.0 == status) {
            wrong.push(format!("{status} isn't a status"));
        }
        out.push(Group {
            area: text(group, "area"),
            status,
            how: text(group, "how"),
            names: of,
        });
    }
    for name in names {
        match times.get(name.key.as_str()) {
            None => wrong.push(format!("{} isn't in wraith.json", name.key)),
            Some(1) => {}
            Some(n) => wrong.push(format!("{} is in wraith.json {n} times", name.key)),
        }
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
    out
}

fn shown(name: &Name) -> String {
    let key = name.key.strip_prefix("aa:").unwrap_or(&name.key);
    match name.tables {
        0 => format!("`{key}`"),
        n => format!("`{key}` ({n})"),
    }
}

fn capital(text: &str) -> String {
    let mut chars = text.chars();
    chars
        .next()
        .map(|c| c.to_uppercase().collect::<String>() + chars.as_str())
        .unwrap_or_default()
}

fn page(engine: &Value, groups: &[Group]) -> String {
    let mut out = String::new();
    let all: usize = groups.iter().map(|g| g.names.len()).sum();
    let _ = write!(
        out,
        "# Cheat Engine coverage\n\n\
         All {all} names in Cheat Engine {}'s Lua and Auto Assembler, and what each does in Wraith.\n\
         A number after one is how many of {} real tables use it. For a class's member, that's any member of that name.\n\n\
         Made by `table/tests/coverage` from `coverage/`. Change those, not this.\n\n",
        text(engine, "version"),
        engine["tables"],
    );

    out.push_str("| | Names | Used by a table | |\n|---|---|---|---|\n");
    for (status, title, about) in STATUSES {
        let of: Vec<&&Name> = groups.iter().filter(|g| g.status == *status).flat_map(|g| &g.names).collect();
        let used = of.iter().filter(|n| n.tables > 0).count();
        let _ = writeln!(out, "| {title} | {} | {used} | {about} |", of.len());
    }

    out.push_str("\n## Most used\n\nWhat's in 10 or more of the tables, but for class members.\n\n| | Tables | | |\n|---|---|---|---|\n");
    let mut most: Vec<(&Name, &Group)> = groups.iter().flat_map(|g| g.names.iter().map(move |n| (*n, g))).collect();
    most.retain(|(n, _)| n.tables >= 10 && (!n.key.contains('.') || n.key.starts_with("io.") || n.key.starts_with("os.")));
    most.sort_by(|a, b| b.0.tables.cmp(&a.0.tables).then(a.0.key.cmp(&b.0.key)));
    for (name, group) in most {
        let key = name.key.strip_prefix("aa:").unwrap_or(&name.key);
        let _ = writeln!(out, "| `{key}` | {} | {} | {} |", name.tables, title(group.status), group.how);
    }

    let mut areas: Vec<&str> = Vec::new();
    for group in groups {
        if !areas.contains(&group.area) {
            areas.push(group.area);
        }
    }
    for area in areas {
        let _ = write!(out, "\n## {}\n", capital(area));
        for group in groups.iter().filter(|g| g.area == area) {
            let _ = write!(out, "\n**{}.** {}.\n\n", title(group.status), group.how);
            // Each class on a line of its own
            let mut classes: BTreeMap<&str, Vec<&Name>> = BTreeMap::new();
            for name in &group.names {
                let class = name.key.split_once('.').map_or("", |(class, _)| class);
                classes.entry(class).or_default().push(name);
            }
            for (class, of) in classes {
                let list: Vec<String> = of
                    .iter()
                    .map(|n| {
                        let key = n.key.strip_prefix(&format!("{class}.")).filter(|_| !class.is_empty());
                        shown(&Name {
                            key: key.unwrap_or(&n.key).into(),
                            tables: n.tables,
                        })
                    })
                    .collect();
                let title = if class.is_empty() { String::new() } else { format!("{class}: ") };
                let _ = writeln!(out, "- {title}{}", list.join(", "));
            }
        }
    }
    out
}

fn title(status: &str) -> &'static str {
    STATUSES.iter().find(|s| s.0 == status).unwrap().1
}

/// Why each name does nothing or fails, as Lua. A variable is nil instead, as it can't fail.
fn missing(engine: &Value, groups: &[Group]) -> String {
    let variables = engine["variables"].as_object().unwrap();
    let (mut ignored, mut reasons, mut members) = (Vec::new(), Vec::new(), Vec::new());
    for group in groups {
        let why = match group.status {
            "done" | "mostly" => continue,
            "ignored" => String::new(),
            "no" => format!("{}.", capital(group.how)),
            _ => "It isn't done yet.".into(),
        };
        for name in &group.names {
            let key = &name.key;
            if key.starts_with("aa:") || variables.contains_key(key) || key.starts_with(char::is_lowercase) && key.contains('.') {
                continue;
            }
            match (group.status, key.contains('.')) {
                ("ignored", true) => {}
                ("ignored", false) => ignored.push(format!("    [\"{key}\"] = true,\n")),
                (_, true) => members.push(format!("    [\"{}\"] = \"{key}\",\n", key.to_lowercase())),
                (_, false) => {}
            }
            if group.status != "ignored" {
                reasons.push(format!("    [\"{key}\"] = {why:?},\n"));
            }
        }
    }
    let mut out = String::from(
        "--- What isn't done, and why. Made by `table/tests/coverage` from `coverage/`. Change those, not this.\n\nreturn {\n",
    );
    for (name, mut lines) in [("ignored", ignored), ("members", members), ("reasons", reasons)] {
        lines.sort();
        let _ = write!(out, "{name} = {{\n{}}},\n", lines.concat());
    }
    out + "}\n"
}

#[test]
fn every_name_is_covered_once_and_the_page_is_up_to_date() {
    let (engine, ours) = (json("cheat-engine.json"), json("wraith.json"));
    let names = names(&engine);
    let groups = groups(&ours, &names);
    for (file, made) in [
        ("COVERAGE.md", page(&engine, &groups)),
        ("lua/missing.lua", missing(&engine, &groups)),
    ] {
        let path = folder().join(file);
        if std::env::var_os("WRITE").is_some() {
            fs::write(&path, &made).unwrap();
        }
        let now = fs::read_to_string(&path).unwrap_or_default();
        assert!(now == made, "{file} is old. Run WRITE=1 cargo test --test coverage");
    }
}
