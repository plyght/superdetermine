const std = @import("std");
const oid = @import("oid.zig");
const object = @import("object.zig");
const oplog = @import("oplog.zig");
const moment = @import("moment.zig");
const opdag = @import("opdag.zig");
const branches = @import("branches.zig");
const config = @import("config.zig");
const lazy = @import("lazy.zig");
const Store = @import("store.zig").Store;
const Oid = oid.Oid;

const Marked = std.AutoHashMap([32]u8, void);
const TreeKinds = std.AutoHashMap([Oid.len]u8, enum { flat, directory });

pub const Settings = struct {
    /// How long an operation keeps pinning the content it referenced, in
    /// seconds. Past this, `gc` stops rooting from it and whatever a rewrite
    /// abandoned that long ago becomes collectable.
    ///
    /// This is what bounds the store. The op-log and the operation DAG are
    /// append-only, so rooting `gc` in all of them meant nothing a rewrite
    /// orphaned could ever be reclaimed: a repo that committed its build
    /// output once carried it forever, and `gc` would report kilobytes of
    /// garbage against gigabytes on disk.
    ///
    /// Bounding this never risks committed work. Branch refs are marked
    /// unconditionally below, so everything reachable from any branch survives
    /// regardless of age; only states abandoned by amend/rebase/drop/squash
    /// past the horizon go.
    retain_s: i64 = 30 * 24 * 60 * 60,
};

pub fn settings(store: *Store, alloc: std.mem.Allocator) Settings {
    var out: Settings = .{};
    if (config.get(store, alloc, "gc.retain")) |maybe| {
        if (maybe) |v| {
            defer alloc.free(v);
            out.retain_s = moment.parseDuration(v, out.retain_s);
        }
    } else |_| {}
    return out;
}

fn nowSeconds(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, 1_000_000_000));
}

pub const Stats = struct {
    swept: usize,
    bytes_freed: u64,
    kept: usize,
    thinned: usize = 0,
    thinned_bytes: u64 = 0,
};

const StorageMarks = struct {
    seen: Marked,
    trees: TreeKinds,
    pending: std.ArrayList(Oid) = .empty,

    fn read(self: *StorageMarks, store: *Store, o: Oid) ![]u8 {
        defer self.pending.clearRetainingCapacity();
        const raw = try store.readRawLocalWithStorage(o, &self.pending);
        errdefer store.alloc.free(raw);
        if (self.pending.items.len != 0) _ = try self.seen.getOrPut(o.bytes);
        for (self.pending.items) |id| _ = try self.seen.getOrPut(id.bytes);
        return raw;
    }
};

fn markChunks(store: *Store, marked: *Marked, chunks: ?*Marked, storage: *StorageMarks, o: Oid) !void {
    const raw = storage.read(store, o) catch |err| switch (err) {
        Store.Error.ObjectNotFound => return,
        else => return err,
    };
    defer store.alloc.free(raw);
    const blob = object.Blob.decode(store.alloc, raw) catch return;
    defer store.alloc.free(blob.chunks);
    for (blob.chunks) |c| {
        if (!(try marked.getOrPut(c.bytes)).found_existing and store.hasPackedTree(c)) {
            const chunk = try storage.read(store, c);
            store.alloc.free(chunk);
        }
        if (chunks) |set| _ = try set.getOrPut(c.bytes);
    }
}

fn markBlob(store: *Store, marked: *Marked, chunks: ?*Marked, storage: *StorageMarks, blob: Oid) !void {
    if ((try marked.getOrPut(blob.bytes)).found_existing and
        !(if (chunks) |chunk_ids| chunk_ids.contains(blob.bytes) else false)) return;
    try markChunks(store, marked, chunks, storage, blob);
}

