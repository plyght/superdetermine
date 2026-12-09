const std = @import("std");
const builtin = @import("builtin");
const Oid = @import("oid.zig").Oid;

pub const dir_name = "packs";
const lock_name = "lock";
const magic = "SDTPACK\x01";
const row_len = Oid.len + 16;
const footer_len = magic.len + 8 + Oid.len;
const name_len = "pack-".len + 32 + ".pck".len;
const temp_len = "tmp-".len + 32;
const snapshot_temp_prefix = "snp-";
const write_buffer_len = 1024 * 1024;

const Location = struct { offset: u64, len: u64 };
const Entry = struct {
    id: Oid,
    location: Location,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, &a.id.bytes, &b.id.bytes);
    }
};

pub fn isPackName(name: []const u8) bool {
    if (name.len != name_len or !std.mem.startsWith(u8, name, "pack-") or !std.mem.endsWith(u8, name, ".pck")) return false;
    for (name[5..37]) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub fn clearSnapshotTemps(io: std.Io, root: std.Io.Dir) !void {
    const dir = root.openDir(io, dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var deleted = false;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or entry.name.len != temp_len or
            !std.mem.startsWith(u8, entry.name, snapshot_temp_prefix)) continue;
        for (entry.name[snapshot_temp_prefix.len..]) |byte| {
            if (!std.ascii.isHex(byte)) break;
        } else {
            try dir.deleteFile(io, entry.name);
            deleted = true;
        }
    }
    if (deleted) try syncDir(io, dir);
}

fn syncFile(io: std.Io, file: std.Io.File) !void {
    if (builtin.os.tag == .macos and std.c.fcntl(file.handle, std.c.F.FULLFSYNC, @as(c_int, 0)) != -1) return;
    try file.sync(io);
}

fn syncDir(io: std.Io, dir: std.Io.Dir) !void {
    try syncFile(io, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } });
}

fn readEntry(record: *const [row_len]u8) Entry {
    return .{
        .id = .{ .bytes = record[0..Oid.len].* },
        .location = .{
            .offset = std.mem.readInt(u64, record[Oid.len..][0..8], .little),
            .len = std.mem.readInt(u64, record[Oid.len + 8 ..][0..8], .little),
        },
    };
}

fn writeEntry(entry: Entry, record: *[row_len]u8) void {
    @memcpy(record[0..Oid.len], &entry.id.bytes);
    std.mem.writeInt(u64, record[Oid.len..][0..8], entry.location.offset, .little);
    std.mem.writeInt(u64, record[Oid.len + 8 ..][0..8], entry.location.len, .little);
}

fn rowsLength(footer: *const [footer_len]u8, file_len: u64) !usize {
    if (!std.mem.eql(u8, footer[0..magic.len], magic)) return error.CorruptPack;
    const count = std.mem.readInt(u64, footer[magic.len..][0..8], .little);
    if (count == 0 or count > (file_len - footer_len) / row_len) return error.CorruptPack;
    return std.math.cast(usize, count * row_len) orelse error.CorruptPack;
}

fn validateRows(rows: []const u8, footer: *const [footer_len]u8, data_len: u64) !void {
    if (!std.mem.eql(u8, &Oid.ofBytes(rows).bytes, footer[magic.len + 8 ..])) return error.CorruptPack;
    var previous: ?Oid = null;
    var total: u64 = 0;
    for (0..rows.len / row_len) |i| {
        const entry = readEntry(rows[i * row_len ..][0..row_len]);
        const location = entry.location;
        if (location.offset > data_len or location.len > data_len - location.offset) return error.CorruptPack;
        if (location.len > data_len - total) return error.CorruptPack;
        total += location.len;
        if (previous) |id| {
            if (!std.mem.lessThan(u8, &id.bytes, &entry.id.bytes)) return error.CorruptPack;
        }
        previous = entry.id;
    }
    if (total != data_len) return error.CorruptPack;
}

