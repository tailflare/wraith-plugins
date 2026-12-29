//! Adds Cheat Engine's tables to what the workbench imports, which `table` converts, and helps `lua` run them.

use std::sync::OnceLock;

use cheat_table::convert::Instruction;
use cheat_table::data::{self, Data};
use cheat_table::import::{self, Import};
use cheat_table::md5;
use cheat_table::numbers::{self, Name, Names};
use cheat_table::records::{Kind, Row};
use cheat_table::saved;
use cheat_table::script::{self, Statement};
use cheatengine::CheatEngine::{Native, NativeInterface, StatementKind, Symbol, TextError};
use skry::{Own, Owned, Slice, Str};
use wraith::Wraith::{Api, Code, CodeError, Dependency, ListEntry, ListRow, PluginMainInterface, StartError, ValueKind};
use wraith_sdk::Mutex;
use wraith_workbench::Wraith::Workbench::{ImportError, ImporterOptions, Importers, Importing};

struct CheatEngine {
    wraith: OnceLock<Api>,

    /// Dropped as the plugin stops.
    native: Mutex<Option<Own<Owned>>>,

    /// Dropped as the plugin stops, which waits for an import.
    importer: Mutex<Option<Own<Owned>>>,
}

static PLUGIN: CheatEngine = CheatEngine {
    wraith: OnceLock::new(),
    native: Mutex::new(None),
    importer: Mutex::new(None),
};

const IS_64: bool = cfg!(target_pointer_width = "64");

/// Where code is taken to be, near where games load.
const NEAR: usize = if IS_64 { 0x1_4000_0000u64 as usize } else { 0x40_0000 };

fn wraith() -> Api {
    *PLUGIN.wraith.get().expect("started")
}

/// The instructions in `bytes`, and whether each works anywhere.
fn decode(code: Code, bytes: &[u8]) -> Option<Vec<Instruction>> {
    let here = code.decode(bytes, NEAR).ok()?;
    let there = code.decode(bytes, NEAR + 0x1000).ok()?;
    if here.iter().map(|x| x.bytes.len()).sum::<usize>() != bytes.len() {
        return None;
    }
    let each = here.iter().zip(there).map(|(a, b)| Instruction {
        length: a.bytes.len(),
        is_movable: a.branch.get() == b.branch.get() && a.reference.get() == b.reference.get(),
    });
    Some(each.collect())
}

fn assemble(wraith: Api, source: &str) -> Result<(), String> {
    match wraith.code().assemble(source, NEAR) {
        Ok(_) => Ok(()),
        // Generated errors don't have their names
        Err(CodeError::InvalidAsm) => Err(wraith.runtime().explanation("InvalidAsm").into()),
        Err(error) => Err(format!("{error:?}")),
    }
}

fn read(name: &str, data: &[u8], into: Importing) -> Result<(), ImportError> {
    let wraith = wraith();
    let asks = import::Wraith {
        is_64: IS_64,
        decode: &|bytes| decode(wraith.code(), bytes),
        assemble: &|source| assemble(wraith, source),
    };
    match import::import(name, data, &asks) {
        Ok(made) => {
            give(&made, into);
            Ok(())
        }
        Err(why) => {
            wraith.runtime().explain("Unreadable", &why);
            Err(ImportError::Unreadable)
        }
    }
}

fn give(made: &Import, into: Importing) {
    if !made.script.is_empty() {
        into.addFile(&format!("scripts/{}.wrs", made.name), made.script.as_bytes(), true);
    }
    for asset in &made.assets {
        into.addFile(&asset.name, &asset.data, false);
    }
    if !made.rows.is_empty() {
        let rows: Vec<ListRow> = made.rows.iter().map(row).collect();
        into.addAddresses(&rows);
    }
    if made.needs_cheat_engine {
        into.addDependency(Dependency {
            id: "wraith.cheat-engine".into(),
            min: Str::NULL,
        });
    }
    let mut said = format!("{}.", made.report.summary());
    if made.report.has_more() {
        let path = format!("{} import.md", made.name);
        into.addFile(&path, made.report.text().as_bytes(), false);
        said.push_str(&format!(" {path} has the rest."));
    }
    into.say(&said);
}

/// Borrows `row`'s text.
fn row(row: &Row) -> ListRow {
    ListRow {
        entry: ListEntry {
            group: row.is_group,
            label: row.label.as_str().into(),
            location: row.location.as_str().into(),
            kind: kind(row.kind),
            length: row.length,
            hex: row.is_hex,
            bigEndian: row.is_big,
            expanded: false,
            ..Default::default()
        },
        parent: 0,
        depth: row.depth,
        fullName: "".into(),
    }
}