fn markTree(store: *Store, marked: *Marked, chunks: ?*Marked, storage: *StorageMarks, root: Oid, raw: []const u8) !void {
    _ = try marked.getOrPut(root.bytes);
    if (storage.trees.contains(root.bytes)) return;
    if (object.Directory.isEncoding(raw)) {
        try storage.trees.put(root.bytes, .directory);
        var stack: std.ArrayList(Oid) = .empty;
        defer stack.deinit(store.alloc);
        try markDirectory(store, marked, chunks, storage, root, raw, &stack);
        while (stack.pop()) |child| {
            _ = try marked.getOrPut(child.bytes);
            if (storage.trees.get(child.bytes)) |kind| {
                if (kind != .directory) return Store.Error.CorruptObject;
                continue;
            }
            const data = try storage.read(store, child);
            defer store.alloc.free(data);
            try markDirectory(store, marked, chunks, storage, child, data, &stack);
            try storage.trees.put(child.bytes, .directory);
        }
        return;
    }
    const tree = try object.Tree.decode(store.alloc, raw);
    defer object.freeTree(store.alloc, tree);
    try storage.trees.put(root.bytes, .flat);
    for (tree.entries) |e| try markBlob(store, marked, chunks, storage, e.blob);
}

fn markDirectory(store: *Store, marked: *Marked, chunks: ?*Marked, storage: *StorageMarks, id: Oid, raw: []const u8, stack: *std.ArrayList(Oid)) !void {
    if (!Oid.ofBytes(raw).eql(id)) return Store.Error.CorruptObject;
    var entries = try object.Directory.Iterator.init(raw);
    while (try entries.next()) |entry| {
        if (entry.mode == null) {
            try stack.append(store.alloc, entry.id);
        } else {
            try markBlob(store, marked, chunks, storage, entry.id);
        }
    }
}

fn markObject(store: *Store, marked: *Marked, chunks: ?*Marked, storage: *StorageMarks, root: Oid) !void {
    if (root.isZero()) return;

    var stack: std.ArrayList(Oid) = .empty;
    defer stack.deinit(store.alloc);
    try stack.append(store.alloc, root);

    while (stack.items.len > 0) {
        const o = stack.pop().?;
        if (o.isZero()) continue;
        if ((try marked.getOrPut(o.bytes)).found_existing) continue;
        const raw = storage.read(store, o) catch |err| switch (err) {
            Store.Error.ObjectNotFound => continue,
            else => return err,
        };
        defer store.alloc.free(raw);
        if (raw.len == 0) continue;
        if (raw[0] == @backingInt(object.Kind.tree) or object.Directory.isEncoding(raw)) {
            try markTree(store, marked, chunks, storage, o, raw);
            continue;
        }
        const change = object.Change.decode(store.alloc, raw) catch continue;
        defer object.freeChange(store.alloc, change);

        for (change.parents) |p| try stack.append(store.alloc, p);

        if (!storage.trees.contains(change.tree.bytes)) {
            const tree = try storage.read(store, change.tree);
            defer store.alloc.free(tree);
            try markTree(store, marked, chunks, storage, change.tree, tree);
        }
    }
}

pub fn mark(store: *Store, alloc: std.mem.Allocator, dry_run: bool) !Marked {
    return markImpl(store, alloc, dry_run, null, null);
}

pub fn markWithChunks(store: *Store, alloc: std.mem.Allocator, chunks: *Marked) !Marked {
    return markImpl(store, alloc, true, chunks, null);
}

pub fn physicalStorage(store: *Store, alloc: std.mem.Allocator) !Marked {
    var physical = Marked.init(alloc);
    errdefer physical.deinit();
    var marked = try markImpl(store, alloc, true, null, &physical);
    marked.deinit();
    return physical;
}

