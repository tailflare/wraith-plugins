//! Converts tables outside the game, to look at: `cargo run --example convert -- <folder> <table>...`
//! An `@file` is a list of tables, one a line.
//! What it'd ask Wraith goes in the folder's `asks.txt`, and `<folder>.answers` can have the answers.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::Path;

use cheat_table::convert::Instruction;
use cheat_table::import::{Wraith, import};

type Asks = RefCell<BTreeSet<String>>;

/// The answer for `what`, or none yet.
fn ask(asks: &Asks, answers: &HashMap<String, String>, what: String) -> Option<String> {
    let answer = answers.get(&what).cloned();
    asks.borrow_mut().insert(what);
    answer
}

fn main() {
    let mut args = std::env::args().skip(1);
    let folder = args.next().expect("a folder to write in");
    // Each question, a tab and its answer
    let answers = std::fs::read_to_string(Path::new(&folder).with_extension("answers")).unwrap_or_default();
    let answers: HashMap<String, String> = answers
        .lines()
        .filter_map(|l| l.split_once('\t'))
        .map(|(q, a)| (q.into(), a.into()))
        .collect();
    let asks = Asks::default();
    let mut whys: BTreeMap<String, usize> = BTreeMap::new();
    let (mut done, mut all) = (0, 0);
    let tables = args.flat_map(|arg| match arg.strip_prefix('@') {
        Some(list) => {
            let list = std::fs::read_to_string(list).expect("a list of tables");
            list.lines().map(String::from).collect()
        }
        None => vec![arg],
    });
    for (n, path) in tables.enumerate() {
        let data = std::fs::read(&path).expect("a table");
        // The first letter says for which
        let text = String::from_utf8_lossy(&data);
        let is_64 = ["[rax", "[rcx", "[r1", "[rbx", "[rdi", "[rsp", "rax,", "r8d"]
            .iter()
            .any(|r| text.contains(r));
        let arch = if is_64 { 'x' } else { 'y' };
        let wraith = Wraith {
            is_64,
            decode: &|bytes| {
                let hex: String = bytes.iter().map(|b| format!("{b:02X}")).collect();
                let answer = ask(&asks, &answers, format!("{arch}D{hex}"))?;
                let each = answer.split_whitespace().filter_map(|x| x.split_once(':'));
                let each: Vec<Instruction> = each
                    .map(|(n, m)| Instruction {
                        length: n.parse().unwrap(),
                        is_movable: m == "1",
                    })
                    .collect();
                (!each.is_empty()).then_some(each)
            },
            assemble: &|text| match ask(&asks, &answers, format!("{arch}A{}", text.replace('\n', "|"))) {
                Some(why) if !why.is_empty() => Err(why),
                _ => Ok(()),
            },
        };
        let made = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| import(&path, &data, &wraith)));
        let made = match made.unwrap_or_else(|_| Err("panicked".into())) {
            Ok(made) => made,
            Err(why) => {
                println!("{path}: {why}");
                continue;
            }
        };
        println!("{path}: {}", made.report.summary());
        all += made.report.scripts;
        done += made.report.scripts - made.report.failed.len();
        for failed in &made.report.failed {
            let why = failed.why.split([',', ':']).next().unwrap_or_default();
            *whys.entry(why.into()).or_default() += 1;
        }
        let to = Path::new(&folder).join(format!("{n:02}"));
        std::fs::create_dir_all(&to).unwrap();
        std::fs::write(to.join("table.wrs"), &made.script).unwrap();
        std::fs::write(to.join("report.md"), made.report.text()).unwrap();
        let rows: Vec<String> = made.rows.iter().map(|r| format!("{r:?}")).collect();
        std::fs::write(to.join("rows.txt"), rows.join("\n")).unwrap();
    }
    let asks: Vec<String> = asks.into_inner().into_iter().collect();
    std::fs::write(Path::new(&folder).join("asks.txt"), asks.join("\n")).unwrap();
    println!("{done} of {all}");
    let mut whys: Vec<_> = whys.into_iter().collect();
    whys.sort_by_key(|(_, n)| std::cmp::Reverse(*n));
    for (why, n) in whys {
        println!("{n:5} {why}");
    }
}