fn kind(kind: Kind) -> ValueKind {
    match kind {
        Kind::I8 => ValueKind::i8,
        Kind::U8 => ValueKind::u8,
        Kind::I16 => ValueKind::i16,
        Kind::U16 => ValueKind::u16,
        Kind::I32 => ValueKind::i32,
        Kind::U32 => ValueKind::u32,
        Kind::I64 => ValueKind::i64,
        Kind::U64 => ValueKind::u64,
        Kind::F32 => ValueKind::f32,
        Kind::F64 => ValueKind::f64,
        Kind::Text => ValueKind::text,
        Kind::Utf16 => ValueKind::utf16,
        Kind::Bytes => ValueKind::bytes,
    }
}

/// A table's symbols, as an address names them.
struct Symbols<'a>(&'a [Symbol]);

impl Names for Symbols<'_> {
    fn find(&mut self, word: &str) -> Name {
        let found = self.0.iter().find(|s| s.name.eq_ignore_ascii_case(word));
        found.map_or(Name::Unknown, |s| Name::Known(s.location.to_string()))
    }

    fn ambiguous(&mut self, _: &str) {}

    fn unknown(&mut self, _: &str) {}
}

fn invalid(why: &str) -> TextError {
    wraith().runtime().explain("Invalid", why);
    TextError::Invalid
}

/// Who asked for something, which it's given in a call.
struct Asker<F>(skry::Fn<F>);

impl<F> Drop for Asker<F> {
    fn drop(&mut self) {
        unsafe { self.0.drop() }
    }
}

impl NativeInterface for CheatEngine {
    fn location(
        &self,
        text: &str,
        symbols: &[Symbol],
        found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Str)>,
    ) -> Result<(), TextError> {
        let asker = Asker(found);
        let location = numbers::address(text, &mut Symbols(symbols)).map_err(|why| invalid(&why))?;
        asker.0.call(Str::new(&location));
        Ok(())
    }

    fn pattern(&self, text: &str, found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Str)>) -> Result<(), TextError> {
        let asker = Asker(found);
        let pattern = numbers::pattern(text).ok_or_else(|| invalid(&format!("`{text}` isn't a byte pattern")))?;
        asker.0.call(Str::new(&pattern));
        Ok(())
    }

    fn instruction(
        &self,
        text: &str,
        symbols: &[Symbol],
        found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Str)>,
    ) -> Result<(), TextError> {
        let asker = Asker(found);
        let lines = numbers::statement(text, IS_64, &mut Symbols(symbols)).map_err(|why| invalid(&why))?;
        asker.0.call(Str::new(&lines.join("\n")));
        Ok(())
    }

    fn data(
        &self,
        text: &str,
        symbols: &[Symbol],
        found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Slice<u8>)>,
    ) -> Result<bool, TextError> {
        let asker = Asker(found);
        if !data::is_data(text) {
            return Ok(false);
        }
        let mut all = Data::default();
        for line in numbers::statement(text, IS_64, &mut Symbols(symbols)).map_err(|why| invalid(&why))? {
            all.add(&line).map_err(|why| invalid(&why))?;
        }
        asker.0.call(Slice::new(&all.bytes()));
        Ok(true)
    }

    fn script(
        &self,
        text: &str,
        found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, StatementKind, Str, Slice<Str>)>,
    ) -> Result<(), TextError> {
        let asker = Asker(found);
        let script = script::parse(text, IS_64);
        if script.has_c {
            return Err(invalid("it has C code"));
        }
        for line in &script.enable.lines {
            match &line.statement {
                Statement::Call { name, args } => {
                    let args: Vec<Str> = args.iter().map(|a| Str::new(a)).collect();
                    asker.0.call(StatementKind::call, Str::new(name), Slice::new(&args));
                }
                Statement::Place(at) => asker.0.call(StatementKind::place, Str::new(at), Slice::EMPTY),
                Statement::Code(text) => asker.0.call(StatementKind::code, Str::new(text), Slice::EMPTY),
            }
        }
        if !script.enable.lua.trim().is_empty() {
            asker.0.call(StatementKind::lua, Str::new(&script.enable.lua), Slice::EMPTY);
        }
        Ok(())
    }

    fn form(&self, data: &[u8], found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Str)>) -> Result<(), TextError> {
        let asker = Asker(found);
        let lua = saved::form_file(data).map_err(|why| invalid(&why))?;
        asker.0.call(Str::new(&lua));
        Ok(())
    }

    fn md5(&self, data: &[u8], found: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Str)>) {
        Asker(found).0.call(Str::new(&md5::hex(data)));
    }

    fn processId(&self) -> u32 {
        std::process::id()
    }
}

impl PluginMainInterface for CheatEngine {
    async fn start(&self, wraith: Api) -> Result<(), StartError> {
        let _ = self.wraith.set(wraith);
        let options = ImporterOptions {
            title: "Cheat Engine table".into(),
            extension: "ct".into(),
        };
        *self.native.lock() = wraith.plugins().provide(Native::from(&PLUGIN));
        let importers = wraith.plugins().get::<Importers>();
        *self.importer.lock() = importers.add(options, read);
        Ok(())
    }

    async fn stop(&self) {
        *self.importer.lock() = None;
        *self.native.lock() = None;
    }
}

wraith_sdk::entry!(PLUGIN);
