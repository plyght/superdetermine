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
const git2 = @import("git2");
const proc = @import("proc.zig");

fn openGitRepository(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, path: []const u8) !?*git2.git_repository {
    const absolute = try dir.realPathFileAlloc(io, path, alloc);
    defer alloc.free(absolute);
    var repo: ?*git2.git_repository = null;
    if (git2.git_repository_open_ext(&repo, absolute.ptr, git2.GIT_REPOSITORY_OPEN_NO_SEARCH, null) != 0) return null;
    return repo;
}

fn submoduleHead(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, path: []const u8) !?[40]u8 {
    dir.access(io, ".git", .{}) catch return null;
    const repo = (try openGitRepository(io, alloc, dir, path)) orelse return null;
    defer git2.git_repository_free(repo);
    var id: git2.git_oid = undefined;
    if (git2.git_reference_name_to_id(&id, repo, "HEAD") != 0) return null;
    return std.fmt.bytesToHex(id.id[0..20], .lower);
}

fn openSubmoduleDir(io: std.Io, work_dir: std.Io.Dir, path: []const u8) !union(enum) { opened: std.Io.Dir, missing, blocked } {
    var dir = work_dir;
    var owns_dir = false;
    defer if (owns_dir) dir.close(io);
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidPath;
        const next = dir.openDir(io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            error.SymLinkLoop, error.NotDir => return .blocked,
            else => return err,
        };
        if (owns_dir) dir.close(io);
        dir = next;
        owns_dir = true;
    }
    owns_dir = false;
    return .{ .opened = dir };
}

const GitState = struct {
    const Pin = union(enum) { saved: Oid, indexed: [40]u8 };
    paths: std.StringHashMapUnmanaged(Pin) = .empty,
    eligible: std.StringHashMapUnmanaged(void) = .empty,
    listing: ?[]u8 = null,
    index: ?*git2.git_index = null,
    git_initialized: bool = false,

    fn load(self: *GitState, store: *Store, work_dir: std.Io.Dir, head_entries: []const object.TreeEntry) !void {
        const alloc = store.alloc;
        const io = store.io;
        for (head_entries) |entry| {
            if (entry.mode == .gitlink) try self.paths.put(alloc, entry.path, .{ .saved = entry.blob });
        }
        const has_git = if (work_dir.access(io, ".git", .{})) |_| true else |_| false;
        if (!has_git and self.paths.count() == 0) return;
        if (git2.git_libgit2_init() < 0) return error.GitError;
        self.git_initialized = true;
        if (!has_git) return;
        const repo = (try openGitRepository(io, alloc, work_dir, ".")) orelse return error.GitError;
        defer git2.git_repository_free(repo);
        if (git2.git_repository_index(&self.index, repo) != 0) return error.GitError;
        const absolute = try work_dir.realPathFileAlloc(io, ".", alloc);
        defer alloc.free(absolute);
        const result = try proc.capture(alloc, &.{ "git", "-C", absolute, "ls-files", "--cached", "--others", "--exclude-standard", "--exclude=.sdt/", "-z" }, "");
        self.listing = result.stdout;
        if (!result.ok()) return error.GitError;
        var listed = std.mem.splitScalar(u8, result.stdout, 0);
        while (listed.next()) |path| {
            if (path.len != 0) try self.includePath(alloc, path);
        }
        for (head_entries) |entry| try self.includePath(alloc, entry.path);
        for (0..git2.git_index_entrycount(self.index)) |i| {
            const entry = git2.git_index_get_byindex(self.index, i);
            if (entry.*.mode != git2.GIT_FILEMODE_COMMIT or git2.git_index_entry_stage(entry) != 0) continue;
            try self.paths.put(alloc, std.mem.span(entry.*.path), .{ .indexed = std.fmt.bytesToHex(entry.*.id.id[0..20], .lower) });
        }
    }

    fn includePath(self: *GitState, alloc: std.mem.Allocator, path: []const u8) !void {
        try self.eligible.put(alloc, path, {});
        // Keep ancestors traversable for tracked children of ignored directories.
        var parent = std.fs.path.dirnamePosix(path);
        while (parent) |dir| : (parent = std.fs.path.dirnamePosix(dir)) {
            try self.eligible.put(alloc, dir, {});
        }
    }

    fn isIgnored(self: *const GitState, rules: ignore.IgnoreList, path: []const u8, is_dir: bool) bool {
        return rules.decision(path, is_dir) orelse (self.listing != null and !self.eligible.contains(path));
    }

    fn deinit(self: *GitState, alloc: std.mem.Allocator) void {
        self.paths.deinit(alloc);
        self.eligible.deinit(alloc);
        if (self.listing) |listing| alloc.free(listing);
        if (self.index) |index| git2.git_index_free(index);
        if (self.git_initialized) _ = git2.git_libgit2_shutdown();
    }
};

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
    head_entries: []const object.TreeEntry,
    comptime persist: bool,
) ![]object.TreeEntry {
    const io = store.io;
    const alloc = store.alloc;
    const contentOid = if (persist) Store.writeFileContent else Store.hashFileContent;

    var gitlinks: GitState = .{};
    defer gitlinks.deinit(alloc);
    try gitlinks.load(store, work_dir, head_entries);

    var ignores = if (gitlinks.listing != null)
        try ignore.IgnoreList.load(alloc, work_dir, io)
    else
        try ignore.IgnoreList.loadMerged(alloc, work_dir, io);
    defer ignores.deinit();

    var entries: std.ArrayList(object.TreeEntry) = .empty;
    errdefer {
        for (entries.items) |e| alloc.free(e.path);
        entries.deinit(alloc);
    }

    var pins = gitlinks.paths.iterator();
    while (pins.next()) |item| {
        const rel_path = item.key_ptr.*;
        const head = switch (try openSubmoduleDir(io, work_dir, rel_path)) {
            .opened => |dir| resolve: {
                defer dir.close(io);
                break :resolve try submoduleHead(io, alloc, dir, ".");
            },
            .missing => if (item.value_ptr.* == .indexed) null else continue,
            .blocked => continue,
        };
        const blob = if (head) |sha| try contentOid(store, &sha) else switch (item.value_ptr.*) {
            .saved => |saved| saved,
            .indexed => |sha| try contentOid(store, &sha),
        };
        const path = try alloc.dupe(u8, rel_path);
        errdefer alloc.free(path);
        try entries.append(alloc, .{ .mode = .gitlink, .path = path, .blob = blob });
    }

    var walker = try work_dir.walkSelectively(alloc);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (gitlinks.paths.contains(entry.path)) continue;
                if (gitlinks.isIgnored(ignores, entry.path, true)) continue;
                if (isNestedRepo(io, work_dir, entry.path)) continue;
                try walker.enter(io, entry);
            },
            .file => {
                if (plan.isSource(entry.path)) continue;
                if (gitlinks.isIgnored(ignores, entry.path, false)) continue;
                try appendFile(store, work_dir, entry.path, cache, fresh, &entries, persist);
            },
            .sym_link => {
                if (plan.isSource(entry.path)) continue;
                if (gitlinks.isIgnored(ignores, entry.path, false)) continue;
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
    return captureEntriesWithDirty(store, work_dir, null);
}

