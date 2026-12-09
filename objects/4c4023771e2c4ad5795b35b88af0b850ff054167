const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const oid = @import("oid.zig");
const Oid = oid.Oid;

/// superdetermine's object model. Everything is content-addressed: an object's Oid is
/// the BLAKE3 hash of its canonical encoding (which begins with a type tag, so
/// hashes are domain-separated across object kinds).
///
/// Object graph:
///   chunk  -> raw bytes (stored directly; Oid = hash of the bytes, no tag)
///   blob   -> ordered manifest of chunk Oids = one file's content
///   tree   -> flat list of (mode, path, blob Oid) = a directory snapshot
///   change -> tree Oid + parents + author/time + stable change-id (= a commit)
pub const Kind = enum(u8) {
    blob = 'B',
    tree = 'T',
    directory = 'R',
    change = 'C',
};

pub const ChangeId = [16]u8;

pub const Mode = enum(u32) {
    regular = 0o100644,
    executable = 0o100755,
    symlink = 0o120000,
    gitlink = 0o160000,
    sealed = 0o100600,
    _,
};

pub const Blob = struct {
    const header_len = 1 + @sizeOf(u64) + @sizeOf(u32);
    pub const single_chunk_encoded_len = header_len + Oid.len;

    total_size: u64,
    chunks: []const Oid,

    pub fn encode(self: Blob, alloc: std.mem.Allocator) ![]u8 {
        return self.encodeInto(try alloc.alloc(u8, header_len + self.chunks.len * Oid.len));
    }

    pub fn encodeInto(self: Blob, buffer: []u8) []u8 {
        const bytes = buffer[0 .. header_len + self.chunks.len * Oid.len];
        bytes[0] = @backingInt(Kind.blob);
        std.mem.writeInt(u64, bytes[1..][0..@sizeOf(u64)], self.total_size, .big);
        std.mem.writeInt(u32, bytes[header_len - @sizeOf(u32) ..][0..@sizeOf(u32)], @intCast(self.chunks.len), .big);
        const payload = bytes[header_len..];
        for (self.chunks, 0..) |chunk, i| {
            @memcpy(payload[i * Oid.len ..][0..Oid.len], &chunk.bytes);
        }
        return bytes;
    }

    /// Decodes into memory owned by `alloc` (the chunk slice). Free with
    /// `alloc.free(blob.chunks)`.
    pub fn decode(alloc: std.mem.Allocator, data: []const u8) !Blob {
        var r = Reader.init(data);
        try r.expectTag(.blob);
        const total = try r.takeU64();
        const n = try r.takeU32();
        const chunks = try alloc.alloc(Oid, n);
        errdefer alloc.free(chunks);
        for (chunks) |*c| c.* = try r.oid();
        return .{ .total_size = total, .chunks = chunks };
    }
};

pub const TreeEntry = struct {
    mode: Mode,
    /// path is relative to the repo root, forward-slash separated.
    path: []const u8,
    blob: Oid,
};

