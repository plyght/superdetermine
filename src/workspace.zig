const std = @import("std");
const oid = @import("oid.zig");
const object = @import("object.zig");
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const ignore = @import("ignore.zig");
const idx = @import("index.zig");
const keyring = @import("keyring.zig");
const seal = @import("seal.zig");
const lazy = @import("lazy.zig");
const Oid = oid.Oid;

fn appendFile(
    store: *Store,
    work_dir: std.Io.Dir,
    rel_path: []const u8,
    cache: ?*const idx.Index,
    fresh: ?*idx.Index,
    entries: *std.ArrayList(object.TreeEntry),
    comptime persist: bool,
) !void {
    const io = store.io;
    const alloc = store.alloc;

    const st = work_dir.statFile(io, rel_path, .{}) catch null;
    var blob: ?Oid = null;
    if (cache) |c| if (st) |s| {
        if (c.lookup(rel_path, s)) |cached| {
            if (store.has(cached)) blob = cached;
        }
    };
    if (blob == null) {
        blob = try store.fileContentFromPath(work_dir, rel_path, if (st) |s| s.size else 0, persist);
    }
    if (fresh) |f| if (st) |s| try f.put(rel_path, s, blob.?);
    const exec = if (st) |s| (s.permissions.toMode() & 0o111) != 0 else false;
    const path = try alloc.dupe(u8, rel_path);
    errdefer alloc.free(path);
    try entries.append(alloc, .{
        .mode = if (exec) .executable else .regular,
        .path = path,
        .blob = blob.?,
    });
}

fn scan(
    store: *Store,
    work_dir: std.Io.Dir,
    cache: ?*const idx.Index,
    fresh: ?*idx.Index,
    plan: *const keyring.Plan,
    comptime persist: bool,
) ![]object.TreeEntry {
    const io = store.io;
    const alloc = store.alloc;
    const contentOid = if (persist) Store.writeFileContent else Store.hashFileContent;

    var ignores = try ignore.IgnoreList.loadMerged(alloc, work_dir, io);
    defer ignores.deinit();

    var entries: std.ArrayList(object.TreeEntry) = .empty;
    errdefer {
        for (entries.items) |e| alloc.free(e.path);
        entries.deinit(alloc);
    }

    var walker = try work_dir.walkSelectively(alloc);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (ignores.isIgnored(entry.path, true)) continue;
                if (isNestedRepo(io, work_dir, entry.path)) continue;
                try walker.enter(io, entry);
            },
            .file => {
                if (plan.isSource(entry.path)) continue;
                if (ignores.isIgnored(entry.path, false)) continue;
                try appendFile(store, work_dir, entry.path, cache, fresh, &entries, persist);
            },
            .sym_link => {
                if (plan.isSource(entry.path)) continue;
                if (ignores.isIgnored(entry.path, false)) continue;
                var buf: [4096]u8 = undefined;
                const n = work_dir.readLink(io, entry.path, &buf) catch continue;
                const blob = try contentOid(store, buf[0..n]);
                const path = try alloc.dupe(u8, entry.path);
                errdefer alloc.free(path);
                try entries.append(alloc, .{
                    .mode = .symlink,
                    .path = path,
                    .blob = blob,
                });
            },
            else => {},
        }
    }

    for (plan.sealed) |form| {
        const blob = try contentOid(store, form.text);
        const path = try alloc.dupe(u8, form.path);
        errdefer alloc.free(path);
        try entries.append(alloc, .{
            .mode = .sealed,
            .path = path,
            .blob = blob,
        });
    }

    const slice = try entries.toOwnedSlice(alloc);
    std.mem.sort(object.TreeEntry, slice, {}, object.Tree.lessThan);
    return slice;
}