fn markImpl(store: *Store, alloc: std.mem.Allocator, dry_run: bool, chunks: ?*Marked, storage_out: ?*Marked) !Marked {
    const io = store.io;
    const was_thin = store.thin;
    store.thin = false;
    defer store.thin = was_thin;

    var marked = Marked.init(alloc);
    errdefer marked.deinit();
    var storage: StorageMarks = .{ .seen = Marked.init(alloc), .trees = TreeKinds.init(alloc) };
    defer storage.seen.deinit();
    defer storage.trees.deinit();
    defer storage.pending.deinit(store.alloc);

    const names = try branches.list(store, alloc);
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    for (names) |n| {
        const ref = store.readRef(n) catch continue;
        try markObject(store, &marked, chunks, &storage, ref);
    }

    if (store.root.openDir(io, "refs/tags", .{ .iterate = true })) |tag_dir| {
        defer tag_dir.close(io);
        var walker = try tag_dir.walk(alloc);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            var buf: [Oid.len * 2 + 1]u8 = undefined;
            const data = tag_dir.readFile(io, entry.path, &buf) catch continue;
            const tip = Store.parseRef(data) catch continue;
            try markObject(store, &marked, chunks, &storage, tip);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const records = try oplog.readAll(store, alloc);
    defer {
        for (records) |r| alloc.free(r.branch);
        alloc.free(records);
    }
    const set = settings(store, alloc);
    const cutoff = nowSeconds(io) - set.retain_s;

    for (records) |r| {
        if (r.timestamp < cutoff) continue;
        try markObject(store, &marked, chunks, &storage, r.prev);
        try markObject(store, &marked, chunks, &storage, r.new);
        const moves = oplog.stackMoves(alloc, r) catch continue;
        defer alloc.free(moves);
        for (moves) |m| {
            try markObject(store, &marked, chunks, &storage, m.prev);
            try markObject(store, &marked, chunks, &storage, m.new);
        }
    }

    // Expired moments only ever dropped out of the log during a capture, so a
    // repo that stopped capturing kept being pinned by moments long past their
    // retention. Retire them here too, or `gc` reports nothing to do while the
    // moment log quietly holds the whole store open.
    if (!dry_run) {
        moment.trim(store, alloc, moment.settings(store, alloc)) catch {};
    }

    const captured = try moment.reachableObjects(store, alloc);
    defer alloc.free(captured);
    for (captured) |o| {
        if ((try marked.getOrPut(o.bytes)).found_existing and
            !(if (chunks) |chunk_ids| chunk_ids.contains(o.bytes) else false)) continue;
        try markChunks(store, &marked, chunks, &storage, o);
    }

    const op_heads = opdag.heads(store, alloc) catch &[_]Oid{};
    defer {
        alloc.free(op_heads);
    }
    var op_stack: std.ArrayList(Oid) = .empty;
    defer op_stack.deinit(alloc);
    for (op_heads) |h| try op_stack.append(alloc, h);
    while (op_stack.items.len > 0) {
        const o = op_stack.pop().?;
        if (o.isZero()) continue;
        if ((try marked.getOrPut(o.bytes)).found_existing) continue;
        const op = opdag.readOperation(store, alloc, o) catch continue;
        defer opdag.freeOperation(alloc, op);
        // Keep walking the whole DAG and keep every operation and view object,
        // so `sdt undo` still has an intact spine to read. Those records are
        // metadata and cost nothing. It is only the *content* an old operation
        // points at that stops being pinned.
        for (op.parents) |p| try op_stack.append(alloc, p);
        _ = try marked.getOrPut(op.view.bytes);
        const view = opdag.readView(store, alloc, op.view) catch continue;
        defer view.deinit(alloc);
        if (op.timestamp < cutoff) continue;
        for (view.refs) |r| {
            for (r.tips) |t| try markObject(store, &marked, chunks, &storage, t);
        }
    }
    var storage_ids = storage.seen.keyIterator();
    while (storage_ids.next()) |id| {
        _ = try marked.getOrPut(id.*);
        if (chunks) |chunk_ids| _ = chunk_ids.remove(id.*);
    }
    if (storage_out) |out| {
        out.* = storage.seen;
        storage.seen = Marked.init(alloc);
    }
    return marked;
}

const PackRetention = struct {
    marked: *const Marked,
    physical: *const Marked,
    remote: ?*const Marked,

    pub fn contains(self: PackRetention, id: [Oid.len]u8) bool {
        if (!self.marked.contains(id)) return false;
        if (self.remote) |remote| {
            if (remote.contains(id) and !self.physical.contains(id)) return false;
        }
        return true;
    }
};

pub fn collect(store: *Store, alloc: std.mem.Allocator, dry_run: bool) !Stats {
    const io = store.io;
    const publication = if (dry_run) null else try store.lockObjectPublication();
    defer if (publication) |lock| lock.close(io);
    const was_thin = store.thin;
    var physical = Marked.init(alloc);
    defer physical.deinit();
    var marked = try markImpl(store, alloc, dry_run, null, &physical);
    defer marked.deinit();
    store.thin = false;
    defer store.thin = was_thin;

    var stats: Stats = .{ .swept = 0, .bytes_freed = 0, .kept = 0 };

    var remote: ?std.AutoHashMap([Oid.len]u8, void) = null;
    defer if (remote) |*r| r.deinit();
    if (was_thin) {
        store.thin = true;
        remote = lazy.droppable(store, alloc, &marked) catch null;
        store.thin = false;
    }
    const retained: PackRetention = .{ .marked = &marked, .physical = &physical, .remote = if (remote) |*r| r else null };
    const normal = if (remote != null) try store.compactPacks(&marked, true) else null;
    const packed_stats = try store.compactPacks(retained, dry_run);
    stats.kept += packed_stats.kept;
    const swept = normal orelse packed_stats;
    stats.swept += swept.swept;
    stats.bytes_freed += swept.bytes_freed;
    stats.thinned += packed_stats.swept -| swept.swept;
    stats.thinned_bytes += packed_stats.bytes_freed -| swept.bytes_freed;

    var objects = try store.root.openDir(io, "objects", .{ .iterate = true });
    defer objects.close(io);

    var shard_it = objects.iterate();
    while (try shard_it.next(io)) |shard| {
        if (shard.kind != .directory) continue;
        if (shard.name.len != 2) continue;

        var shard_dir = try objects.openDir(io, shard.name, .{ .iterate = true });
        defer shard_dir.close(io);

        var it = shard_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;

            var hex: [Oid.len * 2]u8 = undefined;
            if (shard.name.len + entry.name.len != hex.len) continue;
            @memcpy(hex[0..2], shard.name);
            @memcpy(hex[2..], entry.name);
            const o = Oid.fromHex(&hex) catch continue;

            const thinnable = if (remote) |r| r.contains(o.bytes) and !physical.contains(o.bytes) else false;
            if (marked.contains(o.bytes) and !thinnable) {
                stats.kept += 1;
                continue;
            }

            const size = (shard_dir.statFile(io, entry.name, .{}) catch continue).size;
            if (!dry_run) {
                shard_dir.deleteFile(io, entry.name) catch continue;
            }
            if (thinnable) {
                stats.thinned += 1;
                stats.thinned_bytes += size;
            } else {
                stats.swept += 1;
                stats.bytes_freed += size;
            }
        }
    }

    if (was_thin and !dry_run) lazy.pruneHydrated(store, alloc) catch {};
    return stats;
}

