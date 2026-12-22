//! Whole tables, as their files.

use cheat_table::convert::Instruction;
use cheat_table::import::{Import, Wraith, import};

/// Every byte is an instruction that can be moved, and asm with `wrong` in it is.
fn read(entries: &str, after: &str) -> Import {
    let table = format!(
        "<?xml version=\"1.0\"?><CheatTable CheatEngineTableVersion=\"42\"><CheatEntries>{entries}</CheatEntries>{after}</CheatTable>"
    );
    let wraith = Wraith {
        is_64: true,
        decode: &|bytes| {
            let one = || Instruction {
                length: 1,
                is_movable: true,
            };
            Some(bytes.iter().map(|_| one()).collect())
        },
        assemble: &|source| match source.contains("wrong") {
            true => Err("line 1: no such instruction".into()),
            false => Ok(()),
        },
    };
    import("My game.CT", table.as_bytes(), &wraith).unwrap()
}

const HEALTH: &str = r#"
<CheatEntry><ID>1</ID><Description>"Infinite health"</Description><VariableType>Auto Assembler Script</VariableType>
<AssemblerScript>
[ENABLE]
aobscanmodule(health,game.exe,89 41 10 48 8B 5C)
alloc(newmem,$1000,health)
alloc(pPlayer,8)
registersymbol(health pPlayer)
label(return)
newmem:
  mov [pPlayer],rcx
  mov [rcx+10],(int)999
  jmp return
health:
  jmp newmem
  nop
return:
[DISABLE]
health:
  db 89 41 10 48 8B 5C
unregistersymbol(health pPlayer)
dealloc(newmem)
dealloc(pPlayer)
</AssemblerScript>
<Hotkeys><Hotkey><Action>Toggle Activation</Action><Keys><Key>17</Key><Key>112</Key></Keys><ID>0</ID></Hotkey></Hotkeys>
<CheatEntries>
<CheatEntry><ID>2</ID><Description>"Health"</Description><VariableType>4 Bytes</VariableType><Address>pPlayer</Address><Offsets><Offset>10</Offset></Offsets></CheatEntry>
</CheatEntries></CheatEntry>"#;

#[test]
fn a_script_and_the_record_that_uses_its_symbol() {
    let made = read(HEALTH, "");
    assert_eq!(
        made.script,
        r#"namespace MyGame;
use Wraith;

[Tweak("Infinite health"), Key("Ctrl+F1")]
namespace InfiniteHealth {
    [At(Sig("89 41 10 48 8B 5C", FirstMatch))] static health: u8;
    [Hidden] static pPlayer: u64 = 0;

    [Patch("health", expect: "89 41 10 48 8B 5C")]
    code asm {
        mov [pPlayer],rcx
        mov [rcx+0x10],999
    }
}
"#
    );
    assert_eq!(made.rows.len(), 2);
    assert!(made.rows[0].is_group);
    assert_eq!(made.rows[1].location, "[MyGame.InfiniteHealth.pPlayer]+0x10");
    assert_eq!(made.rows[1].depth, 1);
    assert_eq!(made.report.summary(), "1 of 1 script and 1 address imported");
    assert!(!made.report.has_more());
}

fn script(title: &str, text: &str) -> String {
    format!(
        "<CheatEntry><Description>\"{title}\"</Description><VariableType>Auto Assembler Script</VariableType><AssemblerScript>{text}</AssemblerScript></CheatEntry>"
    )
}

#[test]
fn what_cannot_be_converted_is_in_the_report() {
    let bad = script("Bad", "[ENABLE]\ngame.exe+10:\n  wrong eax\n[DISABLE]\ngame.exe+10:\n  db 90 90\n");
    let made = read(&format!("{HEALTH}{bad}"), "");
    assert!(!made.script.contains("wrong"));
    assert_eq!(made.report.failed.len(), 1);
    let text = made.report.text();
    assert!(
        text.contains("### Bad\n\nIts asm doesn't assemble: line 1: no such instruction."),
        "{text}"
    );
    assert!(text.contains("wrong eax"), "{text}");
}