pub fn captureEntriesWithDirty(store: *Store, work_dir: std.Io.Dir, dirty: ?*bool) ![]object.TreeEntry {
    return captureEntriesWithStatus(store, work_dir, dirty, null);
}

fn captureEntriesWithStatus(store: *Store, work_dir: std.Io.Dir, dirty: ?*bool, status_out: ?*?[]StatusEntry) ![]object.TreeEntry {
    var fresh = idx.Index.empty(store.alloc);
    defer fresh.deinit();
    const head = try readHeadTree(store);
    defer if (head) |tree| object.freeTree(store.alloc, tree);
    const before = if (head) |tree| tree.entries else &.{};
    const captured = try captureWithIndex(store, work_dir, &fresh, before);
    if (dirty) |out| {
        var changes: ContentChanges = .{ .before = before, .after = captured };
        out.* = changes.next() != null;
    }
    if (status_out) |out| out.* = compareStatus(store.alloc, before, captured) catch null;
    return captured;
}

fn readHeadTree(store: *Store) !?object.Tree {
    const branch = try store.headBranch();
    defer store.alloc.free(branch);
    if (!store.refExists(branch)) return null;
    const change = try store.readChange(try store.readRef(branch));
    defer object.freeChange(store.alloc, change);
    return try store.readTree(change.tree);
}

fn captureWithIndex(store: *Store, work_dir: std.Io.Dir, fresh: *idx.Index, head_entries: []const object.TreeEntry) ![]object.TreeEntry {
    var cache = try idx.Index.load(store, store.alloc);
    defer cache.deinit();

    var plan = try keyring.prepare(store, work_dir);
    defer plan.deinit();

    const entries = try scan(store, work_dir, &cache, fresh, &plan, head_entries, true);
    fresh.saveIfChanged(store, &cache) catch {};
    return entries;
}

pub fn freeTreeEntries(alloc: std.mem.Allocator, entries: []object.TreeEntry) void {
    freeEntries(alloc, entries);
}

pub fn captureScratchEntries(store: *Store, work_dir: std.Io.Dir) ![]object.TreeEntry {
    var plan = try keyring.prepare(store, work_dir);
    defer plan.deinit();
    return scan(store, work_dir, null, null, &plan, &.{}, false);
}

pub fn snapshot(store: *Store, work_dir: std.Io.Dir, author: []const u8, message: []const u8, timestamp: i64) !Oid {
    return snapshotWithStatus(store, work_dir, author, message, timestamp, null);
}

pub fn snapshotWithStatus(store: *Store, work_dir: std.Io.Dir, author: []const u8, message: []const u8, timestamp: i64, status_out: ?*?[]StatusEntry) !Oid {
    const alloc = store.alloc;
    const publication = try store.lockObjectPublication();
    defer publication.close(store.io);
    try store.beginSnapshotWrites();
    errdefer store.abortSnapshotWrites();

    var changes: ?[]StatusEntry = null;
    const entries = try captureEntriesWithStatus(store, work_dir, null, if (status_out == null) null else &changes);
    defer freeEntries(alloc, entries);
    errdefer if (changes) |rows| {
        for (rows) |row| alloc.free(row.path);
        alloc.free(rows);
    };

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
    try store.finishSnapshotWrites();
    try store.updateRef(branch, change_oid);
    if (status_out) |out| out.* = changes;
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
                    if (!before.blob.eql(after.blob) or before.mode != after.mode)
                        return .{ .entry = after, .kind = .modified };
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
    var head_tree = try readHeadTree(store);
    defer if (head_tree) |t| object.freeTree(store.alloc, t);
    const head_entries = if (head_tree) |t| t.entries else &.{};

    var fresh = idx.Index.empty(store.alloc);
    defer fresh.deinit();
    const work_entries = try captureWithIndex(store, work_dir, &fresh, head_entries);
    defer freeEntries(store.alloc, work_entries);

    const rows = try compareStatus(alloc, head_entries, work_entries);
    if (snapshot_out) |out| {
        out.* = .{ .tree = head_tree, .index = fresh };
        head_tree = null;
        fresh = idx.Index.empty(store.alloc);
    }
    return rows;
}