fn formatBytes(bytes: u64, buf: []u8) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB" };
    var v: f64 = @floatFromInt(bytes);
    var i: usize = 0;
    while (v >= 1024.0 and i + 1 < units.len) : (i += 1) v /= 1024.0;
    if (i == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ bytes, units[i] }) catch unreachable;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[i] }) catch unreachable;
}

pub fn run(store: *Store, alloc: std.mem.Allocator, out: *std.Io.Writer, dry_run: bool) !void {
    const stats = try collect(store, alloc, dry_run);
    var buf: [32]u8 = undefined;
    const human = formatBytes(stats.bytes_freed, &buf);
    if (dry_run) {
        try out.print("gc: would remove {d} objects, free {s} (kept {d})\n", .{ stats.swept, human, stats.kept });
    } else {
        try out.print("gc: removed {d} objects, freed {s} (kept {d})\n", .{ stats.swept, human, stats.kept });
    }
    if (store.thin) {
        var tbuf: [32]u8 = undefined;
        const thinned = formatBytes(stats.thinned_bytes, &tbuf);
        if (dry_run) {
            try out.print("gc: thin, would drop {d} chunks a source holds, {s}\n", .{ stats.thinned, thinned });
        } else {
            try out.print("gc: thin, dropped {d} chunks a source holds, {s}\n", .{ stats.thinned, thinned });
        }
    }
}

// --- tests ---

const testing = std.testing;

test "native pack collection keeps complete live history and drops packed orphans" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try store.beginImportPack();
    const orphan = try store.writeRaw("unreachable packed content");
    const blob = try store.writeFileContent("reachable packed content");
    const tree = try store.writeTree(.{ .entries = &.{.{ .mode = .regular, .path = "file", .blob = blob }} });
    const change = try store.writeChange(.{
        .tree = tree,
        .parents = &.{},
        .change_id = @splat(0),
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "Fixture <fixture@example.com>",
        .message = "Packed change",
    });
    try store.finishImportPack();
    try store.updateRef("main", change);
    try testing.expect(store.has(orphan));
    try testing.expectEqual(@as(usize, 1), (try collect(&store, alloc, true)).swept);
    try testing.expect(store.has(orphan));
    try testing.expectEqual(@as(usize, 1), (try collect(&store, alloc, false)).swept);
    try testing.expect(!store.has(orphan));
    const content = try store.readFileContent(blob);
    defer alloc.free(content);
    try testing.expectEqualStrings("reachable packed content", content);
}