#[test]
fn a_script_its_key_only_activates_runs_once() {
    let key =
        |action: &str| format!("<Hotkeys><Hotkey><Action>{action}</Action><Keys><Key>116</Key></Keys></Hotkey></Hotkeys></CheatEntry>");
    let entry = |off: &str, keys: &str| {
        script("Heal", &format!("[ENABLE]\n{{$lua}}\nheal()\n{{$asm}}\n[DISABLE]\n{off}")).replace("</CheatEntry>", keys)
    };
    let made = read(&entry("", &key("Activate")), "").script;
    let wanted = r#"
[Tweak("Heal", once), Key("F5")]
namespace Heal {
    code lua {
        local _ENV = _G
        cheatTable.on(0, function(memrec)
            heal()
        end)
    }
}
"#;
    assert!(made.contains(wanted), "{made}");
    // What it does off, or a key that turns it off, needs a switch
    for x in [
        entry("{$lua}\nstop()\n", &key("Activate")),
        entry("", &key("Toggle Activation")),
        entry("", "</CheatEntry>"),
    ] {
        let made = read(&x, "").script;
        assert!(made.contains("[Tweak(\"Heal\")"), "{made}");
    }
}

#[test]
fn a_script_that_fails_to_untick_itself_runs_once() {
    let of = |on: &str| {
        let text = format!("[ENABLE]\n{{$lua}}\n{on}\n[DISABLE]\n{{$lua}}\nstop()\n");
        read(
            &script("Heal", &text).replace(
                "</CheatEntry>",
                "<Hotkeys><Hotkey><Action>Toggle Activation</Action><Keys><Key>116</Key></Keys></Hotkey></Hotkeys></CheatEntry>",
            ),
            "",
        )
        .script
    };
    let made = of("heal(); assert(beep(), \"Executed\")");
    assert!(made.contains("[Tweak(\"Heal\", once), Key(\"F5\")]"), "{made}");
    assert!(made.contains("heal(); beep()\n") && !made.contains("cheatTable.off"), "{made}");
    assert!(!of("heal()\nassert(false)").contains("assert"));
    // It may work, or there's more to it
    for x in [
        "assert(beep() or heal())",
        "if x then assert(false) end",
        "assert(false, a) heal(b)",
        "-- assert(false)",
        "myassert(false)",
    ] {
        let made = of(x);
        assert!(made.contains("[Tweak(\"Heal\")") && made.contains("cheatTable.off"), "{made}");
    }
}

#[test]
fn only_lua_needs_the_plugin() {
    assert!(!read(HEALTH, "").needs_cheat_engine);
    let made = read(HEALTH, "<LuaScript>print('hi')</LuaScript>");
    assert!(made.needs_cheat_engine);
    assert!(made.script.contains("use CheatEngine;"), "{}", made.script);
    assert!(made.script.contains("print('hi')"), "{}", made.script);
}

#[test]
fn lua_gets_the_records_and_symbols_it_can_ask_for() {
    let lua = "[ENABLE]\n{$lua}\nmemrec.Color = 1\n[DISABLE]\n{$lua}\nprint('off')\n";
    let own = script("Colour", lua).replace("<Description>", "<ID>7</ID><Description>");
    let made = read(&format!("{HEALTH}{own}"), "");
    let script = made.script;
    assert!(
        script.contains(
            r#"
code lua {
    function stop() cheatTable.close() end
    local _ENV = _G
    cheatTable.open({
        name = "My game",
        symbols = {
            ["health"] = "Sig(\"89 41 10 48 8B 5C\", FirstMatch)",
            ["pPlayer"] = "MyGame.InfiniteHealth.pPlayer",
        },
        records = {
            { id = 1, description = "Infinite health", type = vtAutoAssembler, tweak = "MyGame/InfiniteHealth", hotkeys = { { keys = { 17, 112 }, action = mrhToggleActivation, id = 0, is_key = true } },
                { id = 2, description = "Health", type = vtDword, address = "pPlayer", offsets = { "10" } },
            },
            { id = 7, description = "Colour", type = vtAutoAssembler, tweak = "MyGame/Colour" },
        },
    })
}
"#
        ),
        "{script}"
    );
    assert!(
        script.contains(
            r#"
    code lua {
        function stop()
            local _ENV = _G
            cheatTable.off(7, function(memrec)
                print('off')
            end)
        end
        local _ENV = _G
        cheatTable.on(7, function(memrec)
            memrec.Color = 1
        end)
    }
"#
        ),
        "{script}"
    );
}