fn isNestedRepo(io: std.Io, work_dir: std.Io.Dir, rel_path: []const u8) bool {
    var buf: [4096]u8 = undefined;
    for ([_][]const u8{ ".git", store_mod.dir_name }) |marker| {
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ rel_path, marker }) catch return false;
        if (work_dir.access(io, p, .{})) |_| return true else |_| {}
    }
    return false;
}

fn freeEntries(alloc: std.mem.Allocator, entries: []object.TreeEntry) void {
    for (entries) |e| alloc.free(e.path);
    alloc.free(entries);
}

/// The working tree as sorted tree entries, with the stat-cache consulted and
/// refreshed exactly as a save would. Callers that want the tree's shape without
/// creating a change (moment capture) use this instead of `snapshot`.
/// Free with `freeTreeEntries`.
pub fn captureEntries(store: *Store, work_dir: std.Io.Dir) ![]object.TreeEntry {
    var fresh = idx.Index.empty(store.alloc);
    defer fresh.deinit();
    return (try captureWithIndex(store, work_dir, &fresh)).entries;
}

fn captureWithIndex(store: *Store, work_dir: std.Io.Dir, fresh: *idx.Index) !struct { entries: []object.TreeEntry, saved: bool } {
    var cache = try idx.Index.load(store, store.alloc);
    defer cache.deinit();

    var plan = try keyring.prepare(store, work_dir);
    defer plan.deinit();

    const entries = try scan(store, work_dir, &cache, fresh, &plan, true);
    const saved = if (fresh.saveIfChanged(store, &cache)) true else |_| false;
    return .{ .entries = entries, .saved = saved };
}

pub fn freeTreeEntries(alloc: std.mem.Allocator, entries: []object.TreeEntry) void {
    freeEntries(alloc, entries);
}

pub fn captureScratchEntries(store: *Store, work_dir: std.Io.Dir) ![]object.TreeEntry {
    var plan = try keyring.prepare(store, work_dir);
    defer plan.deinit();
    return scan(store, work_dir, null, null, &plan, false);
}

pub fn snapshot(store: *Store, work_dir: std.Io.Dir, author: []const u8, message: []const u8, timestamp: i64) !Oid {
    const alloc = store.alloc;

    const entries = try captureEntries(store, work_dir);
    defer freeEntries(alloc, entries);

    const tree_oid = try store.writeTree(.{ .entries = entries });

    const branch = try store.headBranch();
    defer alloc.free(branch);

    var parents_buf: [1]Oid = undefined;
    var parents: []const Oid = parents_buf[0..0];
    if (store.refExists(branch)) {
        parents_buf[0] = try store.readRef(branch);
        parents = parents_buf[0..1];
    }

    var seed: [Oid.len + 8]u8 = undefined;
    @memcpy(seed[0..Oid.len], &tree_oid.bytes);
    std.mem.writeInt(u64, seed[Oid.len..][0..8], @bitCast(timestamp), .big);
    var digest: [Oid.len]u8 = undefined;
    oid.Blake3.hash(&seed, &digest, .{});
    var change_id: object.ChangeId = undefined;
    @memcpy(&change_id, digest[0..16]);

    const change = object.Change{
        .tree = tree_oid,
        .parents = parents,
        .change_id = change_id,
        .timestamp = timestamp,
        .tz_offset_min = 0,
        .author = author,
        .message = message,
    };
    const change_oid = try store.writeChange(change);
    try store.updateRef(branch, change_oid);
    return change_oid;
}

pub const ChangeKind = enum { added, modified, deleted };

