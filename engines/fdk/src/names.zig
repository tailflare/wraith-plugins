//! Characters' names, like "Van", from the game's name table.

const std = @import("std");
const F = @import("fdkplugin");
const Fdk = F.FdkPlugin;

pub fn Names(comptime tag: F.FalcomFdk) type {
    return struct {
        /// Null till the table's loaded, and for one without a name. The table's own text.
        pub fn of(id: u32) ?[]const u8 {
            const row = (if (tag == .YsX) looked(id) else read(id)) orelse return null;
            const text = std.mem.span(@as([*:0]const u8, @ptrCast(row.name orelse return null)));
            return if (text.len > 0) text else null;
        }

        fn looked(id: u32) ?*const Fdk.NameRow {
            const holder = (Fdk.tableHolder_find() orelse return null).* orelse return null;
            if (Fdk.NameTables.find_find() == null) return null;
            return holder.names.find(id);
        }

        fn read(id: u32) ?*const Fdk.NameRow {
            const tables = (Fdk.dataTables_find(tag) orelse return null).* orelse return null;
            const table = (tables.names orelse return null).table orelse return null;
            const sections: [*]const Fdk.TableSection = @ptrCast(table.sections orelse return null);
            const s = &sections[table.section];
            const data = @intFromPtr(table.data orelse return null);
            for (0..s.count) |i| {
                const row: *const Fdk.NameRow = @ptrFromInt(data + s.offset + i * s.stride);
                if (row.id == id) return row;
            }
            return null;
        }
    };
}