fn compareStatus(alloc: std.mem.Allocator, head_entries: []const object.TreeEntry, work_entries: []const object.TreeEntry) ![]StatusEntry {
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

    return results.toOwnedSlice(alloc);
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
    var head_map = std.StringHashMap(object.TreeEntry).init(alloc);
    defer head_map.deinit();
    for (head_entries) |e| try head_map.put(e.path, e);

    var work_map = std.StringHashMap(Oid).init(alloc);
    defer work_map.deinit();
    for (work_entries) |e| try work_map.put(e.path, e.blob);

    for (work_entries) |e| {
        if (head_map.get(e.path)) |head| {
            if (head.mode != e.mode or !head.blob.eql(e.blob)) try appendStatus(alloc, results, e.path, .modified);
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

pub const FreshCheckoutProgress = struct {
    context: *anyopaque,
    update: *const fn (*anyopaque, usize, usize) void,
};

pub fn materializeFresh(store: *Store, tree_oid: Oid, dest_dir: std.Io.Dir, progress: FreshCheckoutProgress) !void {
    const io = store.io;
    const tree = try store.readTree(tree_oid);
    defer object.freeTree(store.alloc, tree);
    var includes_sealed = false;
    for (tree.entries) |entry| {
        var components = std.mem.splitScalar(u8, entry.path, '/');
        const first = components.peek() orelse return error.InvalidCheckoutPath;
        if (std.ascii.eqlIgnoreCase(first, store_mod.dir_name) or std.ascii.eqlIgnoreCase(first, ".git"))
            return error.InvalidCheckoutPath;
        while (components.next()) |component| {
            if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..") or
                std.mem.indexOfScalar(u8, component, 0) != null) return error.InvalidCheckoutPath;
        }
        includes_sealed = includes_sealed or entry.mode == .sealed;
    }
    if (includes_sealed) return materialize(store, tree_oid, dest_dir);
    try checkCaseInsensitivePaths(io, store.alloc, dest_dir, tree.entries);

    progress.update(progress.context, 0, tree.entries.len);
    {
        var parents = std.StringHashMap(void).init(store.alloc);
        defer parents.deinit();
        for (tree.entries) |entry| try prepareFreshParents(io, dest_dir, &parents, entry.path);
    }

    const max_workers = 8;
    const worker_count = @min(max_workers, std.Thread.getCpuCount() catch 1);
    if (worker_count < 2 or tree.entries.len < 128) {
        for (tree.entries, 1..) |entry, i| {
            try writeFreshEntry(store, dest_dir, entry);
            progress.update(progress.context, i, tree.entries.len);
        }
        return;
    }

    var workers: [max_workers]FreshCheckoutWorker = undefined;
    var opened: usize = 0;
    defer for (workers[0..opened]) |*worker| worker.store.deinit();
    for (workers[0..worker_count]) |*worker| {
        worker.* = .{ .store = try store.openCheckoutReader(std.heap.smp_allocator) };
        opened += 1;
    }

    var schedule: FreshCheckoutSchedule = .{ .entries = tree.entries };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var spawned: usize = 0;
    for (workers[0..worker_count]) |*worker| {
        group.concurrent(io, FreshCheckoutWorker.run, .{ worker, dest_dir, &schedule }) catch break;
        spawned += 1;
    }
    if (spawned == 0) {
        for (tree.entries, 1..) |entry, i| {
            try writeFreshEntry(store, dest_dir, entry);
            progress.update(progress.context, i, tree.entries.len);
        }
        return;
    }
    while (true) {
        const epoch = schedule.epoch.load(.acquire);
        const done = schedule.done.load(.acquire);
        progress.update(progress.context, done, tree.entries.len);
        if (done == tree.entries.len or schedule.failed.load(.acquire)) break;
        try io.futexWait(u32, &schedule.epoch.raw, epoch);
    }
    try group.await(io);
    for (workers[0..spawned]) |worker| if (worker.failure) |e| return e;
}

const FreshCheckoutSchedule = struct {
    entries: []const object.TreeEntry,
    next: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(usize) = .init(0),
    epoch: std.atomic.Value(u32) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn notify(self: *FreshCheckoutSchedule, io: std.Io) void {
        _ = self.epoch.fetchAdd(1, .release);
        io.futexWake(u32, &self.epoch.raw, 1);
    }
};

const FreshCheckoutWorker = struct {
    store: Store,
    failure: ?anyerror = null,

    fn run(self: *FreshCheckoutWorker, dest_dir: std.Io.Dir, schedule: *FreshCheckoutSchedule) void {
        const batch_size = 8;
        const progress_interval = 256;
        while (!schedule.failed.load(.acquire)) {
            const start = schedule.next.fetchAdd(batch_size, .monotonic);
            if (start >= schedule.entries.len) return;
            const end = @min(start + batch_size, schedule.entries.len);
            for (schedule.entries[start..end]) |entry| {
                if (schedule.failed.load(.acquire)) return;
                writeFreshEntry(&self.store, dest_dir, entry) catch |e| {
                    self.failure = e;
                    schedule.failed.store(true, .release);
                    schedule.notify(self.store.io);
                    return;
                };
            }
            const old = schedule.done.fetchAdd(end - start, .release);
            const complete = old + end - start;
            if (complete == schedule.entries.len or complete / progress_interval != old / progress_interval)
                schedule.notify(self.store.io);
        }
    }
};

fn prepareFreshParents(io: std.Io, dest_dir: std.Io.Dir, parents: *std.StringHashMap(void), path: []const u8) !void {
    const parent = std.fs.path.dirnamePosix(path) orelse return;
    if (parents.contains(parent)) return;
    try prepareFreshParents(io, dest_dir, parents, parent);
    try dest_dir.createDir(io, parent, .default_dir);
    try parents.put(parent, {});
}

fn checkCaseInsensitivePaths(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, entries: []const object.TreeEntry) !void {
    const exact = dir.statFile(io, store_mod.dir_name, .{ .follow_symlinks = false }) catch return;
    const folded = dir.statFile(io, ".SDT", .{ .follow_symlinks = false }) catch return;
    if (exact.inode == folded.inode) try validateCaseFoldedPaths(alloc, entries);
}

fn validateCaseFoldedPaths(alloc: std.mem.Allocator, entries: []const object.TreeEntry) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const paths_alloc = arena.allocator();
    var seen = std.StringHashMap([]const u8).init(alloc);
    defer seen.deinit();
    for (entries) |entry| {
        const folded = try std.ascii.allocLowerString(paths_alloc, entry.path);
        var path: ?[]const u8 = entry.path;
        while (path) |name| : (path = std.fs.path.dirnamePosix(name)) {
            const slot = try seen.getOrPut(folded[0..name.len]);
            if (slot.found_existing) {
                if (!std.mem.eql(u8, name, slot.value_ptr.*)) return error.CheckoutPathCollision;
                break;
            }
            slot.value_ptr.* = name;
        }
    }
}

fn writeFreshEntry(store: *Store, dest_dir: std.Io.Dir, entry: object.TreeEntry) !void {
    const io = store.io;
    if (entry.mode == .gitlink) return dest_dir.createDir(io, entry.path, .default_dir);

    const raw = try store.readVerifiedRawLocal(entry.blob);
    defer store.alloc.free(raw);
    const blob = try object.Blob.decode(store.alloc, raw);
    defer store.alloc.free(blob.chunks);
    if (entry.mode == .symlink) {
        if (blob.chunks.len != 1) return error.InvalidSymlinkTarget;
        const link = try store.readVerifiedRawLocal(blob.chunks[0]);
        defer store.alloc.free(link);
        if (link.len != blob.total_size) return error.InvalidSymlinkTarget;
        return dest_dir.symLink(io, link, entry.path, .{});
    }

    const file = try dest_dir.createFile(io, entry.path, .{
        .exclusive = true,
        .permissions = if (entry.mode == .executable) .executable_file else .default_file,
    });
    defer file.close(io);
    var total: u64 = 0;
    for (blob.chunks) |id| {
        const content = try store.readVerifiedRawLocal(id);
        defer store.alloc.free(content);
        if (content.len > blob.total_size - total) return error.InvalidBlobSize;
        try file.writeStreamingAll(io, content);
        total += content.len;
    }
    if (total != blob.total_size) return error.InvalidBlobSize;
    if (entry.mode == .executable) try setCheckoutMode(io, dest_dir, entry.path, entry.mode);
}

test "case-folded checkout rejects colliding names and directory prefixes" {
    const alloc = std.testing.allocator;
    const blob = Oid.zero();
    const upper: object.TreeEntry = .{ .mode = .regular, .path = "Dir/a", .blob = blob };
    const lower: object.TreeEntry = .{ .mode = .regular, .path = "dir/b", .blob = blob };
    const neighbor: object.TreeEntry = .{ .mode = .regular, .path = "Dir/b", .blob = blob };
    try std.testing.expectError(error.CheckoutPathCollision, validateCaseFoldedPaths(alloc, &.{ upper, lower }));
    try validateCaseFoldedPaths(alloc, &.{ upper, neighbor });
}

test "fresh native checkout reads packed data and preserves file types" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    try store.beginImportPack();
    const content = "standalone file\n";
    const file_blob = try store.writeFileContent(content);
    const symlink_blob = try store.writeFileContent("wide/file-000");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var entries: [131]object.TreeEntry = undefined;
    entries[0] = .{ .mode = .symlink, .path = "alias", .blob = symlink_blob };
    entries[1] = .{ .mode = .gitlink, .path = "external", .blob = file_blob };
    for (entries[2..], 0..) |*entry, i| {
        entry.* = .{
            .mode = if (i == 0) .executable else .regular,
            .path = try std.fmt.allocPrint(arena.allocator(), "wide/file-{d:0>3}", .{i}),
            .blob = file_blob,
        };
    }
    const tree = try store.writeTree(.{ .entries = &entries });
    try store.finishImportPack();

    var completed: usize = 0;
    try materializeFresh(&store, tree, tmp.dir, .{ .context = &completed, .update = (struct {
        fn update(context: *anyopaque, done: usize, _: usize) void {
            const observed: *usize = @ptrCast(@alignCast(context));
            observed.* = done;
        }
    }).update });
    try std.testing.expectEqual(entries.len, completed);
    const stat = try tmp.dir.statFile(io, "wide/file-000", .{});
    if (std.Io.File.Permissions.has_executable_bit) try std.testing.expect(stat.permissions.toMode() & 0o100 != 0);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(content, try tmp.dir.readFile(io, "alias", &buf));
    const external = try tmp.dir.openDir(io, "external", .{});
    external.close(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".git", .{}));
}

