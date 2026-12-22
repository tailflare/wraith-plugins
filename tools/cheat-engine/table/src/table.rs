//! A table's entries, read from its XML.

use roxmltree::{Document, Node, ParsingOptions};

use crate::saved::{self, Saved};

#[derive(Debug, Default, Clone)]
pub struct Entry {
    pub id: Option<i64>,
    pub description: String,

    /// Like `4 Bytes` or `Auto Assembler Script`.
    pub kind: String,
    pub custom_type: String,
    pub address: Option<String>,

    /// In the order they're followed, the reverse of the file's.
    pub offsets: Vec<String>,
    pub script: Option<String>,
    pub group_header: bool,
    pub hide_children: bool,
    pub activate_children: bool,
    pub deactivate_children: bool,

    /// Every option that's on, like `moHideChildren`.
    pub options: Vec<String>,
    pub length: Option<u32>,
    pub byte_length: Option<u32>,

    /// The first bit and how many, for some of a value's bits.
    pub bits: Option<(u32, u32)>,
    pub unicode: bool,
    pub hex: bool,
    pub signed: Option<bool>,
    pub choices: Vec<(String, String)>,
    pub choices_link: Option<String>,
    pub hotkeys: Vec<Hotkey>,
    pub children: Vec<Entry>,
}

#[derive(Debug, Default, Clone)]
pub struct Hotkey {
    /// Like `Toggle Activation` or `Set Value`.
    pub action: String,

    /// Windows' virtual key codes, held together.
    pub keys: Vec<u16>,
    pub id: Option<i64>,
    pub value: String,
    pub description: String,
}

#[derive(Debug, Default)]
pub struct Table {
    pub entries: Vec<Entry>,
    pub lua: Option<String>,

    /// The table's own names for addresses.
    pub symbols: Vec<(String, String)>,

    pub files: Vec<Saved>,

    /// Each as `saved::form` takes it.
    pub forms: Vec<Saved>,

    /// Parts that can't be imported, like `Structures`.
    pub skipped: Vec<String>,
}

impl Entry {
    pub fn is_script(&self) -> bool {
        self.kind == "Auto Assembler Script"
    }

    pub fn has_scripts(&self) -> bool {
        self.is_script() || self.children.iter().any(Entry::has_scripts)
    }

    pub fn is_group(&self) -> bool {
        self.group_header || (self.address.is_none() && self.kind.is_empty())
    }

    /// Every entry in it and itself, in order.
    pub fn each<'a>(&'a self, run: &mut dyn FnMut(&'a Entry)) {
        run(self);
        for child in &self.children {
            child.each(run);
        }
    }
}

/// The error says what's wrong with it.
pub fn read(data: &[u8]) -> Result<Table, String> {
    let text = String::from_utf8_lossy(data);
    let text = text.trim_start_matches('\u{feff}');
    if !text.trim_start().starts_with('<') {
        return Err("it isn't XML. The oldest Cheat Engine tables aren't, and those can't be read".into());
    }
    let options = ParsingOptions {
        allow_dtd: true,
        ..Default::default()
    };
    let document = Document::parse_with_options(text, options).map_err(|e| e.to_string())?;
    let root = document.root_element();
    if !root.has_tag_name("CheatTable") {
        return Err("it isn't a Cheat Engine table".into());
    }
    let mut table = Table::default();
    for node in root.children().filter(Node::is_element) {
        match node.tag_name().name() {
            "CheatEntries" => table.entries = entries(node),
            "LuaScript" => {
                table.lua = Some(all_text(node)).filter(|text| !text.trim().is_empty());
            }
            "UserdefinedSymbols" => {
                for symbol in node.children().filter(Node::is_element) {
                    if let Some(name) = child_text(symbol, "Name") {
                        let address = child_text(symbol, "Address").unwrap_or_default();
                        table.symbols.push((name, address));
                    }
                }
            }
            "Files" => table.files = saved::all(node, &mut table.skipped),
            "Forms" => table.forms = saved::all(node, &mut table.skipped),
            "CheatCodes" | "Comments" if all_text(node).trim().is_empty() => {}
            name if node.has_children() && !is_blank(node) => table.skipped.push(name.into()),
            _ => {}
        }
    }
    Ok(table)
}

fn is_blank(node: Node) -> bool {
    !node.children().any(|c| c.is_element()) && all_text(node).trim().is_empty()
}

fn all_text(node: Node) -> String {
    node.children().filter_map(|c| c.text()).collect()
}

fn child_text(node: Node, name: &str) -> Option<String> {
    let found = node.children().find(|c| c.has_tag_name(name))?;
    Some(all_text(found).trim().to_string())
}

/// Cheat Engine quotes descriptions.
fn unquoted(text: &str) -> &str {
    text.strip_prefix('"').and_then(|t| t.strip_suffix('"')).unwrap_or(text)
}

fn entries(node: Node) -> Vec<Entry> {
    node.children().filter(|c| c.has_tag_name("CheatEntry")).map(entry).collect()
}

