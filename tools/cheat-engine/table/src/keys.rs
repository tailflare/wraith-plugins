//! Windows' virtual key codes as a `Key`'s text, like `Ctrl+F5`.

/// None if it's only modifiers, more than one key, or one there's no name for.
pub fn chord(codes: &[u16]) -> Option<String> {
    let mut mods = Vec::new();
    let mut keys = Vec::new();
    for code in codes {
        match code {
            0x11 | 0xA2 | 0xA3 => mods.push("Ctrl"),
            0x10 | 0xA0 | 0xA1 => mods.push("Shift"),
            0x12 | 0xA4 | 0xA5 => mods.push("Alt"),
            0x5B | 0x5C => mods.push("Super"),
            code => keys.push(key(*code)?),
        }
    }
    let [key] = &keys[..] else {
        return None;
    };
    mods.dedup();
    Some([mods, vec![key]].concat().join("+"))
}

fn key(code: u16) -> Option<String> {
    let name = match code {
        0x04 => "MouseMiddle",
        0x05 => "MouseX1",
        0x06 => "MouseX2",
        0x08 => "Backspace",
        0x09 => "Tab",
        0x0D => "Enter",
        0x13 => "Pause",
        0x14 => "CapsLock",
        0x1B => "Escape",
        0x20 => "Space",
        0x21 => "PageUp",
        0x22 => "PageDown",
        0x23 => "End",
        0x24 => "Home",
        0x25 => "Left",
        0x26 => "Up",
        0x27 => "Right",
        0x28 => "Down",
        0x2C => "PrintScreen",
        0x2D => "Insert",
        0x2E => "Delete",
        0x6A => "KeypadMultiply",
        0x6B => "KeypadAdd",
        0x6D => "KeypadSubtract",
        0x6E => "KeypadDecimal",
        0x6F => "KeypadDivide",
        0x90 => "NumLock",
        0x91 => "ScrollLock",
        0xBA => "Semicolon",
        0xBB => "Equal",
        0xBC => "Comma",
        0xBD => "Minus",
        0xBE => "Period",
        0xBF => "Slash",
        0xC0 => "Grave",
        0xDB => "LeftBracket",
        0xDC => "Backslash",
        0xDD => "RightBracket",
        0xDE => "Apostrophe",
        0x30..=0x39 | 0x41..=0x5A => return Some((code as u8 as char).into()),
        0x60..=0x69 => return Some(format!("Keypad{}", code - 0x60)),
        0x70..=0x87 => return Some(format!("F{}", code - 0x6F)),
        _ => return None,
    };
    Some(name.into())
}

#[cfg(test)]
mod tests {
    use super::chord;

    #[test]
    fn chords() {
        assert_eq!(chord(&[0x11, 0x74]).unwrap(), "Ctrl+F5");
        assert_eq!(chord(&[0x12, 0x10, 0x31]).unwrap(), "Alt+Shift+1");
        assert_eq!(chord(&[0x61]).unwrap(), "Keypad1");
        assert_eq!((chord(&[0x11]), chord(&[0x41, 0x42]), chord(&[])), (None, None, None));
    }
}