/// Move `dest_dir` from `from_tree` to `to_tree`: drop every path the old tree
/// tracked and the new one does not, prune the directories that leaves empty,
/// then write the new tree's files.
///
/// Only paths recorded in `from_tree` are ever deleted, so untracked and ignored
/// files survive a checkout. Passing `null` for `from_tree` deletes nothing,
/// which is what filling a fresh directory wants.
pub fn checkout(store: *Store, dest_dir: std.Io.Dir, from_tree: ?Oid, to_tree: Oid) !void {
    return checkoutImpl(store, dest_dir, from_tree, to_tree, false);
}

pub fn checkoutForSwitch(store: *Store, dest_dir: std.Io.Dir, from_tree: ?Oid, to_tree: Oid) !void {
    if (from_tree) |from| if (from.eql(to_tree)) return;
    return checkoutImpl(store, dest_dir, from_tree, to_tree, true);
}

fn checkoutImpl(store: *Store, dest_dir: std.Io.Dir, from_tree: ?Oid, to_tree: Oid, comptime switching: bool) !void {
    const io = store.io;
    const alloc = store.alloc;

    const target = try store.readTree(to_tree);
    defer object.freeTree(alloc, target);
    if (switching) try checkCaseInsensitivePaths(io, alloc, dest_dir, target.entries);
    try lazy.ensureEntries(store, target.entries);

    var previous: ?object.Tree = null;
    defer if (previous) |p| object.freeTree(alloc, p);
    if (from_tree) |f| {
        if (!f.eql(to_tree)) previous = if (switching) try store.readTree(f) else store.readTree(f) catch null;
    }

    var want = std.StringHashMap(object.Mode).init(alloc);
    defer want.deinit();
    var old = std.StringHashMap(object.TreeEntry).init(alloc);
    defer old.deinit();

    if (switching) {
        const files = if (previous) |p| p.entries else &.{};
        try old.ensureTotalCapacity(@intCast(files.len));
        for (files) |e| old.putAssumeCapacity(e.path, e);
        for (target.entries) |e| {
            if (sameCheckoutEntry(old.get(e.path), e)) continue;
            try checkSwitchPath(io, alloc, dest_dir, &old, e);
        }
    }
    if (previous) |p| {
        try want.ensureTotalCapacity(@intCast(target.entries.len));
        for (target.entries) |e| want.putAssumeCapacity(e.path, e.mode);
        if (switching) for (p.entries) |e| {
            if (!want.contains(e.path) and e.mode != .sealed) {
                _ = try checkSwitchParents(io, dest_dir, &old, e.path, false);
            }
        };
        for (p.entries) |e| {
            if (want.get(e.path)) |mode| {
                if (e.mode == .gitlink and mode != .gitlink) dest_dir.deleteDir(io, e.path) catch {};
                continue;
            }
            if (e.mode == .sealed) continue;
            if (e.mode == .gitlink) {
                dest_dir.deleteDir(io, e.path) catch {};
                continue;
            }
            dest_dir.deleteFile(io, e.path) catch {};
        }
        if (switching) for (p.entries) |e| {
            if (!want.contains(e.path)) {
                var parent = std.fs.path.dirnamePosix(e.path);
                while (parent) |dir| : (parent = std.fs.path.dirnamePosix(dir)) {
                    const mode = want.get(dir) orelse continue;
                    if (mode != .gitlink) pruneEmptyDirs(io, dest_dir, e.path, &want, dir);
                    break;
                }
            }
        };
    }

    var key: ?seal.RepoKey = null;
    var key_loaded = false;
    var last_dir: ?[]const u8 = null;
    var cached: ?struct { blob: Oid, data: []u8 } = null;
    defer if (cached) |entry| alloc.free(entry.data);
    for (target.entries) |e| {
        if (switching) {
            const before = old.get(e.path);
            if (sameCheckoutEntry(before, e)) continue;
            if (before) |entry| {
                if (isRegularMode(entry.mode) and isRegularMode(e.mode) and entry.blob.eql(e.blob)) {
                    if (try statSwitchPath(io, dest_dir, e.path)) |stat| {
                        if (stat.kind == .file and stat.nlink <= 1) {
                            try setCheckoutMode(io, dest_dir, e.path, e.mode);
                            continue;
                        }
                    }
                }
            }
            if (e.mode != .gitlink) dest_dir.deleteDir(io, e.path) catch {};
        }
        if (e.mode == .gitlink) {
            try checkoutGitlink(io, dest_dir, e.path);
            continue;
        }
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
        const file: std.Io.Dir.WriteFileOptions = .{
            .sub_path = e.path,
            .data = cached.?.data,
            .flags = .{ .permissions = if (e.mode == .executable) .executable_file else .default_file },
        };
        writeCheckoutFile(io, dest_dir, file) catch |err| {
            if (err != error.FileNotFound or parent == null) return err;
            try dest_dir.createDirPath(io, parent.?);
            try writeCheckoutFile(io, dest_dir, file);
        };
        if (e.mode == .executable or (switching and e.mode == .regular and
            (if (old.get(e.path)) |before| before.mode == .executable else false)))
            try setCheckoutMode(io, dest_dir, e.path, e.mode);
    }

    if (previous) |p| for (p.entries) |e| {
        if (want.contains(e.path)) continue;
        pruneEmptyDirs(io, dest_dir, e.path, &want, null);
    };
}