#[test]
fn records_have_their_script_if_lua_reads_it() {
    let lua = |line: &str| script("Colour", &format!("[ENABLE]\n{{$lua}}\n{line}\n[DISABLE]\n"));
    let reads = read(&lua("print(memrec.Script)"), "").script;
    assert!(reads.contains(r#"script = "[ENABLE]\n{$lua}\nprint(memrec.Script)"#), "{reads}");
    let not = read(&lua("print(memrec.scripts)"), "").script;
    assert!(!not.contains("script = "), "{not}");
}

#[test]
fn a_file_that_is_not_a_table_says_so() {
    let wraith = Wraith {
        is_64: true,
        decode: &|_| None,
        assemble: &|_| Ok(()),
    };
    assert!(import("x.ct", b"CHEATENGINE\x07\0", &wraith).unwrap_err().contains("oldest"));
    assert!(import("x.ct", b"<html/>", &wraith).is_err());
}

#[test]
fn a_script_that_needs_a_thread_is_run_from_its_text() {
    let text = "[ENABLE]\nalloc(mine,64)\nregistersymbol(mine)\nmine:\n  ret\ncreatethread(mine)\n[DISABLE]\ndealloc(mine)\n";
    let made = read(&script("Thread", text), "");
    assert!(made.needs_cheat_engine);
    assert!(made.report.failed.is_empty());
    assert!(made.script.contains("cheatTable.assemble(0, [=["), "{}", made.script);
    assert!(made.script.contains("createthread(mine)"), "{}", made.script);
    assert!(made.script.contains("cheatTable.disassemble(0, memrec)"), "{}", made.script);
    assert!(made.report.text().contains("on a thread of its own"), "{}", made.report.text());
}

/// Scripts with one name share it, and records still find it.
#[test]
fn a_record_with_a_name_two_scripts_have() {
    let script = |id: u32, on: &str| {
        format!(
            r#"<CheatEntry><ID>{id}</ID><Description>"S{id}"</Description><VariableType>Auto Assembler Script</VariableType><AssemblerScript>
[ENABLE]
{on}
alloc(cave{id},64,at{id})
label(back{id})
cave{id}:
  mov [base],rcx
  mov [rcx+10],eax
  jmp back{id}
at{id}:
  jmp cave{id}
back{id}:
[DISABLE]
at{id}:
  db 89 41 10 48 8B
dealloc(cave{id})
</AssemblerScript></CheatEntry>"#
        )
    };
    let record = |id: u32, at: &str| {
        format!(
            r#"<CheatEntry><ID>{id}</ID><Description>"R{id}"</Description><VariableType>4 Bytes</VariableType><Address>{at}</Address><Offsets><Offset>10</Offset></Offsets></CheatEntry>"#
        )
    };
    let made = read(
        &[
            script(1, "alloc(base,8)\nregistersymbol(base)\naobscan(at1,89 41 10 48 8B 01)"),
            script(2, "aobscan(at2,89 41 10 48 8B 02)"),
            record(3, "base"),
            record(4, "nowhere"),
            record(5, "nowhere"),
        ]
        .concat(),
        "",
    );
    assert!(
        made.rows.iter().any(|r| r.label == "R3" && r.location.contains("MyGame.base")),
        "{:?}",
        made.rows
    );
    let report = made.report.text();
    assert!(!report.contains("base, which"), "{report}");
    assert!(
        report.contains("Nothing in the table defines nowhere, which these use: R4, R5."),
        "{report}"
    );
}

/// Who made it, as data after the code, isn't something the code runs into.
#[test]
fn variables_after_a_signature_are_shared() {
    let made = read(
        r#"<CheatEntry><ID>1</ID><Description>"God mode"</Description><VariableType>Auto Assembler Script</VariableType><AssemblerScript>
[ENABLE]
aobscan(one,89 41 10 48 8B 01)
aobscan(two,89 41 10 48 8B 02)
alloc(mine,1024)
label(_one)
label(_two)
label(backOne)
label(backTwo)
label(isOn)
registersymbol(isOn)
mine:
_one:
  cmp dword ptr [isOn],0
  jmp backOne
_two:
  cmp dword ptr [isOn],0
  jmp backTwo
  db '=====>'
  db 'By someone'
isOn:
  dd 0
one:
  jmp _one
backOne:
two:
  jmp _two
backTwo:
[DISABLE]
one:
  db 89 41 10 48 8B
two:
  db 89 41 10 48 8B
dealloc(mine)
</AssemblerScript></CheatEntry>
<CheatEntry><ID>2</ID><Description>"On"</Description><VariableType>4 Bytes</VariableType><Address>isOn</Address></CheatEntry>"#,
        "",
    );
    assert_eq!(made.script.matches("static isOn: u32 = 0;").count(), 1, "{}", made.script);
    assert!(
        !made.script.contains("isOn:\n") && !made.script.contains("someone"),
        "{}",
        made.script
    );
    assert!(made.report.undefined.is_empty(), "{}", made.report.text());
}

#[test]
fn a_place_with_only_a_name_and_code_used_as_data() {
    let made = read(
        r#"<CheatEntry><ID>1</ID><Description>"Money"</Description><VariableType>Auto Assembler Script</VariableType><AssemblerScript>
[ENABLE]
aobscan(moneyCode,A1 11 22 33 44 83)
label(pMoney)
registersymbol(pMoney)
moneyCode+1:
pMoney:
[DISABLE]
unregistersymbol(pMoney)
</AssemblerScript></CheatEntry>
<CheatEntry><ID>2</ID><Description>"Mine"</Description><VariableType>Auto Assembler Script</VariableType><AssemblerScript>
[ENABLE]
aobscan(one,89 41 10 48 8B 01)
alloc(mine,128)
label(back)
mine:
  mov [mine+30],rcx
  jmp back
one:
  jmp mine
back:
[DISABLE]
one:
  db 89 41 10 48 8B
dealloc(mine)
</AssemblerScript></CheatEntry>
<CheatEntry><ID>3</ID><Description>"Money"</Description><VariableType>4 Bytes</VariableType><Address>pMoney</Address></CheatEntry>"#,
        "",
    );
    assert!(made.script.contains("static pMoney: u8;"), "{}", made.script);
    assert!(made.report.undefined.is_empty(), "{}", made.report.text());
    assert!(
        made.report.text().contains("mine is code that's used as data"),
        "{}",
        made.report.text()
    );
}

#[test]
fn memory_filled_from_the_game_is_run_from_text() {
    let made = read(
        r#"<CheatEntry><ID>1</ID><Description>"Base"</Description><VariableType>Auto Assembler Script</VariableType><AssemblerScript>
[ENABLE]
aobscan(found,48 8B 04 25 11 22 33 44)
alloc(base,4)
base:
readmem(found+4,4)
registersymbol(base)
[DISABLE]
dealloc(base)
unregistersymbol(base)
</AssemblerScript></CheatEntry>
<CheatEntry><ID>2</ID><Description>"Money"</Description><VariableType>4 Bytes</VariableType><Address>base</Address></CheatEntry>"#,
        "",
    );
    assert!(made.script.contains("cheatTable.assemble("), "{}", made.script);
    assert!(made.report.undefined.is_empty(), "{}", made.report.text());
}