pub const ContentChanges = struct {
    before: []const object.TreeEntry,
    after: []const object.TreeEntry,

    pub const Change = struct {
        entry: object.TreeEntry,
        kind: ChangeKind,
    };

    pub fn next(self: *ContentChanges) ?Change {
        while (self.before.len != 0 and self.after.len != 0) {
            const before = self.before[0];
            const after = self.after[0];
            switch (std.mem.order(u8, before.path, after.path)) {
                .lt => return self.remove(),
                .gt => return self.add(),
                .eq => {
                    self.before = self.before[1..];
                    self.after = self.after[1..];
                    if (!before.blob.eql(after.blob)) return .{ .entry = after, .kind = .modified };
                },
            }
        }
        if (self.before.len != 0) return self.remove();
        if (self.after.len != 0) return self.add();
        return null;
    }

    fn remove(self: *ContentChanges) Change {
        const entry = self.before[0];
        self.before = self.before[1..];
        return .{ .entry = entry, .kind = .deleted };
    }

    fn add(self: *ContentChanges) Change {
        const entry = self.after[0];
        self.after = self.after[1..];
        return .{ .entry = entry, .kind = .added };
    }
};

pub const StatusEntry = struct {
    path: []const u8,
    kind: ChangeKind,
};

pub const StatusSnapshot = struct {
    tree: ?object.Tree = null,
    index: ?idx.Index = null,

    pub fn deinit(self: *StatusSnapshot, alloc: std.mem.Allocator) void {
        if (self.tree) |tree| object.freeTree(alloc, tree);
        if (self.index) |*cache| cache.deinit();
    }
};

pub fn status(store: *Store, work_dir: std.Io.Dir, alloc: std.mem.Allocator) ![]StatusEntry {
    return statusWithSnapshot(store, work_dir, alloc, null);
}

pub fn statusWithSnapshot(store: *Store, work_dir: std.Io.Dir, alloc: std.mem.Allocator, snapshot_out: ?*StatusSnapshot) ![]StatusEntry {
    var saved_index: ?idx.Index = null;
    defer if (saved_index) |*cache| cache.deinit();
    const work_entries = if (snapshot_out != null) capture_now: {
        var fresh = idx.Index.empty(store.alloc);
        errdefer fresh.deinit();
        const captured = try captureWithIndex(store, work_dir, &fresh);
        if (captured.saved) saved_index = fresh else fresh.deinit();
        break :capture_now captured.entries;
    } else try captureEntries(store, work_dir);
    defer freeEntries(store.alloc, work_entries);

    var head_tree: ?object.Tree = null;
    defer if (head_tree) |t| object.freeTree(store.alloc, t);

    const branch = try store.headBranch();
    defer store.alloc.free(branch);
    if (store.refExists(branch)) {
        const change = try store.readChange(try store.readRef(branch));
        defer object.freeChange(store.alloc, change);
        head_tree = try store.readTree(change.tree);
    }
    const head_entries = if (head_tree) |t| t.entries else &.{};

    var results: std.ArrayList(StatusEntry) = .empty;
    errdefer {
        for (results.items) |r| alloc.free(r.path);
        results.deinit(alloc);
    }

    if (orderedPaths(head_entries) and orderedPaths(work_entries)) {
        var changes: ContentChanges = .{ .before = head_entries, .after = work_entries };
        var deleted: std.ArrayList([]const u8) = .empty;
        defer deleted.deinit(alloc);
        while (changes.next()) |change| {
            if (change.kind == .deleted) {
                try deleted.append(alloc, change.entry.path);
            } else {
                try appendStatus(alloc, &results, change.entry.path, change.kind);
            }
        }
        for (deleted.items) |path| try appendStatus(alloc, &results, path, .deleted);
    } else {
        try statusByPath(alloc, &results, head_entries, work_entries);
    }

    const rows = try results.toOwnedSlice(alloc);
    if (snapshot_out) |out| {
        out.* = .{ .tree = head_tree, .index = saved_index };
        head_tree = null;
        saved_index = null;
    }
    return rows;
}

fn orderedPaths(entries: []const object.TreeEntry) bool {
    if (entries.len < 2) return true;
    for (entries[0 .. entries.len - 1], entries[1..]) |a, b| {
        if (!object.Tree.lessThan({}, a, b)) return false;
    }
    return true;
}

