//! `UAnimInstance::PostEvaluateAnimation`, for Unreals like 4.18, found by its caller. Ported from wraith1's.

const std = @import("std");
const Reflection = @import("Reflection.zig");
const P = @import("Mem.zig").ptr_size;

/// Components have a few hundred virtuals.
const most_slots = 0x300;

/// Calls looked into for the flip, when it isn't inlined.
const most_supers = 3;

/// Its address, from the vtable of `component`, a `USkeletalMeshComponent` or its class default.
pub fn find(ue: *const Reflection, component: usize, anim_at: usize) ?usize {
    const vtable = ue.mem.ptr(component) orelse return null;
    var code: [0x400]u8 = undefined;
    for (0..most_slots) |i| {
        const f = follow(ue, ue.mem.read(usize, vtable + i * P) orelse return null) orelse continue;
        const len = readCode(ue, f, &code) orelse continue;
        const c = code[0..len];
        const call = callOnInstance(c, anim_at) orelse continue;
        if (!flips(c[0..call.at]) and !superFlips(ue, f, c[0..call.at])) continue;
        return absolute(f, call.at, call.rel);
    }
    return null;
}

/// Past a jump, which some builds go through first.
fn follow(ue: *const Reflection, f: usize) ?usize {
    if (ue.mem.read(u8, f) != 0xE9) return f;
    return absolute(f, 0, ue.mem.read(i32, f + 1) orelse return null);
}

fn readCode(ue: *const Reflection, at: usize, buf: []u8) ?usize {
    var len = buf.len;
    while (len >= 0x80) : (len /= 2) {
        if (ue.mem.bytes(at, buf[0..len])) return len;
    }
    return null;
}

/// Where a `call rel32` at `at` in code starting at `f` goes.
fn absolute(f: usize, at: usize, rel: i32) usize {
    return @intCast(@as(isize, @intCast(f + at + 5)) + rel);
}

const Call = struct { at: usize, rel: i32 };

/// `mov rcx, [reg+anim_at]`, `test rcx, rcx`, `je`, then `call`: the call, if there's one.
fn callOnInstance(code: []const u8, anim_at: usize) ?Call {
    const disp: u32 = @intCast(anim_at);
    var i: usize = 0;
    while (i + 6 <= code.len) : (i += 1) {
        // mov ecx/rcx, [reg+disp32], with any REX first
        if (code[i] != 0x8B or code[i + 1] & 0xF8 != 0x88 or code[i + 1] == 0x8C) continue;
        if (std.mem.readInt(u32, code[i + 2 ..][0..4], .little) != disp) continue;
        var j = i + 6;
        // test rcx, rcx
        if (j + 3 <= code.len and code[j] == 0x48 and code[j + 1] == 0x85 and code[j + 2] == 0xC9) j += 3 else if (j + 2 <= code.len and code[j] == 0x85 and code[j + 1] == 0xC9) j += 2 else continue;
        // je short or near
        if (j + 2 <= code.len and code[j] == 0x74) j += 2 else if (j + 6 <= code.len and code[j] == 0x0F and code[j + 1] == 0x84) j += 6 else continue;
        if (j + 5 > code.len or code[j] != 0xE8) continue;
        return .{ .at = j, .rel = std.mem.readInt(i32, code[j + 1 ..][0..4], .little) };
    }
    return null;
}

/// `mov eax, 1`, `sub eax, reg`, then both bone buffer indexes stored.
fn flips(code: []const u8) bool {
    var i: usize = 0;
    while (i + 7 <= code.len) : (i += 1) {
        if (!std.mem.eql(u8, code[i..][0..5], &.{ 0xB8, 1, 0, 0, 0 }) or code[i + 5] != 0x2B) continue;
        const rest = code[i + 7 .. @min(code.len, i + 7 + 20)];
        var stores: [2]u32 = undefined;
        var n: usize = 0;
        var k: usize = 0;
        while (k + 6 <= rest.len and n < 2) : (k += 1) {
            // mov [reg+disp32], r32
            if (rest[k] == 0x89 and rest[k + 1] & 0xC0 == 0x80 and rest[k + 1] & 7 != 4) {
                stores[n] = std.mem.readInt(u32, rest[k + 2 ..][0..4], .little);
                n += 1;
                k += 5;
            }
        }
        if (n == 2 and (stores[0] == stores[1] + 4 or stores[1] == stores[0] + 4)) return true;
    }
    return false;
}

/// The flip in one of the first calls, like `Super::FinalizeBoneTransform()` not inlined.
fn superFlips(ue: *const Reflection, f: usize, code: []const u8) bool {
    var buf: [0x200]u8 = undefined;
    var seen: usize = 0;
    var i: usize = 0;
    while (i + 5 <= code.len and seen < most_supers) : (i += 1) {
        if (code[i] != 0xE8) continue;
        seen += 1;
        const target = follow(ue, absolute(f, i, std.mem.readInt(i32, code[i + 1 ..][0..4], .little))) orelse continue;
        const len = readCode(ue, target, &buf) orelse continue;
        if (flips(buf[0..len])) return true;
    }
    return false;
}

const testing = std.testing;

test "FinalizeBoneTransform's flip, then the call on its anim instance" {
    // Flips at +0x7e0 and +0x7e4, AnimScriptInstance at +0xab0
    const code = [_]u8{
        0x8B, 0x91, 0xE0, 0x07, 0x00, 0x00, // mov edx, [rcx+0x7e0]
        0xB8, 0x01, 0x00, 0x00, 0x00, // mov eax, 1
        0x2B, 0xC2, // sub eax, edx
        0x89, 0x91, 0xE4, 0x07, 0x00, 0x00, // mov [rcx+0x7e4], edx
        0x89, 0x81, 0xE0, 0x07, 0x00, 0x00, // mov [rcx+0x7e0], eax
        0x48, 0x8B, 0x8E, 0xB0, 0x0A, 0x00, 0x00, // mov rcx, [rsi+0xab0]
        0x48, 0x85, 0xC9, // test rcx, rcx
        0x74, 0x05, // je
        0xE8, 0xBB, 0x52, 0xE9, 0xFF, // call
    };
    try testing.expect(flips(&code));
    const call = callOnInstance(&code, 0xab0).?;
    try testing.expectEqual(37, call.at);
    try testing.expectEqual(null, callOnInstance(&code, 0xac8));
    // Without the flip it's something else that calls on it
    try testing.expect(!flips(code[25..]));
}