fn lookupRow(rows: []const u8, id: Oid) ?Location {
    var low: usize = 0;
    var high = rows.len / row_len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const entry = readEntry(rows[mid * row_len ..][0..row_len]);
        switch (std.mem.order(u8, &id.bytes, &entry.id.bytes)) {
            .lt => high = mid,
            .gt => low = mid + 1,
            .eq => return entry.location,
        }
    }
    return null;
}

pub const BytesIndex = struct {
    data: []const u8,
    rows: []const u8,

    pub fn init(data: []const u8) !BytesIndex {
        if (data.len < footer_len) return error.CorruptPack;
        const footer = data[data.len - footer_len ..][0..footer_len];
        const rows_len = try rowsLength(footer, data.len);
        const data_len = data.len - footer_len - rows_len;
        const rows = data[data_len..][0..rows_len];
        try validateRows(rows, footer, data_len);
        return .{ .data = data[0..data_len], .rows = rows };
    }

    pub fn lookup(self: BytesIndex, id: Oid) ?[]const u8 {
        const location = lookupRow(self.rows, id) orelse return null;
        return self.data[@intCast(location.offset)..][0..@intCast(location.len)];
    }
};

pub fn lookupInBytes(pack_bytes: []const u8, id: Oid) !?[]const u8 {
    return (try BytesIndex.init(pack_bytes)).lookup(id);
}

pub const lookupBytes = lookupInBytes;

const Pack = struct {
    name: [name_len]u8,
    file: std.Io.File,
    rows: []u8,

    fn load(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: *const [name_len]u8) !Pack {
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
        errdefer file.close(io);
        const len = try file.length(io);
        if (len < footer_len) return error.CorruptPack;
        var footer: [footer_len]u8 = undefined;
        if (try file.readPositionalAll(io, &footer, len - footer_len) != footer_len) return error.CorruptPack;
        const rows_len = try rowsLength(&footer, len);
        const data_len = len - footer_len - rows_len;
        const rows = try alloc.alloc(u8, rows_len);
        errdefer alloc.free(rows);
        if (try file.readPositionalAll(io, rows, data_len) != rows.len) return error.CorruptPack;
        try validateRows(rows, &footer, data_len);
        return .{ .name = name.*, .file = file, .rows = rows };
    }

    fn deinit(self: Pack, alloc: std.mem.Allocator, io: std.Io) void {
        alloc.free(self.rows);
        self.file.close(io);
    }

    fn lessThan(_: void, lhs: Pack, rhs: Pack) bool {
        return std.mem.lessThan(u8, &lhs.name, &rhs.name);
    }
};

const Match = struct { location: Location, file: std.Io.File };

fn readSlice(alloc: std.mem.Allocator, io: std.Io, match: Match) ![]u8 {
    const len = std.math.cast(usize, match.location.len) orelse return error.CorruptPack;
    const data = try alloc.alloc(u8, len);
    errdefer alloc.free(data);
    if (try match.file.readPositionalAll(io, data, match.location.offset) != len) return error.CorruptPack;
    return data;
}

fn findInPacks(packs: []const Pack, id: Oid) ?Match {
    for (packs) |pack| {
        if (lookupRow(pack.rows, id)) |location| return .{ .location = location, .file = pack.file };
    }
    return null;
}

const Inventory = struct {
    refs: std.atomic.Value(usize) = .init(1),
    alloc: std.mem.Allocator,
    io: std.Io,
    packs: []Pack,

    fn retain(self: *Inventory) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Inventory) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        for (self.packs) |pack| pack.deinit(self.alloc, self.io);
        self.alloc.free(self.packs);
        self.alloc.destroy(self);
    }
};

pub const ReadView = struct {
    io: std.Io,
    inventory: ?*Inventory,

    pub fn deinit(self: ReadView) void {
        if (self.inventory) |inventory| inventory.release();
    }

    pub fn contains(self: ReadView, id: Oid) bool {
        const inventory = self.inventory orelse return false;
        return findInPacks(inventory.packs, id) != null;
    }

    pub fn lookup(self: ReadView, alloc: std.mem.Allocator, id: Oid) !?[]u8 {
        const inventory = self.inventory orelse return null;
        const match = findInPacks(inventory.packs, id) orelse return null;
        return try readSlice(alloc, self.io, match);
    }
};