fn appendStatus(alloc: std.mem.Allocator, results: *std.ArrayList(StatusEntry), path: []const u8, kind: ChangeKind) !void {
    const owned = try alloc.dupe(u8, path);
    errdefer alloc.free(owned);
    try results.append(alloc, .{ .path = owned, .kind = kind });
}

fn statusByPath(alloc: std.mem.Allocator, results: *std.ArrayList(StatusEntry), head_entries: []const object.TreeEntry, work_entries: []const object.TreeEntry) !void {
    var head_map = std.StringHashMap(Oid).init(alloc);
    defer head_map.deinit();
    for (head_entries) |e| try head_map.put(e.path, e.blob);

    var work_map = std.StringHashMap(Oid).init(alloc);
    defer work_map.deinit();
    for (work_entries) |e| try work_map.put(e.path, e.blob);

    for (work_entries) |e| {
        if (head_map.get(e.path)) |head_blob| {
            if (!head_blob.eql(e.blob)) try appendStatus(alloc, results, e.path, .modified);
        } else {
            try appendStatus(alloc, results, e.path, .added);
        }
    }

    for (head_entries) |e| {
        if (!work_map.contains(e.path)) try appendStatus(alloc, results, e.path, .deleted);
    }
}

pub fn materialize(store: *Store, tree_oid: Oid, dest_dir: std.Io.Dir) !void {
    return checkout(store, dest_dir, null, tree_oid);
}

/// Move `dest_dir` from `from_tree` to `to_tree`: drop every path the old tree
/// tracked and the new one does not, prune the directories that leaves empty,
/// then write the new tree's files.
///
/// Only paths recorded in `from_tree` are ever deleted, so untracked and ignored
/// files survive a checkout. Passing `null` for `from_tree` deletes nothing,
/// which is what filling a fresh directory wants.
pub fn checkout(store: *Store, dest_dir: std.Io.Dir, from_tree: ?Oid, to_tree: Oid) !void {
    const io = store.io;
    const alloc = store.alloc;

    const target = try store.readTree(to_tree);
    defer object.freeTree(alloc, target);
    try lazy.ensureEntries(store, target.entries);

    var previous: ?object.Tree = null;
    defer if (previous) |p| object.freeTree(alloc, p);
    if (from_tree) |f| {
        if (!f.eql(to_tree)) previous = store.readTree(f) catch null;
    }

    var want = std.StringHashMap(void).init(alloc);
    defer want.deinit();

    if (previous) |p| {
        try want.ensureTotalCapacity(@intCast(target.entries.len));
        for (target.entries) |e| want.putAssumeCapacity(e.path, {});
        for (p.entries) |e| {
            if (want.contains(e.path)) continue;
            if (e.mode == .sealed) continue;
            dest_dir.deleteFile(io, e.path) catch {};
        }
    }

    var key: ?seal.RepoKey = null;
    var key_loaded = false;
    var last_dir: ?[]const u8 = null;
    var cached: ?struct { blob: Oid, data: []u8 } = null;
    defer if (cached) |entry| alloc.free(entry.data);
    for (target.entries) |e| {
        if (e.mode == .sealed) {
            if (!key_loaded) {
                key_loaded = true;
                key = keyring.currentKey(store, dest_dir) catch null;
            }
            const k = key orelse continue;
            if (cached) |entry| alloc.free(entry.data);
            cached = null;
            try writeUnsealed(store, dest_dir, e, k);
            continue;
        }
        const parent = std.fs.path.dirnamePosix(e.path);
        if (parent) |dir| {
            if (last_dir == null or !std.mem.eql(u8, last_dir.?, dir)) {
                try dest_dir.createDirPath(io, dir);
                last_dir = dir;
            }
        }
        if (cached == null or !cached.?.blob.eql(e.blob)) {
            if (cached) |entry| alloc.free(entry.data);
            cached = null;
            cached = .{ .blob = e.blob, .data = try store.readFileContent(e.blob) };
        }
        if (e.mode == .symlink) {
            try checkoutLink(io, dest_dir, e.path, cached.?.data);
            continue;
        }
        const file: std.Io.Dir.WriteFileOptions = .{ .sub_path = e.path, .data = cached.?.data };
        writeCheckoutFile(io, dest_dir, file) catch |err| {
            if (err != error.FileNotFound or parent == null) return err;
            try dest_dir.createDirPath(io, parent.?);
            try writeCheckoutFile(io, dest_dir, file);
        };
    }

    if (previous) |p| for (p.entries) |e| {
        if (want.contains(e.path)) continue;
        pruneEmptyDirs(io, dest_dir, e.path);
    };
}

