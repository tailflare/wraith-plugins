//! A file the game reads from memory, as a plugin gave it in place of its own.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const io = sdk.io;
const F = @import("fdkplugin");
const Skry = wraith.Skry;

const Allocator = std.mem.Allocator;

pub fn Replaced(comptime tag: F.FalcomFdk) type {
    return struct {
        const X = @This();
        const FileStream = F.FdkPlugin.FileStream(tag);
        const Impl = F.FdkPlugin.FileStreamImpl(tag);

        base: Impl,
        a: Allocator,
        stream: *FileStream,

        /// The stream's, put back as this closes.
        was: *Impl,

        data: Skry.Blob,
        at: u64 = 0,

        var all: std.ArrayList(*X) = .empty;

        /// Over all of them.
        var lock: std.Io.Mutex = .init;

        /// `stream` reads `data` till it's closed. Takes it, unless it's out of memory.
        pub fn open(a: Allocator, stream: *FileStream, mode: i32, data: Skry.Blob) error{OutOfMemory}!void {
            const x = try a.create(X);
            errdefer a.destroy(x);
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            try all.append(a, x);
            for (all.items) |other| if (other != x and &other.base == stream.file) {
                other.leave();
                break;
            };
            x.* = .{ .base = .{ .vtbl = &Impl.Impl(Calls).vtable }, .a = a, .stream = stream, .was = stream.file, .data = data };
            stream.file = &x.base;
            stream.mode = mode;
            stream.size = data.bytes.slice().len;
        }

        /// The ones still open read nothing more.
        pub fn closeAll(a: Allocator) void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            while (all.items.len > 0) {
                const x = all.items[all.items.len - 1];
                x.stream.size = 0;
                x.leave();
            }
            all.deinit(a);
            all = .empty;
        }

        /// Under the lock. Frees it.
        fn leave(x: *X) void {
            _ = all.swapRemove(std.mem.findScalar(*X, all.items, x).?);
            x.stream.file = x.was;
            x.data.owner.drop();
            x.a.destroy(x);
        }

        fn isThere(x: *X) bool {
            return std.mem.findScalar(*X, all.items, x) != null;
        }

        fn copy(x: *X, into: *u8, size: u64, from: u64) u64 {
            const bytes = x.data.bytes.slice();
            const start: usize = @intCast(@min(from, bytes.len));
            const n: usize = @intCast(@min(size, bytes.len - start));
            @memcpy(@as([*]u8, @ptrCast(into))[0..n], bytes[start..][0..n]);
            return n;
        }

        const Calls = struct {
            fn of(calls: *Calls) *X {
                return @alignCast(@fieldParentPtr("base", @as(*Impl, @ptrCast(@alignCast(calls)))));
            }

            pub fn destroy(calls: *Calls, free: bool) void {
                const x = calls.of();
                const was = was: {
                    lock.lockUncancelable(io);
                    defer lock.unlock(io);
                    if (!x.isThere()) return;
                    const was = x.was;
                    x.leave();
                    break :was was;
                };
                was.destroy(free);
            }

            pub fn isOpen(_: *Calls) bool {
                return true;
            }

            pub fn open(calls: *Calls, path: *u8, mode: i32, share: u32) i32 {
                const x = calls.of();
                const was = was: {
                    lock.lockUncancelable(io);
                    defer lock.unlock(io);
                    if (!x.isThere()) return 1;
                    const was = x.was;
                    x.leave();
                    break :was was;
                };
                return was.open(path, mode, share);
            }

            pub fn close(calls: *Calls) i32 {
                const x = calls.of();
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                if (!x.isThere()) return 1;
                x.stream.size = 0;
                x.leave();
                return 0;
            }

            pub fn readAt(calls: *Calls, into: *u8, size: u64, from: u64) u64 {
                const x = calls.of();
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                return if (x.isThere()) x.copy(into, size, from) else 0;
            }

            pub fn read(calls: *Calls, into: *u8, size: u64) u64 {
                const x = calls.of();
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                if (!x.isThere()) return 0;
                const n = x.copy(into, size, x.at);
                x.at += n;
                return n;
            }

            pub fn write(_: *Calls, _: *u8, _: u64) u64 {
                return 0;
            }

            pub fn seek(calls: *Calls, offset: i32, from: u32) bool {
                const x = calls.of();
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                if (!x.isThere()) return false;
                const size: i64 = @intCast(x.data.bytes.slice().len);
                const start: i64 = switch (from) {
                    0 => 0,
                    1 => @intCast(x.at),
                    2 => size,
                    else => return false,
                };
                x.at = @intCast(std.math.clamp(start + offset, 0, size));
                return true;
            }

            pub fn position(calls: *Calls) i64 {
                const x = calls.of();
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                return if (x.isThere()) @intCast(x.at) else 0;
            }

            pub fn descriptor(_: *Calls) u64 {
                return 0;
            }
        };
    };
}

const tests = struct {
    test "one's read in place of the stream's file, which is back once it's closed" {
        const testing = std.testing;
        const tag: F.FalcomFdk = .Kai;
        const R = Replaced(tag);
        const Impl = F.FdkPlugin.FileStreamImpl(tag);
        var games: Impl = undefined;
        var stream: F.FdkPlugin.FileStream(tag) = .{ .file = &games };
        const text = "abcdefgh";
        for (0..2) |_| try R.open(testing.allocator, &stream, 0, .{ .bytes = .from(text), .owner = .none });
        try testing.expectEqual(1, R.all.items.len);
        try testing.expectEqual(text.len, stream.size);
        var got: [6]u8 = undefined;
        try testing.expectEqual(3, stream.file.read(&got[0], 3));
        try testing.expectEqual(3, stream.file.position());
        try testing.expect(stream.file.seek(-2, 2));
        try testing.expectEqual(2, stream.file.read(&got[0], got.len));
        try testing.expectEqualStrings("gh", got[0..2]);
        try testing.expectEqual(6, stream.file.readAt(&got[0], got.len, 1));
        try testing.expectEqualStrings("bcdefg", &got);
        try testing.expectEqual(0, stream.file.close());
        try testing.expectEqual(&games, stream.file);
        try testing.expectEqual(0, stream.size);
        R.closeAll(testing.allocator);
    }
};

test {
    _ = tests;
}