test "gc retains the blocks of a packed tree reached only through a tag" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const blob = try store.writeFileContent("tagged historical file");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = try arena.allocator().alloc(object.TreeEntry, 6000);
    for (entries, 0..) |*entry, i| entry.* = .{
        .mode = .regular,
        .path = try std.fmt.allocPrint(arena.allocator(), "file-{d:0>4}.txt", .{i}),
        .blob = blob,
    };
    const tree = try store.writeImportedTree(.{ .entries = entries });
    var storage_ids: std.ArrayList(Oid) = .empty;
    defer storage_ids.deinit(alloc);
    const expected = try store.readRawLocalWithStorage(tree, &storage_ids);
    defer alloc.free(expected);
    try testing.expect(storage_ids.items.len > 1);

    const tag = try store.writeChange(.{
        .tree = tree,
        .parents = &.{},
        .change_id = @splat(1),
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "Author",
        .message = "old tag",
    });
    try store.root.createDirPath(io, "refs/tags/release");
    var ref: [Oid.len * 2]u8 = undefined;
    try store.writeFileAtomic("refs/tags/release/old", tag.toHex(&ref));
    _ = try collect(&store, alloc, false);
    try testing.expect(store.has(tag));
    try testing.expect(store.has(blob));
    for (storage_ids.items) |id| try testing.expect(store.has(id));
    const after = try store.readRaw(tree);
    defer alloc.free(after);
    try testing.expectEqualSlices(u8, expected, after);
}

test "gc retains nested native directories and file content reachable only from a tag" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const content = "tagged directory file";
    try store.beginImportPack();
    const blob = try store.writeFileContent(content);
    const leaf = try store.writeDirectory(&.{.{ .name = "file.txt", .mode = .regular, .id = blob }});
    const middle = try store.writeDirectory(&.{.{ .name = "inner", .mode = null, .id = leaf }});
    const tree = try store.writeDirectory(&.{
        .{ .name = "alias", .mode = null, .id = middle },
        .{ .name = "outer", .mode = null, .id = middle },
    });
    const orphan = try store.writeDirectory(&.{});
    const tag = try store.writeChange(.{
        .tree = tree,
        .parents = &.{},
        .change_id = @splat(1),
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "Author",
        .message = "old tag",
    });
    try store.finishImportPack();
    try store.root.createDirPath(io, "refs/tags/release");
    var ref: [Oid.len * 2]u8 = undefined;
    try store.writeFileAtomic("refs/tags/release/old", tag.toHex(&ref));

    const chunk = Oid.ofBytes(content);
    var chunks = Marked.init(alloc);
    defer chunks.deinit();
    var marked = try markWithChunks(&store, alloc, &chunks);
    defer marked.deinit();
    for ([_]Oid{ tag, tree, middle, leaf, blob, chunk }) |id| try testing.expect(marked.contains(id.bytes));
    try testing.expectEqual(@as(usize, 1), chunks.count());
    try testing.expect(chunks.contains(chunk.bytes));
    try testing.expectEqual(@as(usize, 1), (try collect(&store, alloc, false)).swept);
    try testing.expect(!store.has(orphan));
    const restored = try store.readTree(tree);
    defer object.freeTree(alloc, restored);
    try testing.expectEqual(@as(usize, 2), restored.entries.len);
    try testing.expectEqualStrings("alias/inner/file.txt", restored.entries[0].path);
    try testing.expectEqualStrings("outer/inner/file.txt", restored.entries[1].path);
    const restored_content = try store.readFileContent(restored.entries[0].blob);
    defer alloc.free(restored_content);
    try testing.expectEqualStrings(content, restored_content);
}

test "gc stops before sweeping when a reachable directory child is missing" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const blob = try store.writeFileContent("unmarked while its directory is missing");
    const child = try store.writeDirectory(&.{.{ .name = "file.txt", .mode = .regular, .id = blob }});
    const tree = try store.writeDirectory(&.{.{ .name = "nested", .mode = null, .id = child }});
    const tip = try store.writeChange(.{
        .tree = tree,
        .parents = &.{},
        .change_id = @splat(2),
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "Author",
        .message = "missing directory fixture",
    });
    try store.updateRef("main", tip);
    try store.deleteRaw(child);
    try testing.expectError(Store.Error.ObjectNotFound, collect(&store, alloc, false));
    try testing.expect(store.has(blob));
    try testing.expect(store.has(Oid.ofBytes("unmarked while its directory is missing")));
}