fn checkoutLink(io: std.Io, dest_dir: std.Io.Dir, path: []const u8, target: []const u8) !void {
    var existing: [std.fs.max_path_bytes]u8 = undefined;
    if (dest_dir.readLink(io, path, &existing)) |length| {
        if (std.mem.eql(u8, existing[0..length], target)) return;
    } else |err| switch (err) {
        error.NotLink => {},
        error.FileNotFound => {
            if (dest_dir.symLink(io, target, path, .{})) return else |create_err| {
                if (create_err != error.PathAlreadyExists) return create_err;
            }
        },
        else => return err,
    }
    var salt: [8]u8 = undefined;
    io.random(&salt);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const parent = std.fs.path.dirnamePosix(path);
    const temporary = try std.fmt.bufPrint(&buffer, "{s}{s}.sdt-link-{x}", .{ parent orelse "", if (parent != null) "/" else "", salt });
    try dest_dir.symLink(io, target, temporary, .{});
    errdefer dest_dir.deleteFile(io, temporary) catch {};
    try dest_dir.rename(temporary, dest_dir, path, io);
}

fn writeCheckoutFile(io: std.Io, dest_dir: std.Io.Dir, options: std.Io.Dir.WriteFileOptions) !void {
    if (dest_dir.statFile(io, options.sub_path, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .sym_link) {
            var file = try dest_dir.createFileAtomic(io, options.sub_path, .{ .replace = true, .permissions = options.flags.permissions });
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, options.data);
            return file.replace(io);
        }
    } else |err| if (err != error.FileNotFound) return err;
    try dest_dir.writeFile(io, options);
}