fn sameCheckoutEntry(before: ?object.TreeEntry, after: object.TreeEntry) bool {
    const old = before orelse return false;
    return old.mode == after.mode and old.blob.eql(after.blob);
}

fn isRegularMode(mode: object.Mode) bool {
    return mode == .regular or mode == .executable;
}

fn setCheckoutMode(io: std.Io, dir: std.Io.Dir, path: []const u8, mode: object.Mode) !void {
    if (!std.Io.File.Permissions.has_executable_bit) return;
    const file = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const existing = (try file.stat(io)).permissions.toMode();
    const desired = if (mode == .executable)
        existing | ((existing & 0o444) >> 2) | 0o100
    else
        existing & ~@as(@TypeOf(existing), 0o111);
    if (desired != existing) try file.setPermissions(io, .fromMode(desired));
}

fn statSwitchPath(io: std.Io, dir: std.Io.Dir, path: []const u8) !?std.Io.File.Stat {
    return dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
}

fn checkSwitchParents(io: std.Io, dir: std.Io.Dir, old: *const std.StringHashMap(object.TreeEntry), path: []const u8, replacing: bool) !bool {
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, start, '/')) |end| {
        const p = path[0..end];
        start = end + 1;
        const stat = (try statSwitchPath(io, dir, p)) orelse return false;
        if (stat.kind == .directory) {
            if (replacing and (if (old.get(p)) |entry| entry.mode == .gitlink else false)) return error.CheckoutWouldOverwriteUntracked;
            continue;
        }
        const tracked = old.get(p) orelse return error.CheckoutWouldOverwriteUntracked;
        if (!replacing or tracked.mode == .sealed or tracked.mode == .gitlink) return error.CheckoutWouldOverwriteUntracked;
        return true;
    }
    return false;
}