pub const Reader = struct {
    const Stamp = struct {
        inode: std.Io.File.INode,
        mtime: i96,
        ctime: i96,
        size: u64,

        fn of(stat: std.Io.Dir.Stat) Stamp {
            return .{ .inode = stat.inode, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds, .size = stat.size };
        }
    };

    alloc: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    inventory: ?*Inventory = null,
    loaded: bool = false,
    stamp: ?Stamp = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir) Reader {
        return .{ .alloc = alloc, .io = io, .root = root };
    }

    pub fn deinit(self: *Reader) void {
        self.invalidate();
    }

    pub fn invalidate(self: *Reader) void {
        if (self.inventory) |inventory| inventory.release();
        self.inventory = null;
        self.loaded = false;
        self.stamp = null;
    }

    fn packList(self: *const Reader) []const Pack {
        const inventory = self.inventory orelse return &.{};
        return inventory.packs;
    }

    fn inventoryMatches(self: *const Reader, dir: std.Io.Dir) !bool {
        const packs = self.packList();
        var count: usize = 0;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or !isPackName(entry.name)) continue;
            const found = std.sort.binarySearch(Pack, packs, entry.name, struct {
                fn compare(name: []const u8, pack: Pack) std.math.Order {
                    return std.mem.order(u8, name, &pack.name);
                }
            }.compare);
            if (found == null) return false;
            count += 1;
        }
        return count == packs.len;
    }

    fn loadInDir(self: *Reader, dir: std.Io.Dir, stamp: Stamp) !void {
        var packs: std.ArrayList(Pack) = .empty;
        errdefer {
            for (packs.items) |pack| pack.deinit(self.alloc, self.io);
            packs.deinit(self.alloc);
        }
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or !isPackName(entry.name)) continue;
            const pack = try Pack.load(self.alloc, self.io, dir, entry.name[0..name_len]);
            errdefer pack.deinit(self.alloc, self.io);
            try packs.append(self.alloc, pack);
        }
        std.mem.sort(Pack, packs.items, {}, Pack.lessThan);
        const next: ?*Inventory = if (packs.items.len == 0) null else init: {
            const inventory = try self.alloc.create(Inventory);
            errdefer self.alloc.destroy(inventory);
            inventory.* = .{ .alloc = self.alloc, .io = self.io, .packs = try packs.toOwnedSlice(self.alloc) };
            break :init inventory;
        };
        if (self.inventory) |previous| previous.release();
        self.inventory = next;
        self.loaded = true;
        self.stamp = stamp;
    }

    fn load(self: *Reader) !void {
        if (self.loaded) return;
        _ = try self.refresh(.force);
    }

    pub fn refresh(self: *Reader, mode: enum { changed, force }) !bool {
        if (mode == .changed and self.loaded) {
            const stat = self.root.statFile(self.io, dir_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            const current = if (stat) |s| Stamp.of(s) else null;
            if (std.meta.eql(self.stamp, current)) return false;
        }
        const dir = self.root.openDir(self.io, dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                const had_packs = self.inventory != null;
                self.invalidate();
                self.loaded = true;
                return had_packs;
            },
            else => return err,
        };
        defer dir.close(self.io);
        const lock: ?std.Io.File = dir.openFile(self.io, lock_name, .{ .lock = .shared, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (lock) |file| file.close(self.io);
        const stamp = Stamp.of(try dir.stat(self.io));
        if (self.loaded and try self.inventoryMatches(dir)) {
            self.stamp = stamp;
            return false;
        }
        try self.loadInDir(dir, stamp);
        return true;
    }

    fn find(self: *Reader, id: Oid) !?Match {
        try self.load();
        return findInPacks(self.packList(), id);
    }

    pub fn view(self: *Reader) !ReadView {
        try self.load();
        if (self.inventory) |inventory| inventory.retain();
        return .{ .io = self.io, .inventory = self.inventory };
    }

    pub fn contains(self: *Reader, id: Oid) !bool {
        return (try self.find(id)) != null;
    }

    pub fn size(self: *Reader, id: Oid) !?u64 {
        const match = (try self.find(id)) orelse return null;
        return match.location.len;
    }

    pub fn lookup(self: *Reader, id: Oid) !?[]u8 {
        const match = (try self.find(id)) orelse return null;
        return try readSlice(self.alloc, self.io, match);
    }

    pub fn hasPrefix(self: *Reader, id: Oid, prefix: []const u8) !bool {
        const match = (try self.find(id)) orelse return false;
        if (match.location.len < prefix.len) return false;
        var stack: [128]u8 = undefined;
        const buffer = if (prefix.len <= stack.len) stack[0..prefix.len] else try self.alloc.alloc(u8, prefix.len);
        defer if (prefix.len > stack.len) self.alloc.free(buffer);
        if (try match.file.readPositionalAll(self.io, buffer, match.location.offset) != buffer.len) return error.CorruptPack;
        return std.mem.eql(u8, buffer, prefix);
    }

    pub fn appendIds(self: *Reader, ids: *std.ArrayList(Oid)) !void {
        try self.load();
        for (self.packList()) |pack| {
            const count = pack.rows.len / row_len;
            try ids.ensureUnusedCapacity(self.alloc, count);
            for (0..count) |i| ids.appendAssumeCapacity(readEntry(pack.rows[i * row_len ..][0..row_len]).id);
        }
    }
};

pub const Writer = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: [name_len]u8,
    tmp: [temp_len]u8,
    file_writer: std.Io.File.Writer,
    entries: std.AutoHashMapUnmanaged([Oid.len]u8, Location) = .empty,
    published: bool = false,
    failed: bool = false,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Writer {
        return try initWithTempPrefix(alloc, io, root, "tmp-");
    }

    pub fn initSnapshot(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Writer {
        return try initWithTempPrefix(alloc, io, root, snapshot_temp_prefix);
    }

    fn initWithTempPrefix(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir, prefix: *const [4]u8) !Writer {
        if (root.createDir(io, dir_name, .default_dir)) {
            const parent = try root.openDir(io, ".", .{ .iterate = true });
            defer parent.close(io);
            try syncDir(io, parent);
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        }
        return inDir(alloc, io, root, prefix);
    }

    fn inDir(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir, prefix: *const [4]u8) !Writer {
        const dir = try root.openDir(io, dir_name, .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(io);
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const hex = std.fmt.bytesToHex(random, .lower);
        var name: [name_len]u8 = undefined;
        var tmp: [temp_len]u8 = undefined;
        _ = try std.fmt.bufPrint(&name, "pack-{s}.pck", .{&hex});
        _ = try std.fmt.bufPrint(&tmp, "{s}{s}", .{ prefix, &hex });
        const file = try dir.createFile(io, &tmp, .{ .read = true, .exclusive = true });
        errdefer {
            file.close(io);
            dir.deleteFile(io, &tmp) catch {};
        }
        const buffer = try alloc.alloc(u8, write_buffer_len);
        return .{
            .alloc = alloc,
            .io = io,
            .dir = dir,
            .name = name,
            .tmp = tmp,
            .file_writer = file.writer(io, buffer),
        };
    }

    pub fn deinit(self: *Writer) void {
        self.file_writer.file.close(self.io);
        if (!self.published) self.dir.deleteFile(self.io, &self.tmp) catch {};
        self.dir.close(self.io);
        self.alloc.free(self.file_writer.interface.buffer);
        self.entries.deinit(self.alloc);
    }

    pub fn contains(self: *const Writer, id: Oid) bool {
        return self.entries.contains(id.bytes);
    }

    pub fn objectCount(self: *const Writer) usize {
        return self.entries.count();
    }

    pub fn storedBytes(self: *const Writer) u64 {
        return self.file_writer.logicalPos();
    }

    pub fn put(self: *Writer, id: Oid, stored: []const u8) !void {
        if (self.failed or self.published) return error.InvalidPackWriter;
        if (self.contains(id)) return;
        try self.entries.ensureUnusedCapacity(self.alloc, 1);
        const offset = self.file_writer.logicalPos();
        _ = try std.math.add(u64, offset, stored.len);
        self.file_writer.interface.writeAll(stored) catch |err| {
            self.failed = true;
            return self.file_writer.err orelse err;
        };
        self.entries.putAssumeCapacity(id.bytes, .{ .offset = offset, .len = stored.len });
    }

    pub fn lookup(self: *Writer, id: Oid) !?[]u8 {
        if (self.failed) return error.InvalidPackWriter;
        const location = self.entries.get(id.bytes) orelse return null;
        const file_pos = self.file_writer.pos;
        if (location.offset >= file_pos) {
            const data = self.file_writer.interface.buffered();
            const off: usize = @intCast(location.offset - file_pos);
            return try self.alloc.dupe(u8, data[off..][0..@intCast(location.len)]);
        }
        if (location.len > file_pos - location.offset) {
            self.file_writer.interface.flush() catch |err| {
                self.failed = true;
                return self.file_writer.err orelse err;
            };
        }
        return try readSlice(self.alloc, self.io, .{ .location = location, .file = self.file_writer.file });
    }

    pub fn finish(self: *Writer) !void {
        const lock = try self.dir.createFile(self.io, lock_name, .{ .truncate = false, .lock = .exclusive });
        defer lock.close(self.io);
        try self.publish();
    }

    fn publish(self: *Writer) !void {
        if (self.failed or self.published) return error.InvalidPackWriter;
        if (self.entries.count() == 0) {
            try self.dir.deleteFile(self.io, &self.tmp);
            self.published = true;
            return;
        }
        const entries = try self.alloc.alloc(Entry, self.entries.count());
        defer self.alloc.free(entries);
        var it = self.entries.iterator();
        for (entries) |*entry| {
            const pair = it.next().?;
            entry.* = .{ .id = .{ .bytes = pair.key_ptr.* }, .location = pair.value_ptr.* };
        }
        std.mem.sort(Entry, entries, {}, Entry.lessThan);

        const index = try self.alloc.alloc(u8, try std.math.mul(usize, row_len, entries.len));
        defer self.alloc.free(index);
        for (entries, 0..) |entry, i| writeEntry(entry, index[i * row_len ..][0..row_len]);
        errdefer self.failed = true;
        var footer: [footer_len]u8 = undefined;
        @memcpy(footer[0..magic.len], magic);
        std.mem.writeInt(u64, footer[magic.len..][0..8], entries.len, .little);
        @memcpy(footer[magic.len + 8 ..], &Oid.ofBytes(index).bytes);
        self.file_writer.interface.writeAll(index) catch |err| return self.file_writer.err orelse err;
        self.file_writer.interface.writeAll(&footer) catch |err| return self.file_writer.err orelse err;
        self.file_writer.interface.flush() catch |err| return self.file_writer.err orelse err;
        try syncFile(self.io, self.file_writer.file);
        try self.dir.renamePreserve(&self.tmp, self.dir, &self.name, self.io);
        self.published = true;
        try syncDir(self.io, self.dir);
    }
};

pub const Stats = struct {
    kept: usize = 0,
    swept: usize = 0,
    bytes_freed: u64 = 0,
};

fn measurePack(pack: Pack, retained: anytype) Stats {
    var stats: Stats = .{};
    for (0..pack.rows.len / row_len) |i| {
        const entry = readEntry(pack.rows[i * row_len ..][0..row_len]);
        if (retained.contains(entry.id.bytes)) {
            stats.kept += 1;
        } else {
            stats.swept += 1;
            stats.bytes_freed += entry.location.len + row_len;
        }
    }
    if (stats.kept == 0) stats.bytes_freed += footer_len;
    return stats;
}

fn addStats(total: *Stats, stats: Stats) void {
    total.kept += stats.kept;
    total.swept += stats.swept;
    total.bytes_freed += stats.bytes_freed;
}

pub fn measure(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir, retained: anytype) !Stats {
    var reader = Reader.init(alloc, io, root);
    defer reader.deinit();
    try reader.load();
    var total: Stats = .{};
    for (reader.packList()) |pack| addStats(&total, measurePack(pack, retained));
    return total;
}

pub fn compact(alloc: std.mem.Allocator, io: std.Io, root: std.Io.Dir, retained: anytype) !Stats {
    const dir = root.openDir(io, dir_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(io);
    const lock = try dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    var reader = Reader.init(alloc, io, root);
    defer reader.deinit();
    try reader.loadInDir(dir, Reader.Stamp.of(try dir.stat(io)));

    var total: Stats = .{};
    for (reader.packList()) |pack| {
        const stats = measurePack(pack, retained);
        addStats(&total, stats);
        if (stats.swept == 0) continue;
        if (stats.kept != 0) {
            var writer = try Writer.inDir(alloc, io, root, "tmp-");
            defer writer.deinit();
            for (0..pack.rows.len / row_len) |i| {
                const entry = readEntry(pack.rows[i * row_len ..][0..row_len]);
                if (!retained.contains(entry.id.bytes)) continue;
                const bytes = try readSlice(alloc, io, .{ .location = entry.location, .file = pack.file });
                defer alloc.free(bytes);
                try writer.put(entry.id, bytes);
            }
            try writer.publish();
        }
        try dir.deleteFile(io, &pack.name);
        try syncDir(io, dir);
    }
    return total;
}

test "native pack values publish atomically and compact by object id" {
    const t = std.testing;
    const io = t.io;
    const alloc = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const first = Oid.ofBytes("a logical blob");
    const second = Oid.ofBytes("another object");
    const third = Oid.ofBytes("");

    var reader = Reader.init(alloc, io, tmp.dir);
    defer reader.deinit();
    {
        var writer = try Writer.init(alloc, io, tmp.dir);
        defer writer.deinit();
        try writer.put(second, "raw second");
        try writer.put(first, "encoded first");
        try writer.put(first, "duplicate ignored");
        try writer.put(third, "");
        try t.expect(!try reader.contains(first));
        const pending = (try writer.lookup(first)).?;
        defer alloc.free(pending);
        try t.expectEqualStrings("encoded first", pending);
        try writer.finish();
    }
    reader.invalidate();
    try t.expect(try reader.hasPrefix(first, "encoded"));
    try t.expect(!try reader.hasPrefix(first, "raw"));
    try t.expectEqual(@as(?u64, 13), try reader.size(first));
    var ids: std.ArrayList(Oid) = .empty;
    defer ids.deinit(alloc);
    try reader.appendIds(&ids);
    try t.expectEqual(3, ids.items.len);

    var retained = std.AutoHashMap([Oid.len]u8, void).init(alloc);
    defer retained.deinit();
    try retained.put(second.bytes, {});
    try t.expectEqual(2, (try measure(alloc, io, tmp.dir, &retained)).swept);
    try t.expectEqual(2, (try compact(alloc, io, tmp.dir, &retained)).swept);
    const old = (try reader.lookup(first)).?;
    defer alloc.free(old);
    try t.expectEqualStrings("encoded first", old);
    reader.invalidate();
    try t.expect(!try reader.contains(first));
    try t.expect(!try reader.contains(third));
    const kept = (try reader.lookup(second)).?;
    defer alloc.free(kept);
    try t.expectEqualStrings("raw second", kept);

    const pack = reader.packList()[0];
    const bytes = try alloc.alloc(u8, @intCast(try pack.file.length(io)));
    defer alloc.free(bytes);
    try t.expectEqual(bytes.len, try pack.file.readPositionalAll(io, bytes, 0));
    try t.expectEqualStrings("raw second", (try lookupInBytes(bytes, second)).?);
    bytes[bytes.len - 1] ^= 1;
    try t.expectError(error.CorruptPack, BytesIndex.init(bytes));
}