fn writeUnsealed(store: *Store, dest_dir: std.Io.Dir, e: object.TreeEntry, k: seal.RepoKey) !void {
    const io = store.io;
    const alloc = store.alloc;
    const sealed = try store.readFileContent(e.blob);
    defer alloc.free(sealed);
    const plain = try seal.unsealText(alloc, k, e.path, sealed);
    defer alloc.free(plain);
    if (std.fs.path.dirnamePosix(e.path)) |dir| {
        try dest_dir.createDirPath(io, dir);
    }
    try writeCheckoutFile(io, dest_dir, .{
        .sub_path = e.path,
        .data = plain,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
}

fn pruneEmptyDirs(io: std.Io, dest_dir: std.Io.Dir, rel_path: []const u8) void {
    var dir = std.fs.path.dirnamePosix(rel_path);
    while (dir) |d| : (dir = std.fs.path.dirnamePosix(d)) {
        dest_dir.deleteDir(io, d) catch return;
    }
}

/// Restore a single file to its HEAD content, overwriting any local edits.
/// Errors `PathNotInHead` if the path is not tracked in the current HEAD change.
pub fn restoreFile(store: *Store, work_dir: std.Io.Dir, rel_path: []const u8) !void {
    const io = store.io;
    const alloc = store.alloc;

    const branch = try store.headBranch();
    defer alloc.free(branch);
    if (!store.refExists(branch)) return error.PathNotInHead;

    const change = try store.readChange(try store.readRef(branch));
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    for (tree.entries) |e| {
        if (std.mem.eql(u8, e.path, rel_path)) {
            try lazy.ensureEntries(store, &[_]object.TreeEntry{e});
            if (e.mode == .sealed) {
                const k = (try keyring.currentKey(store, work_dir)) orelse return seal.Error.NotAMember;
                return writeUnsealed(store, work_dir, e, k);
            }
            const data = try store.readFileContent(e.blob);
            defer alloc.free(data);
            if (std.fs.path.dirnamePosix(rel_path)) |dir| {
                try work_dir.createDirPath(io, dir);
            }
            if (e.mode == .symlink) return checkoutLink(io, work_dir, rel_path, data);
            try writeCheckoutFile(io, work_dir, .{ .sub_path = rel_path, .data = data });
            return;
        }
    }
    return error.PathNotInHead;
}

// --- tests ---

const testing = std.testing;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "snapshot, status, materialize" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/a.txt", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/sub/b.txt", .data = "world" });

    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);

    const change_oid = try snapshot(&store, work, "Nico <n@x>", "init", 1_700_000_000);

    {
        const st = try status(&store, work, alloc);
        defer {
            for (st) |e| alloc.free(e.path);
            alloc.free(st);
        }
        try testing.expectEqual(@as(usize, 0), st.len);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "work/a.txt", .data = "changed" });
    {
        const st = try status(&store, work, alloc);
        defer {
            for (st) |e| alloc.free(e.path);
            alloc.free(st);
        }
        try testing.expectEqual(@as(usize, 1), st.len);
        try testing.expectEqualStrings("a.txt", st[0].path);
        try testing.expectEqual(ChangeKind.modified, st[0].kind);
    }

    try work.deleteFile(io, "a.txt");
    try work.writeFile(io, .{ .sub_path = "sub/b.txt", .data = "changed" });
    try work.writeFile(io, .{ .sub_path = "z.txt", .data = "added" });
    const mixed = try status(&store, work, alloc);
    defer {
        for (mixed) |e| alloc.free(e.path);
        alloc.free(mixed);
    }
    try testing.expectEqualDeep(&[_]StatusEntry{
        .{ .path = "sub/b.txt", .kind = .modified },
        .{ .path = "z.txt", .kind = .added },
        .{ .path = "a.txt", .kind = .deleted },
    }, mixed);

    const change = try store.readChange(change_oid);
    defer object.freeChange(alloc, change);

    try tmp.dir.createDirPath(io, "out");
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try materialize(&store, change.tree, out);

    const a = try out.readFileAlloc(io, "a.txt", alloc, .unlimited);
    defer alloc.free(a);
    try testing.expectEqualStrings("hello", a);

    const b = try out.readFileAlloc(io, "sub/b.txt", alloc, .unlimited);
    defer alloc.free(b);
    try testing.expectEqualStrings("world", b);
}

test "unchanged captures do not rewrite the stat index and edits still refresh it" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "tracked", .data = "old" });
    const initial = try captureEntries(&store, tmp.dir);
    defer freeEntries(alloc, initial);
    const index_stat = try store.root.statFile(io, "index", .{});

    const unchanged = try captureEntries(&store, tmp.dir);
    defer freeEntries(alloc, unchanged);
    try testing.expectEqual(index_stat.inode, (try store.root.statFile(io, "index", .{})).inode);
    try testing.expect(initial[0].blob.eql(unchanged[0].blob));

    try tmp.dir.writeFile(io, .{ .sub_path = "tracked", .data = "new contents" });
    const changed = try captureEntries(&store, tmp.dir);
    defer freeEntries(alloc, changed);
    var edited_index = try idx.Index.load(&store, alloc);
    defer edited_index.deinit();
    const updated = edited_index.lookup("tracked", try tmp.dir.statFile(io, "tracked", .{})).?;
    try testing.expect(changed[0].blob.eql(updated));
    try testing.expect(!updated.eql(initial[0].blob));

    try tmp.dir.deleteFile(io, "tracked");
    const deleted = try captureEntries(&store, tmp.dir);
    defer freeEntries(alloc, deleted);
    var final_index = try idx.Index.load(&store, alloc);
    defer final_index.deinit();
    try testing.expectEqual(@as(usize, 0), final_index.map.count());
}