pub const Tree = struct {
    entries: []const TreeEntry,

    /// Caller must ensure entries are sorted by path (use `lessThan`).
    pub fn encode(self: Tree, alloc: std.mem.Allocator) ![]u8 {
        const header_len = 1 + @sizeOf(u32);
        const entry_header_len = @sizeOf(u32) + Oid.len + @sizeOf(u16);
        var size = header_len + self.entries.len * entry_header_len;
        for (self.entries) |e| size += e.path.len;

        const bytes = try alloc.alloc(u8, size);
        bytes[0] = @backingInt(Kind.tree);
        std.mem.writeInt(u32, bytes[1..header_len], @intCast(self.entries.len), .big);
        var remaining = bytes[header_len..];
        for (self.entries) |e| {
            std.mem.writeInt(u32, remaining[0..@sizeOf(u32)], @backingInt(e.mode), .big);
            @memcpy(remaining[@sizeOf(u32)..][0..Oid.len], &e.blob.bytes);
            std.mem.writeInt(u16, remaining[entry_header_len - @sizeOf(u16) ..][0..@sizeOf(u16)], @intCast(e.path.len), .big);
            @memcpy(remaining[entry_header_len..][0..e.path.len], e.path);
            remaining = remaining[entry_header_len + e.path.len ..];
        }
        return bytes;
    }

    /// Decodes into memory owned by `alloc`. Free with `freeTree`.
    pub fn decode(alloc: std.mem.Allocator, data: []const u8) !Tree {
        var r = Reader.init(data);
        try r.expectTag(.tree);
        const n = try r.takeU32();
        const entries = try alloc.alloc(TreeEntry, n);
        errdefer alloc.free(entries);
        for (entries) |*e| {
            e.mode = @fromBackingInt(@intCast(try r.takeU32()));
            e.blob = try r.oid();
            const plen = try r.takeU16();
            e.path = try alloc.dupe(u8, try r.slice(plen));
        }
        return .{ .entries = entries };
    }

    pub fn lessThan(_: void, a: TreeEntry, b: TreeEntry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub fn freeTree(alloc: std.mem.Allocator, tree: Tree) void {
    for (tree.entries) |e| alloc.free(e.path);
    alloc.free(tree.entries);
}

pub const Directory = struct {
    const directory_mode = 0o040000;
    const entry_header_len = @sizeOf(u32) + Oid.len + @sizeOf(u16);

    pub const Entry = struct {
        name: []const u8,
        mode: ?Mode,
        id: Oid,

        pub fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };

    pub fn isEncoding(data: []const u8) bool {
        return data.len != 0 and data[0] == @backingInt(Kind.directory);
    }

    const BuildFrame = struct {
        prefix: []const u8,
        entries: std.ArrayList(Entry) = .empty,

        fn finish(self: BuildFrame, emit: anytype) !Oid {
            std.mem.sort(Entry, self.entries.items, {}, Entry.lessThan);
            return emit.writeDirectory(self.entries.items);
        }
    };

    pub fn build(alloc: std.mem.Allocator, tree: Tree, emit: anytype) !Oid {
        var frames: std.ArrayList(BuildFrame) = .empty;
        defer {
            for (frames.items) |*frame| frame.entries.deinit(alloc);
            frames.deinit(alloc);
        }
        try frames.append(alloc, .{ .prefix = "" });
        var previous: ?[]const u8 = null;
        for (tree.entries) |file| {
            if (file.path.len > std.math.maxInt(u16)) return error.InvalidDirectoryName;
            if (previous) |p| if (!std.mem.lessThan(u8, p, file.path)) return error.UnorderedDirectory;
            previous = file.path;
            while (!std.mem.startsWith(u8, file.path, frames.items[frames.items.len - 1].prefix)) {
                try finishChild(alloc, &frames, emit);
            }
            var start = frames.items[frames.items.len - 1].prefix.len;
            while (std.mem.indexOfScalarPos(u8, file.path, start, '/')) |slash| {
                try validateName(null, file.path[start..slash]);
                start = slash + 1;
                try frames.append(alloc, .{ .prefix = file.path[0..start] });
            }
            try frames.items[frames.items.len - 1].entries.append(alloc, .{ .name = file.path[start..], .mode = file.mode, .id = file.blob });
        }
        while (frames.items.len > 1) try finishChild(alloc, &frames, emit);
        return frames.items[0].finish(emit);
    }

    fn finishChild(alloc: std.mem.Allocator, frames: *std.ArrayList(BuildFrame), emit: anytype) !void {
        var child = frames.pop().?;
        defer child.entries.deinit(alloc);
        const parent = &frames.items[frames.items.len - 1];
        try parent.entries.append(alloc, .{
            .name = child.prefix[parent.prefix.len .. child.prefix.len - 1],
            .mode = null,
            .id = try child.finish(emit),
        });
    }

    pub fn treeOid(alloc: std.mem.Allocator, tree: Tree) !Oid {
        const Hasher = struct {
            alloc: std.mem.Allocator,

            fn writeDirectory(self: @This(), entries: []const Entry) !Oid {
                const bytes = try encode(self.alloc, entries);
                defer self.alloc.free(bytes);
                return Oid.ofBytes(bytes);
            }
        };
        return build(alloc, tree, Hasher{ .alloc = alloc });
    }

    pub fn encode(alloc: std.mem.Allocator, entries: []const Entry) ![]u8 {
        var w = Writer.init(alloc);
        errdefer w.deinit();
        try w.byte(@backingInt(Kind.directory));
        try w.putU32(std.math.cast(u32, entries.len) orelse return error.TooManyEntries);
        var previous: ?[]const u8 = null;
        for (entries) |entry| {
            try validateName(previous, entry.name);
            const mode = if (entry.mode) |mode| @backingInt(mode) else directory_mode;
            if (entry.mode != null and mode == directory_mode) return error.InvalidDirectoryMode;
            try w.putU32(mode);
            try w.oid(entry.id);
            try w.putU16(std.math.cast(u16, entry.name.len) orelse return error.InvalidDirectoryName);
            try w.bytes(entry.name);
            previous = entry.name;
        }
        return w.finish();
    }

    pub const Iterator = struct {
        reader: Reader,
        remaining: u32,
        previous: ?[]const u8 = null,

        pub fn init(data: []const u8) !Iterator {
            var reader = Reader.init(data);
            try reader.expectTag(.directory);
            const count = try reader.takeU32();
            if (count > (data.len - reader.pos) / (entry_header_len + 1)) return error.Truncated;
            return .{ .reader = reader, .remaining = count };
        }

        pub fn next(self: *Iterator) !?Entry {
            if (self.remaining == 0) {
                if (self.reader.pos != self.reader.data.len) return error.TrailingDirectoryData;
                return null;
            }
            const mode = try self.reader.takeU32();
            const id = try self.reader.oid();
            const len = try self.reader.takeU16();
            const name = try self.reader.slice(len);
            try validateName(self.previous, name);
            self.previous = name;
            self.remaining -= 1;
            return .{
                .name = name,
                .mode = if (mode == directory_mode) null else @fromBackingInt(mode),
                .id = id,
            };
        }
    };

    pub fn flatten(alloc: std.mem.Allocator, root: []const u8, loader: anytype) !Tree {
        const Frame = struct {
            iterator: Iterator,
            data: ?[]const u8,
            prefix_len: usize,
        };
        var frames: std.ArrayList(Frame) = .empty;
        defer {
            for (frames.items) |frame| if (frame.data) |data| alloc.free(data);
            frames.deinit(alloc);
        }
        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(alloc);
        var entries: std.ArrayList(TreeEntry) = .empty;
        errdefer {
            for (entries.items) |entry| alloc.free(entry.path);
            entries.deinit(alloc);
        }
        try frames.append(alloc, .{ .iterator = try Iterator.init(root), .data = null, .prefix_len = 0 });
        while (frames.items.len != 0) {
            const frame = &frames.items[frames.items.len - 1];
            const entry = (try frame.iterator.next()) orelse {
                const finished = frames.pop().?;
                if (finished.data) |data| alloc.free(data);
                continue;
            };
            prefix.shrinkRetainingCapacity(frame.prefix_len);
            if (entry.name.len > std.math.maxInt(u16) - prefix.items.len) return error.InvalidDirectoryName;
            try prefix.appendSlice(alloc, entry.name);
            if (entry.mode) |mode| {
                const path = try alloc.dupe(u8, prefix.items);
                errdefer alloc.free(path);
                try entries.append(alloc, .{ .mode = mode, .path = path, .blob = entry.id });
                continue;
            }
            if (prefix.items.len == std.math.maxInt(u16)) return error.InvalidDirectoryName;
            try prefix.append(alloc, '/');
            const data = try loader.readDirectory(entry.id);
            errdefer alloc.free(data);
            if (!Oid.ofBytes(data).eql(entry.id)) return error.InvalidDirectoryReference;
            try frames.append(alloc, .{
                .iterator = try Iterator.init(data),
                .data = data,
                .prefix_len = prefix.items.len,
            });
        }
        if (!std.sort.isSorted(TreeEntry, entries.items, {}, Tree.lessThan)) {
            std.mem.sort(TreeEntry, entries.items, {}, Tree.lessThan);
        }
        return .{ .entries = try entries.toOwnedSlice(alloc) };
    }

    fn validateName(previous: ?[]const u8, name: []const u8) !void {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            std.mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidDirectoryName;
        if (previous) |prior| {
            if (!std.mem.lessThan(u8, prior, name)) return error.UnorderedDirectory;
        }
    }
};

test "native directory records canonically encode file and child edges" {
    const t = std.testing;
    const entries: []const Directory.Entry = &.{
        .{ .name = "assets", .mode = null, .id = Oid.ofBytes("nested directory") },
        .{ .name = "external", .mode = .gitlink, .id = Oid.ofBytes("linked commit") },
    };
    const encoded = try Directory.encode(t.allocator, entries);
    defer t.allocator.free(encoded);
    try t.expect(Directory.isEncoding(encoded));
    var entries_iter = try Directory.Iterator.init(encoded);
    for (entries) |expected| {
        const actual = (try entries_iter.next()).?;
        try t.expectEqualStrings(expected.name, actual.name);
        try t.expectEqual(expected.mode, actual.mode);
        try t.expect(actual.id.eql(expected.id));
    }
    try t.expectEqual(@as(?Directory.Entry, null), try entries_iter.next());
    try t.expectError(error.UnorderedDirectory, Directory.encode(t.allocator, &.{ entries[1], entries[0] }));
    try t.expectError(error.InvalidDirectoryName, Directory.encode(t.allocator, &.{.{ .name = "../outside", .mode = .regular, .id = Oid.zero() }}));
    var truncated = try Directory.Iterator.init(encoded[0 .. encoded.len - 1]);
    _ = try truncated.next();
    try t.expectError(error.Truncated, truncated.next());
}

test "flat paths hash to the same canonical nested directory records" {
    const t = std.testing;
    const a = Oid.ofBytes("submodule");
    const b = Oid.ofBytes("symlink");
    const child = try Directory.encode(t.allocator, &.{.{ .name = "leaf", .mode = .symlink, .id = b }});
    defer t.allocator.free(child);
    const root = try Directory.encode(t.allocator, &.{
        .{ .name = "nested", .mode = null, .id = Oid.ofBytes(child) },
        .{ .name = "nested-before", .mode = .gitlink, .id = a },
    });
    defer t.allocator.free(root);
    const entries: []const TreeEntry = &.{
        .{ .path = "nested-before", .mode = .gitlink, .blob = a },
        .{ .path = "nested/leaf", .mode = .symlink, .blob = b },
    };
    try t.expect(Oid.ofBytes(root).eql(try Directory.treeOid(t.allocator, .{ .entries = entries })));
}

pub const Change = struct {
    tree: Oid,
    parents: []const Oid,
    change_id: ChangeId,
    /// Unix seconds + timezone offset in minutes.
    timestamp: i64,
    tz_offset_min: i32,
    author: []const u8,
    message: []const u8,

    pub fn encode(self: Change, alloc: std.mem.Allocator) ![]u8 {
        var w = Writer.init(alloc);
        errdefer w.deinit();
        try w.byte(@backingInt(Kind.change));
        try w.oid(self.tree);
        try w.putU32(@intCast(self.parents.len));
        for (self.parents) |p| try w.oid(p);
        try w.bytes(&self.change_id);
        try w.putU64(@bitCast(self.timestamp));
        try w.putU32(@bitCast(self.tz_offset_min));
        try w.putU16(@intCast(self.author.len));
        try w.bytes(self.author);
        try w.putU32(@intCast(self.message.len));
        try w.bytes(self.message);
        return w.finish();
    }

    /// Decodes into memory owned by `alloc`. Free with `freeChange`.
    pub fn decode(alloc: std.mem.Allocator, data: []const u8) !Change {
        var r = Reader.init(data);
        try r.expectTag(.change);
        const tree = try r.oid();
        const np = try r.takeU32();
        const parents = try alloc.alloc(Oid, np);
        errdefer alloc.free(parents);
        for (parents) |*p| p.* = try r.oid();
        var change_id: ChangeId = undefined;
        @memcpy(&change_id, try r.slice(16));
        const ts: i64 = @bitCast(try r.takeU64());
        const tz: i32 = @bitCast(try r.takeU32());
        const alen = try r.takeU16();
        const author = try alloc.dupe(u8, try r.slice(alen));
        errdefer alloc.free(author);
        const mlen = try r.takeU32();
        const message = try alloc.dupe(u8, try r.slice(mlen));
        return .{
            .tree = tree,
            .parents = parents,
            .change_id = change_id,
            .timestamp = ts,
            .tz_offset_min = tz,
            .author = author,
            .message = message,
        };
    }
};

pub fn freeChange(alloc: std.mem.Allocator, change: Change) void {
    alloc.free(change.parents);
    alloc.free(change.author);
    alloc.free(change.message);
}

// --- tiny binary encode/decode helpers (big-endian, self-describing lengths) ---

const Writer = struct {
    list: std.ArrayList(u8),
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) Writer {
        return .{ .list = .empty, .alloc = alloc };
    }
    fn deinit(self: *Writer) void {
        self.list.deinit(self.alloc);
    }
    fn byte(self: *Writer, b: u8) !void {
        try self.list.append(self.alloc, b);
    }
    fn bytes(self: *Writer, b: []const u8) !void {
        try self.list.appendSlice(self.alloc, b);
    }
    fn putU16(self: *Writer, v: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, v, .big);
        try self.bytes(&buf);
    }
    fn putU32(self: *Writer, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .big);
        try self.bytes(&buf);
    }
    fn putU64(self: *Writer, v: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .big);
        try self.bytes(&buf);
    }
    fn oid(self: *Writer, o: Oid) !void {
        try self.bytes(&o.bytes);
    }
    fn finish(self: *Writer) ![]u8 {
        return self.list.toOwnedSlice(self.alloc);
    }
};