fn entry(node: Node) -> Entry {
    let text = |name| child_text(node, name);
    let flag = |name| text(name).as_deref() == Some("1");
    let number = |name| text(name).and_then(|t| t.parse().ok());
    let options = node.children().find(|c| c.has_tag_name("Options"));
    let option = |name| options.and_then(|o| o.attribute(name)) == Some("1");
    let mut e = Entry {
        id: text("ID").and_then(|t| t.parse().ok()),
        options: options
            .iter()
            .flat_map(|o| o.attributes())
            .filter(|a| a.value() == "1")
            .map(|a| a.name().to_string())
            .collect(),
        bits: number("BitStart").zip(number("BitLength")),
        description: unquoted(&text("Description").unwrap_or_default()).to_string(),
        kind: text("VariableType").unwrap_or_default(),
        custom_type: text("CustomType").unwrap_or_default(),
        address: text("Address").filter(|a| !a.is_empty()),
        group_header: flag("GroupHeader"),
        hide_children: option("moHideChildren") || option("moAlwaysHideChildren"),
        activate_children: option("moActivateChildrenAsWell"),
        deactivate_children: option("moDeactivateChildrenAsWell"),
        length: number("Length"),
        byte_length: number("ByteLength"),
        unicode: flag("Unicode"),
        hex: flag("ShowAsHex"),
        signed: text("ShowAsSigned").map(|t| t == "1"),
        choices_link: text("DropDownListLink").map(|t| unquoted(&t).to_string()),
        ..Default::default()
    };
    for c in node.children() {
        match c.tag_name().name() {
            "AssemblerScript" => e.script = Some(all_text(c)),
            "CheatEntries" => e.children = entries(c),
            "Offsets" => {
                e.offsets = c
                    .children()
                    .filter(|o| o.has_tag_name("Offset"))
                    .map(|o| all_text(o).trim().to_string())
                    .collect();
                e.offsets.reverse();
            }
            "DropDownList" => {
                e.choices = all_text(c)
                    .lines()
                    .filter_map(|l| l.split_once(':'))
                    .map(|(value, label)| (value.trim().into(), label.trim().into()))
                    .collect();
            }
            "Hotkeys" => {
                e.hotkeys = c.children().filter(|h| h.has_tag_name("Hotkey")).map(hotkey).collect();
            }
            _ => {}
        }
    }
    e
}

fn hotkey(node: Node) -> Hotkey {
    let keys = node.children().find(|c| c.has_tag_name("Keys"));
    Hotkey {
        action: child_text(node, "Action").unwrap_or_default(),
        keys: keys
            .into_iter()
            .flat_map(|k| k.children().filter(Node::is_element))
            .filter_map(|k| all_text(k).trim().parse().ok())
            .collect(),
        id: child_text(node, "ID").and_then(|t| t.trim().parse().ok()),
        value: child_text(node, "Value").unwrap_or_default(),
        description: child_text(node, "Description").unwrap_or_default(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn entries_with_their_offsets_choices_and_keys() {
        let table = read(
            br#"<?xml version="1.0" encoding="utf-8"?>
<CheatTable>
  <CheatEntries>
    <CheatEntry>
      <Description>"Party"</Description>
      <Options moHideChildren="1" moActivateChildrenAsWell="1"/>
      <GroupHeader>1</GroupHeader>
      <CheatEntries>
        <CheatEntry>
          <Description>"HP"</Description>
          <VariableType>4 Bytes</VariableType>
          <Address>"game.exe"+1234</Address>
          <Offsets><Offset>10</Offset><Offset>8</Offset></Offsets>
          <DropDownList DescriptionOnly="1">0:Off
1:On
</DropDownList>
          <Hotkeys><Hotkey><Action>Set Value</Action><Keys><Key>17</Key><Key>112</Key></Keys></Hotkey></Hotkeys>
        </CheatEntry>
      </CheatEntries>
    </CheatEntry>
  </CheatEntries>
  <UserdefinedSymbols><SymbolEntry><Name>base</Name><Address>game.exe+10</Address></SymbolEntry></UserdefinedSymbols>
  <Files><a.txt>6869</a.txt><File0 Name="b c">68</File0><d Encoding="other">1</d></Files>
  <Structures><Structure Name="x"/></Structures>
  <LuaScript>print(1)</LuaScript>
</CheatTable>"#,
        )
        .unwrap();
        let party = &table.entries[0];
        assert!(party.is_group() && party.hide_children && party.activate_children);
        let hp = &party.children[0];
        assert_eq!(hp.address.as_deref(), Some("\"game.exe\"+1234"));
        assert_eq!(hp.offsets, ["8", "10"]);
        assert_eq!(hp.choices[1], ("1".into(), "On".into()));
        assert_eq!(hp.hotkeys[0].keys, [17, 112]);
        assert_eq!(table.symbols[0].0, "base");
        assert_eq!(table.skipped, ["The file d", "Structures"]);
        assert_eq!(table.files[0].data, b"hi");
        assert_eq!(table.files[1].name, "b c");
        assert_eq!(table.lua.as_deref(), Some("print(1)"));
        assert!(read(b"<Other/>").is_err() && read(b"no").is_err());
    }
}