test "ignored files are excluded from status and snapshot" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try tmp.dir.createDirPath(io, "work/target");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/.sdtignore", .data = "*.o\ntarget/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/a.txt", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/junk.o", .data = "obj" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/target/big.bin", .data = "huge" });

    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);

    const st = try status(&store, work, alloc);
    defer {
        for (st) |e| alloc.free(e.path);
        alloc.free(st);
    }
    for (st) |e| {
        try testing.expect(!std.mem.eql(u8, e.path, "junk.o"));
        try testing.expect(std.mem.indexOf(u8, e.path, "target") == null);
    }

    _ = try snapshot(&store, work, "Nico <n@x>", "init", 1_700_000_000);
    const branch = try store.headBranch();
    defer alloc.free(branch);
    const change = try store.readChange(try store.readRef(branch));
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);
    for (tree.entries) |e| {
        try testing.expect(!std.mem.eql(u8, e.path, "junk.o"));
        try testing.expect(std.mem.indexOf(u8, e.path, "target") == null);
    }
}

test "a sealed source never enters the tree and its sealed form always does" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs);
    const absz = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(absz);
    _ = setenv("XDG_CONFIG_HOME", absz.ptr, 1);
    defer _ = unsetenv("XDG_CONFIG_HOME");

    try tmp.dir.createDirPath(io, "work");
    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);
    var store = try Store.init(io, alloc, work);
    defer store.deinit();

    const id = try keyring.createIdentity(io, alloc, true);
    var manifest = seal.Manifest.empty(alloc);
    defer manifest.deinit();
    _ = try manifest.addPath(".env");
    try manifest.putMember(io, seal.newRepoKey(io), "nico", id.publicId());
    try keyring.saveManifest(alloc, &store, &manifest);

    try work.writeFile(io, .{ .sub_path = ".sdtignore", .data = ".env\n" });
    try work.writeFile(io, .{ .sub_path = ".env", .data = "API_KEY=sk-live-1\n" });

    _ = try snapshot(&store, work, "Nico <n@x>", "init", 1_700_000_000);

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const change = try store.readChange(try store.readRef(branch));
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    var saw_sealed = false;
    for (tree.entries) |e| {
        try testing.expect(!std.mem.eql(u8, e.path, seal.legacy_manifest_name));
        if (std.mem.eql(u8, e.path, ".env")) {
            saw_sealed = true;
            try testing.expectEqual(object.Mode.sealed, e.mode);
            const data = try store.readFileContent(e.blob);
            defer alloc.free(data);
            try testing.expect(std.mem.indexOf(u8, data, "sk-live-1") == null);
            try testing.expect(std.mem.indexOf(u8, data, "API_KEY=gr1:") != null);
        }
    }
    try testing.expect(saw_sealed);

    const st = try status(&store, work, alloc);
    defer {
        for (st) |e| alloc.free(e.path);
        alloc.free(st);
    }
    try testing.expectEqual(@as(usize, 0), st.len);

    var cache = try idx.Index.load(&store, alloc);
    defer cache.deinit();
    try testing.expect(!cache.map.contains(".env"));

    try work.deleteFile(io, ".env");
    try tmp.dir.createDirPath(io, "out");
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try materialize(&store, change.tree, out);
    const unsealed = try out.readFileAlloc(io, ".env", alloc, .unlimited);
    defer alloc.free(unsealed);
    try testing.expectEqualStrings("API_KEY=sk-live-1\n", unsealed);

    try restoreFile(&store, work, ".env");
    const back = try work.readFileAlloc(io, ".env", alloc, .unlimited);
    defer alloc.free(back);
    try testing.expectEqualStrings("API_KEY=sk-live-1\n", back);
}