const Reader = struct {
    data: []const u8,
    pos: usize,

    fn init(data: []const u8) Reader {
        return .{ .data = data, .pos = 0 };
    }
    fn slice(self: *Reader, n: usize) ![]const u8 {
        if (self.pos + n > self.data.len) return error.Truncated;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn expectTag(self: *Reader, kind: Kind) !void {
        const b = try self.slice(1);
        if (b[0] != @backingInt(kind)) return error.WrongKind;
    }
    fn takeU16(self: *Reader) !u16 {
        return std.mem.readInt(u16, (try self.slice(2))[0..2], .big);
    }
    fn takeU32(self: *Reader) !u32 {
        return std.mem.readInt(u32, (try self.slice(4))[0..4], .big);
    }
    fn takeU64(self: *Reader) !u64 {
        return std.mem.readInt(u64, (try self.slice(8))[0..8], .big);
    }
    fn oid(self: *Reader) !Oid {
        var o: Oid = undefined;
        @memcpy(&o.bytes, try self.slice(Oid.len));
        return o;
    }
};

test "blob roundtrip" {
    const alloc = std.testing.allocator;
    const chunks = [_]Oid{ .{ .bytes = @splat(0) }, .{ .bytes = @splat(1) } };
    const blob = Blob{ .total_size = 123, .chunks = &chunks };
    const enc = try blob.encode(alloc);
    defer alloc.free(enc);
    const expected = "B\x00\x00\x00\x00\x00\x00\x00\x7b\x00\x00\x00\x02" ++
        (repeat("\x00", Oid.len)) ++ (repeat("\x01", Oid.len));
    try std.testing.expectEqualSlices(u8, expected, enc);
    const dec = try Blob.decode(alloc, enc);
    defer alloc.free(dec.chunks);
    try std.testing.expectEqual(@as(u64, 123), dec.total_size);
    try std.testing.expectEqual(@as(usize, 2), dec.chunks.len);
    try std.testing.expect(dec.chunks[0].eql(chunks[0]));
}

test "tree roundtrip" {
    const alloc = std.testing.allocator;
    const entries = [_]TreeEntry{
        .{ .mode = .regular, .path = "a.txt", .blob = .{ .bytes = @splat(0) } },
        .{ .mode = .executable, .path = "bin/run", .blob = .{ .bytes = @splat(1) } },
    };
    const tree = Tree{ .entries = &entries };
    const enc = try tree.encode(alloc);
    defer alloc.free(enc);
    const expected = "T\x00\x00\x00\x02" ++
        "\x00\x00\x81\xa4" ++ (repeat("\x00", Oid.len)) ++ "\x00\x05a.txt" ++
        "\x00\x00\x81\xed" ++ (repeat("\x01", Oid.len)) ++ "\x00\x07bin/run";
    try std.testing.expectEqualSlices(u8, expected, enc);
    const dec = try Tree.decode(alloc, enc);
    defer freeTree(alloc, dec);
    try std.testing.expectEqual(@as(usize, 2), dec.entries.len);
    try std.testing.expectEqualStrings("bin/run", dec.entries[1].path);
}

test "change roundtrip" {
    const alloc = std.testing.allocator;
    const parents = [_]Oid{Oid.ofBytes("p")};
    const change = Change{
        .tree = Oid.ofBytes("t"),
        .parents = &parents,
        .change_id = @as([16]u8, @splat(7)),
        .timestamp = 1_700_000_000,
        .tz_offset_min = -480,
        .author = "Nico <n@example.com>",
        .message = "first",
    };
    const enc = try change.encode(alloc);
    defer alloc.free(enc);
    const dec = try Change.decode(alloc, enc);
    defer freeChange(alloc, dec);
    try std.testing.expectEqual(change.timestamp, dec.timestamp);
    try std.testing.expectEqualStrings("first", dec.message);
    try std.testing.expect(dec.tree.eql(change.tree));
}