fn checkSwitchPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, old: *const std.StringHashMap(object.TreeEntry), entry: object.TreeEntry) !void {
    if (try checkSwitchParents(io, dir, old, entry.path, true)) return;
    const stat = (try statSwitchPath(io, dir, entry.path)) orelse return;
    if (stat.kind != .directory) {
        if (!old.contains(entry.path)) return error.CheckoutWouldOverwriteUntracked;
        return;
    }
    if (entry.mode == .gitlink and (if (old.get(entry.path)) |tracked| tracked.mode == .gitlink else false)) return;

    const existing = try dir.openDir(io, entry.path, .{ .iterate = true, .follow_symlinks = false });
    defer existing.close(io);
    var walker = try existing.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |item| {
        if (item.kind == .directory) {
            const child = try item.dir.openDir(io, item.basename, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(io);
            var children = child.iterate();
            if (try children.next(io) == null) return error.CheckoutWouldOverwriteUntracked;
            continue;
        }
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ entry.path, item.path });
        const tracked = old.get(path) orelse return error.CheckoutWouldOverwriteUntracked;
        if (tracked.mode == .sealed or tracked.mode == .gitlink) return error.CheckoutWouldOverwriteUntracked;
    }
}

pub fn checkoutGitlink(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    if (dir.statFile(io, path, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .directory) return;
        try dir.deleteFile(io, path);
    } else |err| if (err != error.FileNotFound) return err;
    try dir.createDirPath(io, path);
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
        if (stat.kind == .sym_link or (stat.kind == .file and stat.nlink > 1)) {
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

fn pruneEmptyDirs(io: std.Io, dest_dir: std.Io.Dir, rel_path: []const u8, want: *const std.StringHashMap(object.Mode), stop_after: ?[]const u8) void {
    var dir = std.fs.path.dirnamePosix(rel_path);
    while (dir) |d| : (dir = std.fs.path.dirnamePosix(d)) {
        if (want.get(d)) |mode| if (mode == .gitlink) return;
        dest_dir.deleteDir(io, d) catch return;
        if (stop_after) |stop| if (std.mem.eql(u8, d, stop)) return;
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
            if (e.mode == .gitlink) return checkoutGitlink(io, work_dir, rel_path);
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

test "native snapshots preserve staged and checked-out submodule commits" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try testing.expect(git2.git_libgit2_init() > 0);
    defer _ = git2.git_libgit2_shutdown();
    const absolute = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(absolute);
    var repo: ?*git2.git_repository = null;
    try testing.expectEqual(0, git2.git_repository_init(&repo, absolute.ptr, 0));
    defer git2.git_repository_free(repo);
    var index: ?*git2.git_index = null;
    try testing.expectEqual(0, git2.git_repository_index(&index, repo));
    defer git2.git_index_free(index);
    var entry = std.mem.zeroes(git2.git_index_entry);
    entry.mode = git2.GIT_FILEMODE_COMMIT;
    entry.path = "vendor/dep";
    const indexed_sha = "1234567890abcdef1234567890abcdef12345678";
    try testing.expectEqual(0, git2.git_oid_fromstr(&entry.id, indexed_sha));
    try testing.expectEqual(0, git2.git_index_add(index, &entry));
    try testing.expectEqual(0, git2.git_index_write(index));

    const initial = try snapshot(&store, tmp.dir, "Author", "Indexed dependency", 1);
    const initial_change = try store.readChange(initial);
    defer object.freeChange(alloc, initial_change);
    const initial_tree = try store.readTree(initial_change.tree);
    defer object.freeTree(alloc, initial_tree);
    try testing.expectEqual(1, initial_tree.entries.len);
    try testing.expectEqual(object.Mode.gitlink, initial_tree.entries[0].mode);
    try testing.expectEqualStrings("vendor/dep", initial_tree.entries[0].path);
    const initial_content = try store.readFileContent(initial_tree.entries[0].blob);
    defer alloc.free(initial_content);
    try testing.expectEqualStrings(indexed_sha, initial_content);

    try materialize(&store, initial_change.tree, tmp.dir);
    var child: ?*git2.git_repository = null;
    const child_path = try tmp.dir.realPathFileAlloc(io, "vendor/dep", alloc);
    defer alloc.free(child_path);
    try testing.expectEqual(0, git2.git_repository_init(&child, child_path.ptr, 0));
    defer git2.git_repository_free(child);
    var child_index: ?*git2.git_index = null;
    try testing.expectEqual(0, git2.git_repository_index(&child_index, child));
    defer git2.git_index_free(child_index);
    var child_tree_id: git2.git_oid = undefined;
    try testing.expectEqual(0, git2.git_index_write_tree(&child_tree_id, child_index));
    var child_tree: ?*git2.git_tree = null;
    try testing.expectEqual(0, git2.git_tree_lookup(&child_tree, child, &child_tree_id));
    defer git2.git_tree_free(child_tree);
    var signature: ?*git2.git_signature = null;
    try testing.expectEqual(0, git2.git_signature_new(&signature, "Author", "author@example.com", 1, 0));
    defer git2.git_signature_free(signature);
    var child_commit: git2.git_oid = undefined;
    try testing.expectEqual(0, git2.git_commit_create(&child_commit, child, "HEAD", signature, signature, null, "Child commit", child_tree, 0, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "vendor/dep/local", .data = "outside the parent snapshot" });

    const updated = try captureEntries(&store, tmp.dir);
    defer freeEntries(alloc, updated);
    try testing.expectEqual(1, updated.len);
    try testing.expectEqual(object.Mode.gitlink, updated[0].mode);
    const updated_content = try store.readFileContent(updated[0].blob);
    defer alloc.free(updated_content);
    const expected = std.fmt.bytesToHex(child_commit.id[0..20], .lower);
    try testing.expectEqualStrings(&expected, updated_content);

    var native = testing.tmpDir(.{});
    defer native.cleanup();
    try materialize(&store, initial_change.tree, native.dir);
    const recaptured = try captureEntries(&store, native.dir);
    defer freeEntries(alloc, recaptured);
    try testing.expectEqual(1, recaptured.len);
    try testing.expectEqual(object.Mode.gitlink, recaptured[0].mode);
    try testing.expect(recaptured[0].blob.eql(initial_tree.entries[0].blob));
}

test "snapshot batches new native objects before publishing a readable ref" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    var reader = try Store.open(io, alloc, tmp.dir);
    defer reader.deinit();

    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);
    try work.writeFile(io, .{ .sub_path = "seed", .data = "small native save" });
    const seed = try snapshot(&store, work, "Test <t@example.com>", "small", 1);
    const before = try reader.packedIds();
    defer alloc.free(before);
    try testing.expectEqual(@as(usize, 0), before.len);

    for (0..40) |i| {
        var path_buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "file-{d:0>2}", .{i});
        try work.writeFile(io, .{ .sub_path = path, .data = path });
    }
    var reported: ?[]StatusEntry = null;
    const tip = try snapshotWithStatus(&store, work, "Test <t@example.com>", "large", 2, &reported);
    const changes = reported orelse return error.TestUnexpectedResult;
    defer {
        for (changes) |change| alloc.free(change.path);
        alloc.free(changes);
    }
    try testing.expectEqual(@as(usize, 40), changes.len);
    for (changes) |change| try testing.expectEqual(ChangeKind.added, change.kind);
    try testing.expectEqual(tip, try reader.readRef("main"));
    const change = try reader.readChange(tip);
    defer object.freeChange(alloc, change);
    try testing.expectEqualSlices(Oid, &.{seed}, change.parents);
    const tree = try reader.readTree(change.tree);
    defer object.freeTree(alloc, tree);
    try testing.expectEqual(@as(usize, 41), tree.entries.len);
    for (tree.entries[0..40]) |entry| {
        const content = try reader.readFileContent(entry.blob);
        defer alloc.free(content);
        try testing.expectEqualStrings(entry.path, content);
    }
    const packed_ids = try reader.packedIds();
    defer alloc.free(packed_ids);
    try testing.expect(packed_ids.len > 60);
}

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