/// Build a change that no branch points at, as a rewrite would leave behind,
/// and log an operation for it at `ts`. Returns the change and its blob.
fn orphanedByRewrite(store: *Store, ts: i64) !struct { change: Oid, blob: Oid } {
    const blob = try store.writeFileContent("what a rewrite left behind");
    const entries = [_]object.TreeEntry{
        .{ .mode = .regular, .path = "abandoned.txt", .blob = blob },
    };
    const tree = try store.writeTree(.{ .entries = &entries });
    const change = try store.writeChange(.{
        .tree = tree,
        .parents = &.{},
        .change_id = @as([16]u8, @splat(9)),
        .timestamp = ts,
        .tz_offset_min = 0,
        .author = "t",
        .message = "abandoned",
    });
    try oplog.record(store, .{
        .kind = .other,
        .branch = "main",
        .prev = Oid.zero(),
        .new = change,
        .timestamp = ts,
    });
    return .{ .change = change, .blob = blob };
}

fn commitOnMain(store: *Store) !Oid {
    const blob = try store.writeFileContent("committed work, kept forever");
    const entries = [_]object.TreeEntry{
        .{ .mode = .regular, .path = "keep.txt", .blob = blob },
    };
    const tree = try store.writeTree(.{ .entries = &entries });
    const change = try store.writeChange(.{
        .tree = tree,
        .parents = &.{},
        .change_id = @as([16]u8, @splat(1)),
        // Deliberately ancient: age must never decide the fate of history that
        // a branch still points at.
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "t",
        .message = "keep",
    });
    try store.updateRef("main", change);
    return blob;
}

test "an operation past the horizon stops pinning what it abandoned" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const kept = try commitOnMain(&store);
    const old = try orphanedByRewrite(&store, 1); // 1970, far outside any horizon

    _ = try collect(&store, alloc, false);

    // The abandoned state goes...
    try testing.expect(!store.has(old.change));
    try testing.expect(!store.has(old.blob));
    // ...but committed history survives, however old it is.
    try testing.expect(store.has(kept));
}

test "an operation inside the horizon still pins what it abandoned" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const kept = try commitOnMain(&store);
    const recent = try orphanedByRewrite(&store, nowSeconds(io) - 60);

    _ = try collect(&store, alloc, false);

    // Undo has to be able to reach it, so it stays.
    try testing.expect(store.has(recent.change));
    try testing.expect(store.has(recent.blob));
    try testing.expect(store.has(kept));
}

test "gc.retain shortens the horizon" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try config.set(&store, "gc.retain", "1s");
    try testing.expectEqual(@as(i64, 1), settings(&store, alloc).retain_s);

    const kept = try commitOnMain(&store);
    const old = try orphanedByRewrite(&store, nowSeconds(io) - 600);

    _ = try collect(&store, alloc, false);
    try testing.expect(!store.has(old.blob));
    try testing.expect(store.has(kept));
}

test "gc sweeps orphans and keeps reachable objects" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const blob = try store.writeFileContent("reachable file content");
    const entries = [_]object.TreeEntry{
        .{ .mode = .regular, .path = "a.txt", .blob = blob },
    };
    const tree_oid = try store.writeTree(.{ .entries = &entries });
    const change = object.Change{
        .tree = tree_oid,
        .parents = &.{},
        .change_id = @as([16]u8, @splat(0)),
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "t",
        .message = "m",
    };
    const change_oid = try store.writeChange(change);
    try store.updateRef("main", change_oid);

    const orphan = try store.writeRaw("orphan garbage");
    try testing.expect(store.has(orphan));

    const stats = try collect(&store, alloc, false);
    try testing.expect(stats.swept >= 1);

    try testing.expect(!store.has(orphan));
    try testing.expect(store.has(change_oid));
    try testing.expect(store.has(tree_oid));
    try testing.expect(store.has(blob));

    const raw = try store.readRaw(blob);
    defer alloc.free(raw);
    const decoded = try object.Blob.decode(alloc, raw);
    defer alloc.free(decoded.chunks);
    for (decoded.chunks) |c| try testing.expect(store.has(c));
}