test "checkout replaces symlinks without writing through them" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "out");
    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);

    try work.writeFile(io, .{ .sub_path = "a-target", .data = "target contents" });
    try work.symLink(io, "a-target", "z-link", .{});
    const linked = try store.readChange(try snapshot(&store, work, "Author <a@b>", "link", 1));
    defer object.freeChange(alloc, linked);
    try out.writeFile(io, .{ .sub_path = "z-link", .data = "regular file" });
    try materialize(&store, linked.tree, out);
    try materialize(&store, linked.tree, out);
    var link_target: [64]u8 = undefined;
    const length = try out.readLink(io, "z-link", &link_target);
    try testing.expectEqualStrings("a-target", link_target[0..length]);
    const first_target = try out.readFileAlloc(io, "a-target", alloc, .unlimited);
    defer alloc.free(first_target);
    try testing.expectEqualStrings("target contents", first_target);

    try work.deleteFile(io, "z-link");
    try work.writeFile(io, .{ .sub_path = "z-link", .data = "regular replacement" });
    const regular = try store.readChange(try snapshot(&store, work, "Author <a@b>", "file", 2));
    defer object.freeChange(alloc, regular);
    try checkout(&store, out, linked.tree, regular.tree);
    try testing.expectEqual(std.Io.File.Kind.file, (try out.statFile(io, "z-link", .{ .follow_symlinks = false })).kind);
    const replacement = try out.readFileAlloc(io, "z-link", alloc, .unlimited);
    defer alloc.free(replacement);
    try testing.expectEqualStrings("regular replacement", replacement);
    const second_target = try out.readFileAlloc(io, "a-target", alloc, .unlimited);
    defer alloc.free(second_target);
    try testing.expectEqualStrings("target contents", second_target);
}

test "restoreFile discards local edits to one file" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/sub/b.txt", .data = "original" });

    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);

    _ = try snapshot(&store, work, "Nico <n@x>", "init", 1_700_000_000);

    try tmp.dir.writeFile(io, .{ .sub_path = "work/sub/b.txt", .data = "corrupted" });
    try restoreFile(&store, work, "sub/b.txt");

    const got = try work.readFileAlloc(io, "sub/b.txt", alloc, .unlimited);
    defer alloc.free(got);
    try testing.expectEqualStrings("original", got);

    try testing.expectError(error.PathNotInHead, restoreFile(&store, work, "nope.txt"));
}

test "a nested repository is never captured" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try tmp.dir.createDirPath(io, "work/vendor/lib/src");
    try tmp.dir.createDirPath(io, "work/scratch/inner");
    try tmp.dir.createDirPath(io, "work/plain/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/a.txt", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/vendor/lib/.git", .data = "gitdir: /elsewhere\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/vendor/lib/src/x.c", .data = "int x;" });
    try tmp.dir.createDirPath(io, "work/scratch/inner/.sdt");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/scratch/inner/note.md", .data = "inner" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/scratch/keep.txt", .data = "kept" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/plain/deep/b.txt", .data = "b" });

    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);

    const st = try status(&store, work, alloc);
    defer {
        for (st) |e| alloc.free(e.path);
        alloc.free(st);
    }
    var saw_keep = false;
    var saw_deep = false;
    for (st) |e| {
        try testing.expect(std.mem.indexOf(u8, e.path, "vendor/lib/") == null);
        try testing.expect(std.mem.indexOf(u8, e.path, "scratch/inner") == null);
        if (std.mem.eql(u8, e.path, "scratch/keep.txt")) saw_keep = true;
        if (std.mem.eql(u8, e.path, "plain/deep/b.txt")) saw_deep = true;
    }
    try testing.expect(saw_keep);
    try testing.expect(saw_deep);
}