test "native capture honors Git exclusions without dropping tracked files or SDT overrides" {
    const io = testing.io;
    const alloc = testing.allocator;
    for ([_]bool{ false, true }) |separate_git_dir| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "work/nested");
        try tmp.dir.createDirPath(io, "work/build");
        var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
        defer work.close(io);
        var store = try Store.init(io, alloc, work);
        defer store.deinit();

        try testing.expect(git2.git_libgit2_init() > 0);
        defer _ = git2.git_libgit2_shutdown();
        const absolute = try work.realPathFileAlloc(io, ".", alloc);
        defer alloc.free(absolute);
        var repo: ?*git2.git_repository = null;
        if (separate_git_dir) {
            try tmp.dir.createDirPath(io, "metadata");
            const metadata = try tmp.dir.realPathFileAlloc(io, "metadata", alloc);
            defer alloc.free(metadata);
            var options = std.mem.zeroes(git2.git_repository_init_options);
            try testing.expectEqual(0, git2.git_repository_init_options_init(&options, git2.GIT_REPOSITORY_INIT_OPTIONS_VERSION));
            options.flags = git2.GIT_REPOSITORY_INIT_NO_DOTGIT_DIR;
            options.workdir_path = absolute.ptr;
            try testing.expectEqual(0, git2.git_repository_init_ext(&repo, metadata.ptr, &options));
        } else try testing.expectEqual(0, git2.git_repository_init(&repo, absolute.ptr, 0));
        defer git2.git_repository_free(repo);
        var index: ?*git2.git_index = null;
        try testing.expectEqual(0, git2.git_repository_index(&index, repo));
        defer git2.git_index_free(index);

        for ([_][]const u8{ "build/tracked", "tracked.log", "explicit.log" }) |path| {
            try work.writeFile(io, .{ .sub_path = path, .data = "tracked" });
            const path_z = try alloc.dupeSentinel(u8, path, 0);
            defer alloc.free(path_z);
            try testing.expectEqual(0, git2.git_index_add_bypath(index, path_z.ptr));
        }
        try testing.expectEqual(0, git2.git_index_write(index));
        // This path is tracked only by SDT, not by Git's index.
        try work.writeFile(io, .{ .sub_path = "build/native", .data = "native" });
        _ = try snapshot(&store, work, "Author", "Before ignore rules", 1);

        // This child is tracked only by Git, not by the previous SDT snapshot.
        try work.writeFile(io, .{ .sub_path = "build/staged", .data = "staged" });
        try testing.expectEqual(0, git2.git_index_add_bypath(index, "build/staged"));
        try testing.expectEqual(0, git2.git_index_write(index));

        try work.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\nbuild/\n*.root\n" });
        try work.writeFile(io, .{ .sub_path = "nested/.gitignore", .data = "/local\n*.tmp\n!keep.tmp\n!keep.root\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = if (separate_git_dir) "metadata/info/exclude" else "work/.git/info/exclude", .data = "info-only\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "global-ignore", .data = "*.global\n" });
        const global_ignore = try tmp.dir.realPathFileAlloc(io, "global-ignore", alloc);
        defer alloc.free(global_ignore);
        var config: ?*git2.git_config = null;
        try testing.expectEqual(0, git2.git_repository_config(&config, repo));
        defer git2.git_config_free(config);
        try testing.expectEqual(0, git2.git_config_set_string(config, "core.excludesFile", global_ignore.ptr));
        try work.writeFile(io, .{ .sub_path = ".sdtignore", .data = "explicit.log\n!rescue.log\n!rescue.global\n" });
        for ([_][]const u8{
            "drop.log",     "drop.root",       "drop.global",     "info-only",        "build/untracked",
            "nested/local", "nested/drop.tmp", "nested/keep.tmp", "nested/keep.root", "local",
            "rescue.log",   "rescue.global",   "line\nbreak",     "line\nbreak.log",
        }) |path| try work.writeFile(io, .{ .sub_path = path, .data = path });
        try work.symLink(io, "local", "ignored.log", .{});
        try work.symLink(io, "local", "kept-link", .{});

        const expected = [_][]const u8{
            ".gitignore",  ".sdtignore",  "build/native",      "build/staged",     "build/tracked",   "kept-link",
            "line\nbreak", "local",       "nested/.gitignore", "nested/keep.root", "nested/keep.tmp", "rescue.global",
            "rescue.log",  "tracked.log",
        };
        const captured = try captureEntries(&store, work);
        defer freeEntries(alloc, captured);
        try testing.expectEqual(expected.len, captured.len);
        for (expected, captured) |path, entry| try testing.expectEqualStrings(path, entry.path);

        const rows = try status(&store, work, alloc);
        defer {
            for (rows) |row| alloc.free(row.path);
            alloc.free(rows);
        }
        for (rows) |row| {
            // The explicit SDT exclusion removes an already captured path.
            if (std.mem.eql(u8, row.path, "explicit.log")) continue;
            var found = false;
            for (expected) |path| found = found or std.mem.eql(u8, path, row.path);
            try testing.expect(found);
        }

        const saved = try snapshot(&store, work, "Author", "After ignore rules", 2);
        const change = try store.readChange(saved);
        defer object.freeChange(alloc, change);
        const tree = try store.readTree(change.tree);
        defer object.freeTree(alloc, tree);
        try testing.expectEqual(expected.len, tree.entries.len);
        for (expected, tree.entries) |path, entry| try testing.expectEqualStrings(path, entry.path);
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
