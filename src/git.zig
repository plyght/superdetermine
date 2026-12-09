const std = @import("std");
const cdc = @import("cdc.zig");
const repeat = @import("repeat.zig").repeat;
const oid = @import("oid.zig");
const object = @import("object.zig");
const proc = @import("proc.zig");
const lfs = @import("lfs.zig");
const ui = @import("ui.zig");
const branches = @import("branches.zig");
const oplog = @import("oplog.zig");
const config = @import("config.zig");
const apricot = @import("apricot");
const facade = apricot.git_facade;
const contract = apricot.adapter;
const Store = @import("store.zig").Store;
const PackCompressor = @import("store.zig").PackCompressor;
const Oid = oid.Oid;

const c = @import("git2");

pub const Error = error{ GitError, NotFastForward };

/// Set by the last import/push so the CLI can report LFS work without having to
/// re-open a session: pointers that stayed pointers, and objects uploaded.
pub var lfs_unresolved: usize = 0;
pub var lfs_uploaded: usize = 0;

/// Live progress for the mirror-and-push path, set by a command that wants
/// those steps to report themselves. Mirroring a long history walks every file
/// of every saved state and the push that follows packs and uploads all of it,
/// so without a row on screen a big first push is indistinguishable from a hang.
pub var live_progress: ?*Progress = null;

/// Tree entries walked, and blobs actually read and compressed, during the last
/// export. They diverge exactly where the blob cache spared work: every saved
/// state carries a full tree, so a file that never changed must cost one blob,
/// not one per state.
pub var exported_files: u64 = 0;
pub var exported_blobs: u64 = 0;

var init_done: bool = false;

fn ensureInit() void {
    if (!init_done) {
        _ = c.git_libgit2_init();
        init_done = true;
    }
}

pub fn shutdown() void {
    _ = c.git_libgit2_shutdown();
}

var last_err_buf: [1024]u8 = undefined;
var last_err_len: usize = 0;

/// The text of the last libgit2 failure (or a message sdt recorded itself), so
/// the CLI can say what actually went wrong instead of "it failed".
pub fn lastError() []const u8 {
    return last_err_buf[0..last_err_len];
}

pub fn recordError(msg: []const u8) void {
    const n = @min(msg.len, last_err_buf.len);
    @memcpy(last_err_buf[0..n], msg[0..n]);
    last_err_len = n;
}

fn recordLibgitError() void {
    last_err_len = 0;
    const e = c.git_error_last();
    if (e == null) return;
    const m = e.*.message;
    if (m == null) return;
    recordError(std.mem.span(m));
}

fn check(rc: c_int) Error!void {
    if (rc != 0) {
        recordLibgitError();
        return Error.GitError;
    }
}

/// Git-side commits an export would drop, captured when a branch update is not
/// a fast-forward. Reported instead of being overwritten: history that git has
/// and sdt does not is still history, and losing it silently is not an option.
pub const AtRisk = struct {
    branch_buf: [256]u8 = undefined,
    branch_len: usize = 0,
    ids: [8][40]u8 = undefined,
    subject_bufs: [8][80]u8 = undefined,
    subject_lens: [8]usize = @as([8]usize, @splat(0)),
    shown: usize = 0,
    total: usize = 0,

    pub fn branch(self: *const AtRisk) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }

    pub fn id(self: *const AtRisk, i: usize) []const u8 {
        return self.ids[i][0..];
    }

    pub fn subject(self: *const AtRisk, i: usize) []const u8 {
        return self.subject_bufs[i][0..self.subject_lens[i]];
    }
};

pub var at_risk: AtRisk = .{};

fn recordAtRisk(repo: ?*c.git_repository, old: *const c.git_oid, new_tip: *const c.git_oid, branch: []const u8) void {
    at_risk = .{};
    const bn = @min(branch.len, at_risk.branch_buf.len);
    @memcpy(at_risk.branch_buf[0..bn], branch[0..bn]);
    at_risk.branch_len = bn;

    var walk: ?*c.git_revwalk = null;
    if (c.git_revwalk_new(&walk, repo) != 0) return;
    defer c.git_revwalk_free(walk);
    _ = c.git_revwalk_sorting(walk, c.GIT_SORT_TOPOLOGICAL);
    if (c.git_revwalk_push(walk, old) != 0) return;
    _ = c.git_revwalk_hide(walk, new_tip);

    var woid: c.git_oid = undefined;
    while (c.git_revwalk_next(&woid, walk) == 0) {
        at_risk.total += 1;
        const i = at_risk.shown;
        if (i >= at_risk.ids.len) continue;
        at_risk.ids[i] = gitOidHex(&woid);
        var commit: ?*c.git_commit = null;
        if (c.git_commit_lookup(&commit, repo, &woid) == 0) {
            defer c.git_commit_free(commit);
            const sm = c.git_commit_summary(commit);
            if (sm != null) {
                const text = std.mem.span(sm);
                const n = @min(text.len, at_risk.subject_bufs[i].len);
                @memcpy(at_risk.subject_bufs[i][0..n], text[0..n]);
                at_risk.subject_lens[i] = n;
            }
        }
        at_risk.shown += 1;
    }
}

/// Refuse to move `ref_name` to `new_tip` when that would orphan commits: the
/// update is allowed only when the current tip is an ancestor of the new one.
fn guardFastForward(
    repo: ?*c.git_repository,
    ref_name: [*:0]const u8,
    new_tip: *const c.git_oid,
    branch: []const u8,
) Error!void {
    var old: c.git_oid = undefined;
    if (c.git_reference_name_to_id(&old, repo, ref_name) != 0) return;
    if (c.git_oid_equal(&old, new_tip) != 0) return;
    if (c.git_graph_descendant_of(repo, new_tip, &old) == 1) return;
    recordAtRisk(repo, &old, new_tip, branch);
    recordError("the git branch has commits that superdetermine does not have");
    return Error.NotFastForward;
}

const CredState = struct {
    token: ?[*:0]const u8 = null,
};
var g_cred: CredState = .{};

fn envToken() ?[*:0]const u8 {
    return proc.envToken();
}

const Cred = proc.Cred;

var g_helper: ?Cred = null;
var g_helper_tried: bool = false;

fn resetCredCache() void {
    if (g_helper) |hc| hc.free();
    g_helper = null;
    g_helper_tried = false;
}

fn credentialsCb(
    out: [*c]?*c.git_credential,
    url: [*c]const u8,
    username_from_url: [*c]const u8,
    allowed_types: c_uint,
    payload: ?*anyopaque,
) callconv(.c) c_int {
    _ = payload;
    if ((allowed_types & @as(c_uint, c.GIT_CREDENTIAL_USERPASS_PLAINTEXT)) != 0) {
        if (g_cred.token) |tok| {
            return c.git_credential_userpass_plaintext_new(out, tok, "x-oauth-basic");
        }
        if (!g_helper_tried) {
            g_helper_tried = true;
            if (url != null) {
                g_helper = proc.credentialFill(std.mem.span(url));
            }
        }
        if (g_helper) |hc| {
            return c.git_credential_userpass_plaintext_new(out, hc.user.ptr, hc.pass.ptr);
        }
    }
    if ((allowed_types & @as(c_uint, c.GIT_CREDENTIAL_SSH_KEY)) != 0) {
        const user: [*c]const u8 = if (username_from_url != null) username_from_url else "git";
        return c.git_credential_ssh_key_from_agent(out, user);
    }
    return -1;
}

pub const Phase = enum {
    receiving,
    resolving,
    checking_out,
    indexing,
    importing,
    exporting,
    packing,
    sending,

    fn live(self: Phase) []const u8 {
        return switch (self) {
            .receiving => "receiving objects",
            .resolving => "resolving deltas",
            .checking_out => "checking out",
            .indexing => "indexing file content",
            .importing => "importing history",
            .exporting => "mirroring history",
            .packing => "packing objects",
            .sending => "sending objects",
        };
    }

    fn past(self: Phase) []const u8 {
        return switch (self) {
            .receiving => "received",
            .resolving => "resolved",
            .checking_out => "checked out",
            .indexing => "indexed",
            .importing => "imported",
            .exporting => "mirrored",
            .packing => "packed",
            .sending => "sent",
        };
    }

    fn noun(self: Phase) []const u8 {
        return switch (self) {
            .receiving => "objects",
            .resolving => "deltas",
            .checking_out => "files",
            .indexing => "Git blobs",
            .importing => "changes",
            .exporting => "files",
            .packing => "objects",
            .sending => "objects",
        };
    }
};

/// Live clone progress: one terminal row that redraws in place, and a settled
/// line left behind for each phase that finishes. Silent when stdout is not a
/// terminal, so logs and pipes stay clean.
pub const Progress = struct {
    io: std.Io,
    w: *std.Io.Writer,
    phase: ?Phase = null,
    tick: usize = 0,
    last_ms: i64 = 0,
    last_done: u64 = 0,
    bytes: u64 = 0,
    drawn: bool = false,

    pub fn init(io: std.Io, w: *std.Io.Writer) Progress {
        return .{ .io = io, .w = w };
    }

    fn nowMillis(self: *Progress) i64 {
        return @intCast(@divTrunc(std.Io.Clock.now(.awake, self.io).nanoseconds, 1_000_000));
    }

    pub fn update(self: *Progress, phase: Phase, done: u64, total: ?u64) void {
        if (!ui.isTty()) return;
        const changed = self.phase == null or self.phase.? != phase;
        if (changed) self.settle();
        self.phase = phase;
        self.last_done = done;

        const now = self.nowMillis();
        if (!changed and now - self.last_ms < ui.redraw_interval_ms) return;
        self.last_ms = now;
        self.tick +%= 1;
        self.drawn = true;
        ui.drawProgress(self.w, phase.live(), done, total, self.tick, .count);
    }

    /// Replace the live row with a permanent one-line record of the phase.
    fn settle(self: *Progress) void {
        const phase = self.phase orelse return;
        self.phase = null;
        if (!self.drawn) return;
        self.drawn = false;
        ui.clearProgress(self.w);
        self.w.print("{s}{s}{s} {s} {d} {s}", .{
            ui.on(.green), ui.check,       ui.off(),
            phase.past(),  self.last_done, phase.noun(),
        }) catch return;
        if (phase == .receiving and self.bytes != 0) {
            var buf: [32]u8 = undefined;
            self.w.print(" {s}({s}){s}", .{
                ui.on(.dim), ui.humanBytes(self.bytes, &buf), ui.off(),
            }) catch return;
        }
        self.w.writeAll("\n") catch return;
        self.w.flush() catch {};
    }

    /// Settle whatever phase is running and leave the cursor on a clean row.
    pub fn finish(self: *Progress) void {
        self.settle();
        if (!ui.isTty()) return;
        ui.clearProgress(self.w);
    }
};

fn transferProgressCb(stats: [*c]const c.git_indexer_progress, payload: ?*anyopaque) callconv(.c) c_int {
    const p: *Progress = @ptrCast(@alignCast(payload orelse return 0));
    const s = stats.*;
    p.bytes = s.received_bytes;
    const total_objects: ?u64 = if (s.total_objects > 0) s.total_objects else null;
    if (s.total_deltas > 0 and s.received_objects >= s.total_objects) {
        p.update(.resolving, s.indexed_deltas, s.total_deltas);
    } else {
        p.update(.receiving, s.received_objects, total_objects);
    }
    return 0;
}

/// Pack building during a push. Stage 0 is object counting, stage 1 is delta
/// compression; both can run for minutes on a first push of a large history.
fn packProgressCb(stage: c_int, current: u32, total: u32, payload: ?*anyopaque) callconv(.c) c_int {
    _ = stage;
    const state: *PushState = @ptrCast(@alignCast(payload.?));
    const p = state.progress orelse return 0;
    p.update(.packing, current, if (total > 0) total else null);
    return 0;
}

fn pushTransferProgressCb(current: c_uint, total: c_uint, bytes: usize, payload: ?*anyopaque) callconv(.c) c_int {
    const state: *PushState = @ptrCast(@alignCast(payload.?));
    const p = state.progress orelse return 0;
    p.bytes = bytes;
    p.update(.sending, current, if (total > 0) total else null);
    return 0;
}

const PushState = struct {
    progress: ?*Progress = null,
    rejected: bool = false,
};

fn pushUpdateReferenceCb(_: [*c]const u8, status: [*c]const u8, payload: ?*anyopaque) callconv(.c) c_int {
    if (status == null) return 0;
    const state: *PushState = @ptrCast(@alignCast(payload.?));
    state.rejected = true;
    const reason = std.mem.span(status);
    recordError(if (reason.len == 0) "the remote rejected the branch update" else reason);
    return c.GIT_EUSER;
}

fn checkoutProgressCb(
    path: [*c]const u8,
    completed: usize,
    total: usize,
    payload: ?*anyopaque,
) callconv(.c) void {
    _ = path;
    const p: *Progress = @ptrCast(@alignCast(payload orelse return));
    p.update(.checking_out, completed, if (total > 0) total else null);
}

fn looksRemote(s: []const u8) bool {
    if (std.mem.indexOf(u8, s, "://") != null) return true;
    if (std.mem.startsWith(u8, s, "git@")) return true;
    if (std.mem.indexOfScalar(u8, s, '@')) |at| {
        if (std.mem.indexOfScalarPos(u8, s, at, ':') != null) return true;
    }
    return false;
}

fn modeFromGit(filemode: c.git_filemode_t) ?object.Mode {
    return switch (filemode) {
        c.GIT_FILEMODE_BLOB => .regular,
        c.GIT_FILEMODE_BLOB_EXECUTABLE => .executable,
        c.GIT_FILEMODE_LINK => .symlink,
        else => null,
    };
}

fn gitOidHex(o: *const c.git_oid) [40]u8 {
    var buf: [40]u8 = undefined;
    _ = c.git_oid_fmt(&buf, o);
    return buf;
}

/// Absolute path of a repo's git directory (`.git/`, or the repo itself when
/// bare). That is where git-lfs keeps `lfs/objects`, so sdt shares it. Caller
/// frees.
fn repoGitDir(alloc: std.mem.Allocator, repo: ?*c.git_repository) !?[]u8 {
    const p = c.git_repository_path(repo);
    if (p == null) return null;
    return try alloc.dupe(u8, std.mem.span(p));
}

/// URL of a named remote, or of the first remote when `origin` is absent.
/// Caller frees. null when the repo has no remotes.
fn repoRemoteUrl(alloc: std.mem.Allocator, repo: ?*c.git_repository) !?[]u8 {
    var remote: ?*c.git_remote = null;
    if (c.git_remote_lookup(&remote, repo, "origin") == 0) {
        defer c.git_remote_free(remote);
        const u = c.git_remote_url(remote);
        if (u != null) return try alloc.dupe(u8, std.mem.span(u));
        return null;
    }
    var names: c.git_strarray = undefined;
    if (c.git_remote_list(&names, repo) != 0) return null;
    defer c.git_strarray_dispose(&names);
    if (names.count == 0) return null;
    if (c.git_remote_lookup(&remote, repo, names.strings[0]) != 0) return null;
    defer c.git_remote_free(remote);
    const u = c.git_remote_url(remote);
    if (u == null) return null;
    return try alloc.dupe(u8, std.mem.span(u));
}

/// Open an LFS session pointed at `repo`'s object cache, using `remote_url` (or
/// the repo's own remote) for batch transfers. Never fails the caller: LFS is
/// an add-on, so an unusable session simply means pointers pass through.
fn lfsSessionFor(store: *Store, repo: ?*c.git_repository, remote_url: ?[]const u8) ?lfs.Session {
    const alloc = store.alloc;
    const git_dir = (repoGitDir(alloc, repo) catch null) orelse return null;
    defer alloc.free(git_dir);
    var owned_url: ?[]u8 = null;
    defer if (owned_url) |u| alloc.free(u);
    var url = remote_url;
    if (url == null) {
        owned_url = repoRemoteUrl(alloc, repo) catch null;
        url = owned_url;
    }
    return lfs.Session.open(store, git_dir, url) catch null;
}

/// Persistent, bidirectional map between git commit ids (40-hex SHA-1) and
/// superdetermine change Oids (64-hex BLAKE3), stored at `.sdt/gitmap` as
/// "<git-hex> <sdt-hex>\n" lines. Loaded at the start of every import/export op
/// so the operations are incremental and consistent across runs.
const Gitmap = struct {
    alloc: std.mem.Allocator,
    git_to_gr: std.AutoHashMapUnmanaged([20]u8, Oid) = .empty,
    gr_to_git: std.AutoHashMapUnmanaged([Oid.len]u8, c.git_oid) = .empty,
    updated: bool = false,

    fn load(store: *Store) !Gitmap {
        var self = Gitmap{ .alloc = store.alloc };
        const data = store.root.readFileAlloc(store.io, "gitmap", store.alloc, .unlimited) catch
            return self;
        defer store.alloc.free(data);
        errdefer self.deinit();
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0) continue;
            var parts = std.mem.splitScalar(u8, t, ' ');
            const ghex = parts.next() orelse continue;
            const rhex = parts.next() orelse continue;
            if (ghex.len != 40 or rhex.len != 64) continue;
            const gr = Oid.fromHex(rhex) catch continue;
            var goid: c.git_oid = undefined;
            if (c.git_oid_fromstrn(&goid, ghex.ptr, 40) != 0) continue;
            try self.insert(goid, gr, true);
        }
        self.updated = false;
        return self;
    }

    fn insert(self: *Gitmap, git_oid: c.git_oid, gr: Oid, prefer_git: bool) !void {
        const git_slot = try self.git_to_gr.getOrPut(self.alloc, git_oid.id[0..20].*);
        if (!git_slot.found_existing) {
            git_slot.value_ptr.* = gr;
            self.updated = true;
        }
        const gr_slot = try self.gr_to_git.getOrPut(self.alloc, gr.bytes);
        if (!gr_slot.found_existing or (prefer_git and c.git_oid_equal(gr_slot.value_ptr, &git_oid) == 0)) {
            gr_slot.value_ptr.* = git_oid;
            self.updated = true;
        }
    }

    fn isCanonical(self: *Gitmap, git_key: [20]u8, gr: Oid) bool {
        const mapped = self.lookupGit(gr) orelse return false;
        return std.mem.eql(u8, mapped.id[0..20], &git_key);
    }

    fn lookupGr(self: *Gitmap, git_oid: *const c.git_oid) ?Oid {
        return self.git_to_gr.get(git_oid.id[0..20].*);
    }

    fn lookupGit(self: *const Gitmap, gr: Oid) ?c.git_oid {
        return self.gr_to_git.get(gr.bytes);
    }

    fn save(self: *Gitmap, store: *Store) !void {
        if (!self.updated) return;
        const line_size = 40 + 1 + 2 * Oid.len + 1;
        const capacity = std.math.mul(usize, self.git_to_gr.count(), line_size) catch return error.OutOfMemory;
        var buf = try std.ArrayList(u8).initCapacity(self.alloc, capacity);
        defer buf.deinit(self.alloc);
        var pass: usize = 0;
        while (pass < 2) : (pass += 1) {
            var it = self.git_to_gr.iterator();
            while (it.next()) |kv| {
                if (self.isCanonical(kv.key_ptr.*, kv.value_ptr.*) != (pass == 1)) continue;
                const ghex = std.fmt.bytesToHex(kv.key_ptr.*, .lower);
                var rb: [64]u8 = undefined;
                const rhex = kv.value_ptr.toHex(&rb);
                buf.appendSliceAssumeCapacity(&ghex);
                buf.appendAssumeCapacity(' ');
                buf.appendSliceAssumeCapacity(rhex);
                buf.appendAssumeCapacity('\n');
            }
        }
        try store.writeFileAtomic("gitmap", buf.items);
        self.updated = false;
    }

    fn deinit(self: *Gitmap) void {
        self.git_to_gr.deinit(self.alloc);
        self.gr_to_git.deinit(self.alloc);
    }
};

const ImportMemo = std.AutoHashMapUnmanaged([20]u8, Oid);
const GitIds = std.AutoHashMapUnmanaged([20]u8, void);

const ImportBlobMemo = struct {
    recent: ImportMemo = .empty,
    older: ImportMemo = .empty,
    capacity: usize = 128 * 1024,

    fn deinit(self: *ImportBlobMemo, alloc: std.mem.Allocator) void {
        self.recent.deinit(alloc);
        self.older.deinit(alloc);
    }

    fn get(self: *const ImportBlobMemo, key: [20]u8) ?Oid {
        return self.recent.get(key) orelse self.older.get(key);
    }

    fn count(self: *const ImportBlobMemo) usize {
        return self.recent.count() + self.older.count();
    }

    fn put(self: *ImportBlobMemo, alloc: std.mem.Allocator, key: [20]u8, id: Oid) !void {
        if (self.recent.count() == self.capacity) {
            std.mem.swap(ImportMemo, &self.recent, &self.older);
            self.recent.clearRetainingCapacity();
        }
        try self.recent.put(alloc, key, id);
    }
};

test "Git import memo retains a prior generation and bounds both maps" {
    const alloc = std.testing.allocator;
    var memo: ImportBlobMemo = .{ .capacity = 2 };
    defer memo.deinit(alloc);
    for (0..4) |i| {
        const key: [20]u8 = @splat(@intCast(i));
        try memo.put(alloc, key, Oid.ofBytes(&key));
    }
    const first: [20]u8 = @splat(0);
    try std.testing.expect(memo.get(first).?.eql(Oid.ofBytes(&first)));
    const fifth: [20]u8 = @splat(4);
    try memo.put(alloc, fifth, Oid.ofBytes(&fifth));
    try std.testing.expect(memo.get(first) == null);
    try std.testing.expect(memo.get(@splat(2)) != null);
    try std.testing.expect(memo.get(fifth).?.eql(Oid.ofBytes(&fifth)));
    try std.testing.expectEqual(3, memo.count());
}

const SubtreeMemo = struct {
    const Entry = struct {
        prefix: []const u8,
        files: []const object.TreeEntry,
    };

    paths: ?std.heap.ArenaAllocator = null,
    entries: std.AutoHashMapUnmanaged([20]u8, Entry) = .empty,
    remaining: usize = 4 * 1024 * 1024,
    cache_internal: bool = false,

    fn deinit(self: *SubtreeMemo, alloc: std.mem.Allocator) void {
        self.entries.deinit(alloc);
        if (self.paths) |*arena| arena.deinit();
    }

    fn get(self: *const SubtreeMemo, key: [20]u8, prefix: []const u8) ?[]const object.TreeEntry {
        const cached = self.entries.get(key) orelse return null;
        return if (std.mem.eql(u8, cached.prefix, prefix)) cached.files else null;
    }

    fn remember(self: *SubtreeMemo, alloc: std.mem.Allocator, key: [20]u8, prefix: []const u8, files: []const object.TreeEntry) !void {
        if (files.len < 2 or self.entries.contains(key)) return;
        var size = prefix.len + @sizeOf(Entry) + @sizeOf([20]u8) + files.len * @sizeOf(object.TreeEntry);
        if (size > self.remaining) return;
        for (files) |file| {
            size += file.path.len;
            if (size > self.remaining) return;
        }

        if (self.paths == null) self.paths = .init(alloc);
        const arena = self.paths.?.allocator();
        const cached = try arena.dupe(object.TreeEntry, files);
        for (cached) |*file| file.path = try arena.dupe(u8, file.path);
        const saved_prefix = try arena.dupe(u8, prefix);
        try self.entries.put(alloc, key, .{ .prefix = saved_prefix, .files = cached });
        self.remaining -= size;
    }
};

const EncodedSubtreeKey = struct {
    id: [20]u8,
    path_hash: u64,

    fn init(id: [20]u8, prefix: []const u8) EncodedSubtreeKey {
        return .{ .id = id, .path_hash = std.hash.Wyhash.hash(0, prefix) };
    }
};

const EncodedSubtreeMemo = struct {
    const generation_bytes = 12 * 1024 * 1024;
    const generation_entries = 4096;
    const small_run_bytes = 256 * 1024;
    const large_run_bytes = 24 * 1024 * 1024;

    const Run = struct {
        storage: []u8,
        prefix_len: usize,
        count: u32,

        fn prefix(self: Run) []const u8 {
            return self.storage[0..self.prefix_len];
        }

        fn bytes(self: Run) []const u8 {
            return self.storage[self.prefix_len..];
        }

        fn init(alloc: std.mem.Allocator, prefix_bytes: []const u8, run_bytes: []const u8, count: u32) !Run {
            const storage = try alloc.alloc(u8, prefix_bytes.len + run_bytes.len);
            @memcpy(storage[0..prefix_bytes.len], prefix_bytes);
            @memcpy(storage[prefix_bytes.len..], run_bytes);
            return .{ .storage = storage, .prefix_len = prefix_bytes.len, .count = count };
        }
    };

    const Generation = struct {
        runs: std.AutoHashMapUnmanaged(EncodedSubtreeKey, Run) = .empty,
        bytes: usize = 0,

        fn clear(self: *Generation, alloc: std.mem.Allocator) void {
            var iter = self.runs.valueIterator();
            while (iter.next()) |run| alloc.free(run.storage);
            self.runs.clearRetainingCapacity();
            self.bytes = 0;
        }
    };

    current: usize = 0,
    generations: [2]Generation = @splat(.{}),
    large: ?struct { key: EncodedSubtreeKey, run: Run } = null,

    fn deinit(self: *EncodedSubtreeMemo, alloc: std.mem.Allocator) void {
        for (&self.generations) |*generation| {
            generation.clear(alloc);
            generation.runs.deinit(alloc);
        }
        if (self.large) |entry| alloc.free(entry.run.storage);
    }

    fn get(self: *const EncodedSubtreeMemo, key: EncodedSubtreeKey, prefix: []const u8) ?Run {
        for (&self.generations) |*generation| {
            if (generation.runs.get(key)) |run| {
                if (std.mem.eql(u8, run.prefix(), prefix)) return run;
            }
        }
        if (self.large) |entry| {
            if (entry.key.path_hash == key.path_hash and std.mem.eql(u8, &entry.key.id, &key.id) and std.mem.eql(u8, entry.run.prefix(), prefix)) return entry.run;
        }
        return null;
    }

    fn remember(self: *EncodedSubtreeMemo, alloc: std.mem.Allocator, key: EncodedSubtreeKey, prefix: []const u8, bytes: []const u8, count: u32, uncached_count: u32) !void {
        if (count < 2) return;
        const size = try std.math.add(usize, prefix.len, bytes.len);
        if (size > small_run_bytes) {
            if (size > large_run_bytes or uncached_count < count - uncached_count) return;
            if (self.large) |entry| alloc.free(entry.run.storage);
            self.large = null;
            self.large = .{ .key = key, .run = try .init(alloc, prefix, bytes, count) };
            return;
        }

        var generation = &self.generations[self.current];
        if (size > generation_bytes - generation.bytes or generation.runs.count() >= generation_entries) {
            self.current ^= 1;
            generation = &self.generations[self.current];
            generation.clear(alloc);
        }
        if (generation.runs.contains(key)) return;
        const run: Run = try .init(alloc, prefix, bytes, count);
        errdefer alloc.free(run.storage);
        try generation.runs.put(alloc, key, run);
        generation.bytes += size;
    }
};

const ImportBatch = struct {
    blobs: ImportBlobMemo = .{},
    trees: ImportMemo = .empty,
    directories: ?ImportMemo = null,
    subtrees: SubtreeMemo = .{},
    paths: ?std.heap.ArenaAllocator = null,
    entries: std.ArrayList(object.TreeEntry) = .empty,
    encoded_trees: bool = false,
    encoded_tree: std.ArrayList(u8) = .empty,
    encoded_prefix: std.ArrayList(u8) = .empty,
    encoded_subtrees: EncodedSubtreeMemo = .{},
    deadline: ?std.Io.Timestamp = null,

    fn deinit(self: *ImportBatch, alloc: std.mem.Allocator) void {
        if (self.directories) |*directories| directories.deinit(alloc);
        if (self.paths) |*arena| arena.deinit();
        self.entries.deinit(alloc);
        self.encoded_tree.deinit(alloc);
        self.encoded_prefix.deinit(alloc);
        self.encoded_subtrees.deinit(alloc);
        self.subtrees.deinit(alloc);
        self.trees.deinit(alloc);
        self.blobs.deinit(alloc);
    }

    fn checkTime(self: *const ImportBatch, io: std.Io) !void {
        if (self.deadline) |deadline| {
            if (std.Io.Clock.now(.awake, io).nanoseconds >= deadline.nanoseconds) return error.GitImportDeferred;
        }
    }
};

const PreindexLayout = struct {
    const max_blob_size = 64 * 1024 * 1024;
    const chunking: cdc.Config = .{};
    const max_chunks = max_blob_size / chunking.min_size + 1;
    const alloc = std.heap.smp_allocator;

    const Chunk = struct {
        id: Oid,
        raw: []const u8,
        stored: ?[]u8,
    };

    source: *c.git_blob,
    blob: Oid,
    total: usize,
    chunks: [max_chunks]Chunk = undefined,
    len: usize = 0,

    fn deinit(self: *PreindexLayout) void {
        for (self.chunks[0..self.len]) |chunk| if (chunk.stored) |stored| alloc.free(stored);
        c.git_blob_free(self.source);
    }

    fn persist(self: *const PreindexLayout, store: *Store, direct: bool) !void {
        var ids: [max_chunks]Oid = undefined;
        for (self.chunks[0..self.len], 0..) |chunk, i| {
            try store.writeImportedObject(chunk.id, chunk.stored orelse chunk.raw, direct);
            ids[i] = chunk.id;
        }
        var encoded: [object.Blob.single_chunk_encoded_len + Oid.len * (max_chunks - 1)]u8 = undefined;
        const manifest: object.Blob = .{ .total_size = self.total, .chunks = ids[0..self.len] };
        try store.writeImportedObject(self.blob, manifest.encodeInto(&encoded), direct);
    }
};

const PreindexResult = union(enum) {
    skipped,
    deferred,
    ready: PreindexLayout,
};

const PreindexWindow = struct {
    keys: []const [20]u8 = &.{},
    layouts: []PreindexResult = &.{},
    gear: *const cdc.GearTable,
    smudge: bool,
    next: std.atomic.Value(usize) = .init(0),
    raw_bytes: std.atomic.Value(usize) = .init(0),

    fn launch(self: *PreindexWindow, io: std.Io, group: *std.Io.Group, workers: []const PreindexWorker, keys: []const [20]u8, layouts: []PreindexResult) !void {
        self.keys = keys;
        self.layouts = layouts[0..keys.len];
        self.next.store(0, .monotonic);
        self.raw_bytes.store(0, .monotonic);
        @memset(self.layouts, .skipped);
        for (workers[0..@min(workers.len, keys.len)]) |worker| {
            group.concurrent(io, PreindexWorker.index, .{ worker, self, io }) catch try worker.index(self, io);
        }
    }

    fn clear(self: *PreindexWindow) void {
        for (self.layouts) |*result| {
            if (result.* == .ready) result.ready.deinit();
        }
        self.layouts = &.{};
        self.keys = &.{};
    }

    fn reserve(self: *PreindexWindow, size: usize) bool {
        const byte_limit = PreindexLayout.max_blob_size;
        var used = self.raw_bytes.load(.monotonic);
        while (size <= byte_limit - used) {
            used = self.raw_bytes.cmpxchgWeak(used, used + size, .monotonic, .monotonic) orelse return true;
        }
        return false;
    }
};

const PreindexWorker = struct {
    repo: ?*c.git_repository = null,
    odb: ?*c.git_odb = null,
    compressor: ?PackCompressor = null,

    fn deinit(self: PreindexWorker) void {
        if (self.compressor) |compressor| compressor.deinit();
        c.git_odb_free(self.odb);
        c.git_repository_free(self.repo);
    }

    fn index(self: PreindexWorker, window: *PreindexWindow, io: std.Io) std.Io.Cancelable!void {
        while (true) {
            try io.checkCancel();
            const i = window.next.fetchAdd(1, .monotonic);
            if (i >= window.keys.len) return;
            window.layouts[i] = self.computeLayout(window.keys[i], window) catch .skipped;
        }
    }

    fn computeLayout(self: PreindexWorker, key: [20]u8, window: *PreindexWindow) !PreindexResult {
        var id: c.git_oid = std.mem.zeroes(c.git_oid);
        @memcpy(id.id[0..20], &key);
        var size: usize = undefined;
        var kind: c.git_object_t = undefined;
        if (c.git_odb_read_header(&size, &kind, self.odb, &id) != 0 or
            kind != c.GIT_OBJECT_BLOB or size > PreindexLayout.max_blob_size) return .skipped;
        if (!window.reserve(size)) return .deferred;

        var accepted = false;
        defer {
            if (!accepted) _ = window.raw_bytes.fetchSub(size, .monotonic);
        }
        var blob: ?*c.git_blob = null;
        if (c.git_blob_lookup(&blob, self.repo, &id) != 0) return .skipped;
        var result: PreindexLayout = .{ .source = blob.?, .blob = undefined, .total = size };
        defer if (!accepted) result.deinit();
        if (c.git_blob_rawsize(blob) != size) return .skipped;
        const data: []const u8 = if (size == 0) &.{} else @as([*]const u8, @ptrCast(c.git_blob_rawcontent(blob)))[0..size];
        if (window.smudge and lfs.parsePointer(data) != null) return .skipped;
        const gzip = std.mem.startsWith(u8, data, "\x1f\x8b\x08");

        var ids: [PreindexLayout.max_chunks]Oid = undefined;
        var chunker = cdc.Chunker.initWith(data, PreindexLayout.chunking, window.gear);
        while (chunker.next()) |chunk| {
            if (result.len == result.chunks.len) return .skipped;
            const bytes = data[chunk.offset..][0..chunk.len];
            const hash = Oid.ofBytes(bytes);
            const compressor = if (self.compressor) |codec|
                (if (gzip and !codec.worthRecompressing(bytes)) null else codec)
            else
                null;
            result.chunks[result.len] = .{
                .id = hash,
                .raw = bytes,
                .stored = try Store.packForDiskWith(PreindexLayout.alloc, bytes, compressor),
            };
            ids[result.len] = hash;
            result.len += 1;
        }
        var encoded: [object.Blob.single_chunk_encoded_len + Oid.len * (PreindexLayout.max_chunks - 1)]u8 = undefined;
        const manifest: object.Blob = .{ .total_size = size, .chunks = ids[0..result.len] };
        result.blob = Oid.ofBytes(manifest.encodeInto(&encoded));
        accepted = true;
        return .{ .ready = result };
    }
};

const PreindexKeys = struct {
    const max_trees = 256 * 1024;
    trees: GitIds = .empty,
    seen: GitIds = .empty,
    blobs: std.ArrayList([20]u8) = .empty,

    fn deinit(self: *PreindexKeys, alloc: std.mem.Allocator) void {
        self.trees.deinit(alloc);
        self.seen.deinit(alloc);
        self.blobs.deinit(alloc);
    }

    fn collectTree(self: *PreindexKeys, alloc: std.mem.Allocator, repo: ?*c.git_repository, id: *const c.git_oid, max_blobs: usize) !bool {
        if (self.trees.count() >= max_trees) return false;
        if ((try self.trees.getOrPut(alloc, id.id[0..20].*)).found_existing) return true;
        var tree: ?*c.git_tree = null;
        try check(c.git_tree_lookup(&tree, repo, id));
        defer c.git_tree_free(tree);
        for (0..c.git_tree_entrycount(tree)) |i| {
            const entry = c.git_tree_entry_byindex(tree, i);
            const entry_id = c.git_tree_entry_id(entry);
            switch (c.git_tree_entry_type(entry)) {
                c.GIT_OBJECT_TREE => if (!try self.collectTree(alloc, repo, entry_id, max_blobs)) return false,
                c.GIT_OBJECT_BLOB => {
                    if (modeFromGit(c.git_tree_entry_filemode(entry)) == null) continue;
                    const key = entry_id.*.id[0..20].*;
                    if ((try self.seen.getOrPut(alloc, key)).found_existing) continue;
                    if (self.blobs.items.len >= max_blobs) return false;
                    try self.blobs.append(alloc, key);
                },
                else => {},
            }
        }
        return true;
    }
};

fn preindexBlobs(
    store: *Store,
    repo: ?*c.git_repository,
    path: [:0]const u8,
    commits: []const c.git_oid,
    batch: *ImportBatch,
    smudge: bool,
    progress: ?*Progress,
) !void {
    const max_workers = 8;
    const worker_count = @min(max_workers, std.Thread.getCpuCount() catch 1);
    if (worker_count < 2 or commits.len < 8) return;

    const alloc = store.alloc;
    var keys: PreindexKeys = .{};
    defer keys.deinit(alloc);
    for (commits) |*id| {
        var commit: ?*c.git_commit = null;
        try check(c.git_commit_lookup(&commit, repo, id));
        defer c.git_commit_free(commit);
        if (!try keys.collectTree(alloc, repo, c.git_commit_tree_id(commit), batch.blobs.capacity)) return;
    }
    if (keys.blobs.items.len < 128) return;

    const compress = store.compressesObjects();
    var workers: [max_workers]PreindexWorker = @splat(.{});
    defer for (&workers) |*worker| worker.deinit();
    for (workers[0..worker_count]) |*worker| {
        if (c.git_repository_open_ext(&worker.repo, path.ptr, c.GIT_REPOSITORY_OPEN_NO_SEARCH, null) != 0 or
            c.git_repository_odb(&worker.odb, worker.repo) != 0) return;
        if (compress) worker.compressor = try PackCompressor.init(3);
    }

    const batch_size = 128;
    const layouts = try alloc.alloc([batch_size]PreindexResult, 2);
    defer alloc.free(layouts);
    const gear = store.gitChunkGear();
    const direct = store.canWriteImportedDirect();
    var windows: [2]PreindexWindow = @splat(.{ .gear = gear, .smudge = smudge });
    defer for (&windows) |*window| window.clear();
    var pending: [2][batch_size][20]u8 = undefined;
    var group: std.Io.Group = .init;
    defer group.cancel(store.io);

    if (progress) |p| p.update(.indexing, 0, keys.blobs.items.len);
    var current: usize = 0;
    var next_key: usize = @min(batch_size, keys.blobs.items.len);
    @memcpy(pending[0][0..next_key], keys.blobs.items[0..next_key]);
    try windows[0].launch(store.io, &group, workers[0..worker_count], pending[0][0..next_key], &layouts[0]);
    var completed: usize = 0;
    while (windows[current].keys.len != 0) {
        try group.await(store.io);
        const window = &windows[current];
        const next = current ^ 1;
        var deferred_count: usize = 0;
        for (window.keys, window.layouts) |key, *result| {
            if (result.* == .deferred) {
                pending[next][deferred_count] = key;
                deferred_count += 1;
            }
        }

        const filled = @min(batch_size - deferred_count, keys.blobs.items.len - next_key);
        @memcpy(pending[next][deferred_count..][0..filled], keys.blobs.items[next_key..][0..filled]);
        next_key += filled;
        try windows[next].launch(store.io, &group, workers[0..worker_count], pending[next][0 .. deferred_count + filled], &layouts[next]);

        for (window.keys, window.layouts) |key, *result| {
            if (result.* == .ready) {
                try result.ready.persist(store, direct);
                try batch.blobs.put(alloc, key, result.ready.blob);
            }
        }
        completed += window.keys.len - deferred_count;
        window.clear();
        if (progress) |p| p.update(.indexing, completed, keys.blobs.items.len);
        current = next;
    }
}

const ImportFileCtx = struct {
    store: *Store,
    repo: ?*c.git_repository,
    lfs_session: ?*lfs.Session,
    blobs: *ImportBlobMemo,
    cacheable: bool = true,

    fn readBlob(self: *ImportFileCtx, git_id: *const c.git_oid) !Oid {
        const key = git_id.id[0..20].*;
        if (self.blobs.get(key)) |blob_oid| return blob_oid;
        const alloc = self.store.alloc;
        var blob: ?*c.git_blob = null;
        try check(c.git_blob_lookup(&blob, self.repo, git_id));
        defer c.git_blob_free(blob);
        const raw = c.git_blob_rawcontent(blob);
        const size: usize = @intCast(c.git_blob_rawsize(blob));
        const bytes: []const u8 = if (size == 0)
            &[_]u8{}
        else
            @as([*]const u8, @ptrCast(raw))[0..size];

        // Git LFS smudge: a pointer blob stands in for the real file, so
        // resolve it back to content before gr chunks and stores it. When
        // the content cannot be had (offline, or smudge is off) the pointer
        // is stored verbatim, exactly as git would.
        var smudged: ?[]u8 = null;
        var cacheable = true;
        defer if (smudged) |s| alloc.free(s);
        if (self.lfs_session) |sess| {
            if (sess.smudge) {
                if (lfs.parsePointer(bytes)) |p| {
                    smudged = sess.resolve(p) catch null;
                    cacheable = smudged != null;
                    if (!cacheable) self.cacheable = false;
                }
            }
        }
        const content: []const u8 = smudged orelse bytes;
        const blob_oid = try self.store.writeFileContent(content);
        if (cacheable) try self.blobs.put(alloc, key, blob_oid);
        return blob_oid;
    }

    fn readGitlink(self: *ImportFileCtx, id: *const c.git_oid) !Oid {
        const hex = gitOidHex(id);
        return self.store.writeFileContent(&hex);
    }
};

const WalkCtx = struct {
    files: ImportFileCtx,
    paths: std.mem.Allocator,
    entries: *std.ArrayList(object.TreeEntry),
    subtrees: *SubtreeMemo,
};

fn validateGitTreeName(name: []const u8, root: bool) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.indexOfScalar(u8, name, '/') != null or std.ascii.eqlIgnoreCase(name, ".git") or
        (root and std.ascii.eqlIgnoreCase(name, ".sdt")))
    {
        recordError("Git history contains a path reserved by SDT");
        return Error.GitError;
    }
}

fn walkTree(ctx: *WalkCtx, tree: ?*c.git_tree, prefix: []const u8) !bool {
    const alloc = ctx.files.store.alloc;
    const n = c.git_tree_entrycount(tree);
    var leaf = true;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const entry = c.git_tree_entry_byindex(tree, i);
        const name = std.mem.span(c.git_tree_entry_name(entry));
        const etype = c.git_tree_entry_type(entry);

        try validateGitTreeName(name, prefix.len == 0);
        const separator = @intFromBool(prefix.len != 0);
        const path = try ctx.paths.alloc(u8, prefix.len + separator + name.len);
        if (prefix.len != 0) {
            @memcpy(path[0..prefix.len], prefix);
            path[prefix.len] = '/';
        }
        @memcpy(path[prefix.len + separator ..], name);

        if (etype == c.GIT_OBJECT_TREE) {
            leaf = false;
            const id = c.git_tree_entry_id(entry);
            const key = id.*.id[0..20].*;
            if (ctx.subtrees.get(key, path)) |cached| {
                try ctx.entries.appendSlice(alloc, cached);
                continue;
            }
            var sub: ?*c.git_tree = null;
            try check(c.git_tree_lookup(&sub, ctx.files.repo, id));
            defer c.git_tree_free(sub);
            const start = ctx.entries.items.len;
            const child_leaf = try walkTree(ctx, sub, path);
            const files = ctx.entries.items[start..];
            if (ctx.files.cacheable and (child_leaf or (ctx.subtrees.cache_internal and files.len <= 8192))) {
                try ctx.subtrees.remember(alloc, key, path, files);
            }
        } else if (etype == c.GIT_OBJECT_BLOB) {
            const mode = modeFromGit(c.git_tree_entry_filemode(entry)) orelse continue;
            const blob_oid = try ctx.files.readBlob(c.git_tree_entry_id(entry));
            try ctx.entries.append(alloc, .{ .mode = mode, .path = path, .blob = blob_oid });
        } else if (c.git_tree_entry_filemode(entry) == c.GIT_FILEMODE_COMMIT) {
            const blob_oid = try ctx.files.readGitlink(c.git_tree_entry_id(entry));
            try ctx.entries.append(alloc, .{ .mode = .gitlink, .path = path, .blob = blob_oid });
        } else {
            // skip submodules / gitlinks / anything else
            continue;
        }
    }
    return leaf;
}

const EncodedTreeWalk = struct {
    const header_len = 1 + @sizeOf(u32);
    const entry_header_len = @sizeOf(u32) + Oid.len + @sizeOf(u16);

    files: ImportFileCtx,
    memo: *EncodedSubtreeMemo,
    output: *std.ArrayList(u8),
    prefix: *std.ArrayList(u8),
    count: u32 = 0,
    uncached_count: u32 = 0,

    fn appendLeaf(self: *EncodedTreeWalk, name: []const u8, mode: object.Mode, blob: Oid) !void {
        const prefix = self.prefix.items;
        const path_len = std.math.cast(u16, prefix.len + name.len) orelse return error.GitPathTooLong;
        const entry = try self.output.addManyAsSlice(self.files.store.alloc, entry_header_len + @as(usize, path_len));
        std.mem.writeInt(u32, entry[0..@sizeOf(u32)], @backingInt(mode), .big);
        @memcpy(entry[@sizeOf(u32)..][0..Oid.len], &blob.bytes);
        std.mem.writeInt(u16, entry[entry_header_len - @sizeOf(u16) ..][0..@sizeOf(u16)], path_len, .big);
        @memcpy(entry[entry_header_len..][0..prefix.len], prefix);
        @memcpy(entry[entry_header_len + prefix.len ..], name);
        self.count = try std.math.add(u32, self.count, 1);
        self.uncached_count += 1;
    }

    fn walk(self: *EncodedTreeWalk, tree: ?*c.git_tree) !void {
        const alloc = self.files.store.alloc;
        var previous_name: ?[]const u8 = null;
        var previous_directory = false;
        for (0..c.git_tree_entrycount(tree)) |i| {
            const entry = c.git_tree_entry_byindex(tree, i);
            const name = std.mem.span(c.git_tree_entry_name(entry));
            const kind = c.git_tree_entry_type(entry);
            try validateGitTreeName(name, self.prefix.items.len == 0);
            const directory = kind == c.GIT_OBJECT_TREE;
            if (previous_name) |previous| {
                if (compareGitTreeNames(previous, previous_directory, name, directory) != .lt) return error.NoncanonicalGitTree;
            }
            previous_name = name;
            previous_directory = directory;

            switch (kind) {
                c.GIT_OBJECT_TREE => {
                    const prefix_len = self.prefix.items.len;
                    defer self.prefix.shrinkRetainingCapacity(prefix_len);
                    try self.prefix.appendSlice(alloc, name);
                    try self.prefix.append(alloc, '/');
                    const id = c.git_tree_entry_id(entry);
                    const key = EncodedSubtreeKey.init(id.*.id[0..20].*, self.prefix.items);
                    if (self.memo.get(key, self.prefix.items)) |run| {
                        try self.output.appendSlice(alloc, run.bytes());
                        self.count = try std.math.add(u32, self.count, run.count);
                        continue;
                    }

                    var subtree: ?*c.git_tree = null;
                    try check(c.git_tree_lookup(&subtree, self.files.repo, id));
                    defer c.git_tree_free(subtree);
                    const start = self.output.items.len;
                    const first = self.count;
                    const first_uncached = self.uncached_count;
                    try self.walk(subtree);
                    if (self.files.cacheable) {
                        try self.memo.remember(alloc, key, self.prefix.items, self.output.items[start..], self.count - first, self.uncached_count - first_uncached);
                    }
                },
                c.GIT_OBJECT_BLOB => {
                    const mode = modeFromGit(c.git_tree_entry_filemode(entry)) orelse continue;
                    const blob = try self.files.readBlob(c.git_tree_entry_id(entry));
                    try self.appendLeaf(name, mode, blob);
                },
                else => {
                    if (c.git_tree_entry_filemode(entry) == c.GIT_FILEMODE_COMMIT) {
                        const blob = try self.files.readGitlink(c.git_tree_entry_id(entry));
                        try self.appendLeaf(name, .gitlink, blob);
                    }
                },
            }
        }
    }
};

fn compareGitTreeNames(a: []const u8, a_directory: bool, b: []const u8, b_directory: bool) std.math.Order {
    const n = @min(a.len, b.len);
    const order = std.mem.order(u8, a[0..n], b[0..n]);
    if (order != .eq) return order;
    const a_suffix: u8 = if (a.len > n) a[n] else if (a_directory) '/' else 0;
    const b_suffix: u8 = if (b.len > n) b[n] else if (b_directory) '/' else 0;
    return std.math.order(a_suffix, b_suffix);
}

const ImportedTree = struct {
    id: Oid,
    cacheable: bool,
};

fn importDirectoryTree(files: ImportFileCtx, tree: ?*c.git_tree, directories: *ImportMemo, root: bool) !ImportedTree {
    var local = files;
    local.cacheable = true;
    const key = c.git_tree_id(tree).*.id[0..20].*;
    const alloc = files.store.alloc;
    const count = c.git_tree_entrycount(tree);
    var entries = try std.ArrayList(object.Directory.Entry).initCapacity(alloc, count);
    defer entries.deinit(alloc);
    for (0..count) |i| {
        const entry = c.git_tree_entry_byindex(tree, i);
        const name = std.mem.span(c.git_tree_entry_name(entry));
        try validateGitTreeName(name, root);
        const id = c.git_tree_entry_id(entry);
        const git_mode = c.git_tree_entry_filemode(entry);
        const native: object.Directory.Entry = switch (c.git_tree_entry_type(entry)) {
            c.GIT_OBJECT_TREE => child: {
                const child_key = id.*.id[0..20].*;
                if (directories.get(child_key)) |known| {
                    break :child .{ .name = name, .mode = null, .id = known };
                }
                var subtree: ?*c.git_tree = null;
                try check(c.git_tree_lookup(&subtree, files.repo, id));
                defer c.git_tree_free(subtree);
                const imported = try importDirectoryTree(local, subtree, directories, false);
                local.cacheable = local.cacheable and imported.cacheable;
                break :child .{ .name = name, .mode = null, .id = imported.id };
            },
            c.GIT_OBJECT_BLOB => .{
                .name = name,
                .mode = modeFromGit(git_mode) orelse continue,
                .id = try local.readBlob(id),
            },
            else => if (git_mode == c.GIT_FILEMODE_COMMIT)
                .{ .name = name, .mode = .gitlink, .id = try local.readGitlink(id) }
            else
                continue,
        };
        entries.appendAssumeCapacity(native);
    }
    const Entry = object.Directory.Entry;
    if (!std.sort.isSorted(Entry, entries.items, {}, Entry.lessThan)) {
        std.mem.sort(Entry, entries.items, {}, Entry.lessThan);
    }
    const id = try files.store.writeDirectory(entries.items);
    if (!root and local.cacheable) {
        if (directories.count() >= 256 * 1024) directories.clearRetainingCapacity();
        try directories.put(alloc, key, id);
    }
    return .{ .id = id, .cacheable = local.cacheable };
}

fn importEncodedTree(files: ImportFileCtx, tree: ?*c.git_tree, batch: *ImportBatch) !ImportedTree {
    const alloc = files.store.alloc;
    const output = &batch.encoded_tree;
    output.clearRetainingCapacity();
    defer output.clearRetainingCapacity();
    const prefix = &batch.encoded_prefix;
    prefix.clearRetainingCapacity();
    try output.appendNTimes(alloc, 0, EncodedTreeWalk.header_len);
    var walk: EncodedTreeWalk = .{
        .files = files,
        .memo = &batch.encoded_subtrees,
        .output = output,
        .prefix = prefix,
    };
    try walk.walk(tree);
    output.items[0] = @backingInt(object.Kind.tree);
    std.mem.writeInt(u32, output.items[1..][0..@sizeOf(u32)], walk.count, .big);
    return .{
        .id = try files.store.writeImportedTreeBytes(output.items),
        .cacheable = walk.files.cacheable,
    };
}

fn importFlatTree(files: ImportFileCtx, tree: ?*c.git_tree, batch: *ImportBatch) !ImportedTree {
    const alloc = files.store.alloc;
    if (batch.paths == null) batch.paths = std.heap.ArenaAllocator.init(alloc);
    const arena = &batch.paths.?;
    defer {
        batch.entries.clearRetainingCapacity();
        _ = arena.reset(.retain_capacity);
    }
    var ctx = WalkCtx{
        .files = files,
        .paths = arena.allocator(),
        .entries = &batch.entries,
        .subtrees = &batch.subtrees,
    };
    _ = try walkTree(&ctx, tree, "");
    const entries = batch.entries.items;
    if (!std.sort.isSorted(object.TreeEntry, entries, {}, object.Tree.lessThan)) {
        std.mem.sort(object.TreeEntry, entries, {}, object.Tree.lessThan);
    }
    return .{
        .id = try files.store.writeImportedTree(.{ .entries = entries }),
        .cacheable = ctx.files.cacheable,
    };
}

fn importCommitTree(store: *Store, repo: ?*c.git_repository, commit: ?*c.git_commit, sess: ?*lfs.Session, batch: *ImportBatch) !Oid {
    const alloc = store.alloc;
    const key = c.git_commit_tree_id(commit).*.id[0..20].*;
    if (batch.trees.get(key)) |tree_oid| return tree_oid;

    var tree: ?*c.git_tree = null;
    try check(c.git_commit_tree(&tree, commit));
    defer c.git_tree_free(tree);

    const files: ImportFileCtx = .{ .store = store, .repo = repo, .lfs_session = sess, .blobs = &batch.blobs };
    const directory = if (batch.directories) |*directories|
        importDirectoryTree(files, tree, directories, true) catch |err| switch (err) {
            error.UnorderedDirectory => null,
            else => return err,
        }
    else
        null;
    const result = directory orelse if (batch.encoded_trees)
        importEncodedTree(files, tree, batch) catch |err| switch (err) {
            error.NoncanonicalGitTree => try importFlatTree(files, tree, batch),
            else => return err,
        }
    else
        try importFlatTree(files, tree, batch);
    if (result.cacheable) {
        if (batch.trees.count() >= 4096) batch.trees.clearRetainingCapacity();
        try batch.trees.put(alloc, key, result.id);
    }
    return result.id;
}

/// Import a single git commit (by id) into `store` as a superdetermine change, reusing
/// the gitmap if already imported. Parents must already be present in `map`
/// (guaranteed by a topological, oldest-first walk). Returns the gr change Oid.
fn importCommit(store: *Store, repo: ?*c.git_repository, map: *Gitmap, cid: *const c.git_oid, sess: ?*lfs.Session, batch: *ImportBatch) !Oid {
    const mapped = map.git_to_gr.getPtr(cid.id[0..20].*);
    if (mapped) |existing| {
        if (store.has(existing.*)) return existing.*;
    }
    try batch.checkTime(store.io);

    const alloc = store.alloc;

    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, repo, cid));
    defer c.git_commit_free(commit);

    const tree_oid = try importCommitTree(store, repo, commit, sess, batch);

    var parents: std.ArrayList(Oid) = .empty;
    defer parents.deinit(alloc);
    const pcount = c.git_commit_parentcount(commit);
    var pi: c_uint = 0;
    while (pi < pcount) : (pi += 1) {
        const pid = c.git_commit_parent_id(commit, pi);
        if (map.lookupGr(pid)) |pgr| try parents.append(alloc, pgr);
    }

    const sig = c.git_commit_author(commit);
    const name = std.mem.span(sig.*.name);
    const email = std.mem.span(sig.*.email);
    const author = try std.fmt.allocPrint(alloc, "{s} <{s}>", .{ name, email });
    defer alloc.free(author);

    const message = std.mem.span(c.git_commit_message(commit));
    const timestamp: i64 = @intCast(c.git_commit_time(commit));
    const tz_offset: i32 = @intCast(c.git_commit_time_offset(commit));

    // change_id = first 16 bytes of BLAKE3(git commit id raw bytes)
    const cid_bytes: []const u8 = @as([*]const u8, @ptrCast(&cid.*.id))[0..20];
    const cid_oid = Oid.ofBytes(cid_bytes);
    var change_id: object.ChangeId = undefined;
    @memcpy(&change_id, cid_oid.bytes[0..16]);

    const change = object.Change{
        .tree = tree_oid,
        .parents = parents.items,
        .change_id = change_id,
        .timestamp = timestamp,
        .tz_offset_min = tz_offset,
        .author = author,
        .message = message,
    };
    const change_oid = try store.writeChange(change);
    if (mapped) |slot| {
        if (!slot.eql(change_oid)) {
            slot.* = change_oid;
            map.updated = true;
        }
    }
    try map.insert(cid.*, change_oid, false);
    return change_oid;
}

/// Import the FULL history of the git repo's HEAD branch into `store`. Walks the
/// commit DAG oldest-first (topological + reverse) so every commit's parents are
/// imported before it, reproducing the full ancestry as superdetermine changes.
/// Returns the tip change Oid and updates the store's current branch ref.
pub fn importHead(store: *Store, git_repo_path: []const u8) !Oid {
    return importRefTo(store, git_repo_path, null, null);
}

/// Import one git branch's full history into `store`. `git_ref` is any git
/// revspec — a branch shorthand, tag, remote-tracking ref, raw SHA, `HEAD~3`
/// (null means the repo's HEAD) — and `dest_branch` is the sdt branch to
/// point at the imported tip (null means the sdt HEAD branch).
pub fn importRefTo(store: *Store, git_repo_path: []const u8, git_ref: ?[]const u8, dest_branch: ?[]const u8) !Oid {
    const alloc = store.alloc;
    const tip = try importRefChange(store, git_repo_path, git_ref);

    const head_branch = try store.headBranch();
    defer alloc.free(head_branch);
    const branch = if (dest_branch) |b| b else head_branch;
    try store.updateRef(branch, tip);

    return tip;
}

pub fn importRefChange(store: *Store, git_repo_path: []const u8, git_ref: ?[]const u8) !Oid {
    ensureInit();
    const alloc = store.alloc;

    const path_z = try alloc.dupeSentinel(u8, git_repo_path, 0);
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, path_z.ptr));
    defer c.git_repository_free(repo);

    var head_oid: c.git_oid = undefined;
    if (git_ref) |r| {
        const spec_z = try alloc.dupeSentinel(u8, r, 0);
        defer alloc.free(spec_z);
        var obj: ?*c.git_object = null;
        if (c.git_revparse_single(&obj, repo, spec_z.ptr) != 0) {
            var ref_buf: [512]u8 = undefined;
            const ref_name = try std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{r}, 0);
            try check(c.git_revparse_single(&obj, repo, ref_name.ptr));
        }
        defer c.git_object_free(obj);
        var peeled: ?*c.git_object = null;
        try check(c.git_object_peel(&peeled, obj, c.GIT_OBJECT_COMMIT));
        defer c.git_object_free(peeled);
        _ = c.git_oid_cpy(&head_oid, c.git_object_id(peeled));
    } else {
        var head_ref: ?*c.git_reference = null;
        try check(c.git_repository_head(&head_ref, repo));
        defer c.git_reference_free(head_ref);

        var commit_obj: ?*c.git_object = null;
        try check(c.git_reference_peel(&commit_obj, head_ref, c.GIT_OBJECT_COMMIT));
        defer c.git_object_free(commit_obj);
        _ = c.git_oid_cpy(&head_oid, c.git_object_id(commit_obj));
    }

    var map = try Gitmap.load(store);
    defer map.deinit();

    var batch: ImportBatch = .{};
    defer batch.deinit(alloc);
    const tip = try importReachable(store, repo, &map, &head_oid, &.{}, null, &batch);

    try map.save(store);

    return tip;
}

fn importReachable(
    store: *Store,
    repo: ?*c.git_repository,
    map: *Gitmap,
    head_oid: *const c.git_oid,
    hide: []const c.git_oid,
    imported: ?*usize,
    batch: *ImportBatch,
) !Oid {
    var walk: ?*c.git_revwalk = null;
    try check(c.git_revwalk_new(&walk, repo));
    defer c.git_revwalk_free(walk);
    _ = c.git_revwalk_sorting(walk, c.GIT_SORT_TOPOLOGICAL | c.GIT_SORT_REVERSE);
    try check(c.git_revwalk_push(walk, head_oid));
    for (hide) |*h| _ = c.git_revwalk_hide(walk, h);

    lfs_unresolved = 0;
    var session = lfsSessionFor(store, repo, null);
    defer if (session) |*s| {
        lfs_unresolved = s.unresolved;
        s.deinit();
    };

    var woid: c.git_oid = undefined;
    while (true) {
        const next = c.git_revwalk_next(&woid, walk);
        if (next == c.GIT_ITEROVER) break;
        try check(next);
        const before = map.git_to_gr.count();
        _ = importCommit(store, repo, map, &woid, if (session) |*s| s else null, batch) catch |err| {
            try map.save(store);
            return err;
        };
        if (imported) |n| {
            if (map.git_to_gr.count() != before) n.* += 1;
        }
    }

    const tip = map.lookupGr(head_oid) orelse return Oid.zero();
    return if (store.has(tip)) tip else Oid.zero();
}

/// Push every local branch tip and every tag's target commit onto `walk`, so it
/// covers exactly the history an import has to cover.
fn pushImportTips(walk: ?*c.git_revwalk, repo: ?*c.git_repository) !void {
    {
        var iter: ?*c.git_branch_iterator = null;
        if (c.git_branch_iterator_new(&iter, repo, c.GIT_BRANCH_LOCAL) == 0) {
            defer c.git_branch_iterator_free(iter);
            var ref: ?*c.git_reference = null;
            var btype: c.git_branch_t = undefined;
            while (c.git_branch_next(&ref, &btype, iter) == 0) {
                defer c.git_reference_free(ref);
                var obj: ?*c.git_object = null;
                if (c.git_reference_peel(&obj, ref, c.GIT_OBJECT_COMMIT) == 0) {
                    defer c.git_object_free(obj);
                    try check(c.git_revwalk_push(walk, c.git_object_id(obj)));
                }
            }
        }
    }
    {
        var tagnames: c.git_strarray = undefined;
        if (c.git_tag_list(&tagnames, repo) == 0) {
            defer c.git_strarray_dispose(&tagnames);
            var i: usize = 0;
            while (i < tagnames.count) : (i += 1) {
                var rbuf: [512]u8 = undefined;
                const rn = std.mem.printSentinel(&rbuf, "refs/tags/{s}", .{std.mem.span(tagnames.strings[i])}, 0) catch continue;
                var ref: ?*c.git_reference = null;
                if (c.git_reference_lookup(&ref, repo, rn.ptr) != 0) continue;
                defer c.git_reference_free(ref);
                var obj: ?*c.git_object = null;
                if (c.git_reference_peel(&obj, ref, c.GIT_OBJECT_COMMIT) == 0) {
                    defer c.git_object_free(obj);
                    try check(c.git_revwalk_push(walk, c.git_object_id(obj)));
                }
            }
        }
    }
}

const OriginTip = struct { name: []const u8, id: c.git_oid };

fn readOriginTips(alloc: std.mem.Allocator, repo: ?*c.git_repository) ![]OriginTip {
    var references: ?*c.git_reference_iterator = null;
    try check(c.git_reference_iterator_glob_new(&references, repo, "refs/remotes/origin/*"));
    defer c.git_reference_iterator_free(references);

    const prefix = "refs/remotes/origin/";
    var tips: std.ArrayList(OriginTip) = .empty;
    errdefer {
        for (tips.items) |tip| alloc.free(tip.name);
        tips.deinit(alloc);
    }
    while (true) {
        var ref: ?*c.git_reference = null;
        const next = c.git_reference_next(&ref, references);
        if (next == c.GIT_ITEROVER) break;
        try check(next);
        defer c.git_reference_free(ref);
        const id = c.git_reference_target(ref);
        if (id == null) continue;
        const full_name = std.mem.span(c.git_reference_name(ref));
        const name = try alloc.dupe(u8, full_name[prefix.len..]);
        errdefer alloc.free(name);
        try tips.append(alloc, .{ .name = name, .id = id.* });
    }
    return tips.toOwnedSlice(alloc);
}

fn writeImportedBranch(store: *Store, name: []const u8, id: Oid) !void {
    if ((store.readRef(name) catch Oid.zero()).eql(id)) return;
    try branches.prepareRefPath(store, name);
    try store.updateRef(name, id);
}

/// Import ALL local branches and ALL tags (each with full history) from the git
/// repo into `store`. Shared ancestry is imported once (deduped via the gitmap).
/// Creates gr `refs/heads/<name>` for each local branch and `refs/tags/<name>`
/// for each tag (peeled to its commit). Points gr HEAD at the git repo's HEAD
/// branch. Lossless in structure/content/metadata (git SHAs are not preserved;
/// gr re-hashes with its own content-addressed store).
pub fn importAll(store: *Store, git_repo_path: []const u8, progress: ?*Progress) !void {
    return importGitHistory(store, git_repo_path, progress, false);
}

pub fn importClonedHistory(store: *Store, git_repo_path: []const u8, progress: ?*Progress) !void {
    return importGitHistory(store, git_repo_path, progress, true);
}

fn importGitHistory(store: *Store, git_repo_path: []const u8, progress: ?*Progress, include_origin: bool) !void {
    ensureInit();
    const alloc = store.alloc;

    const path_z = try alloc.dupeSentinel(u8, git_repo_path, 0);
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, path_z.ptr));
    defer c.git_repository_free(repo);

    var map = try Gitmap.load(store);
    defer map.deinit();

    var walk: ?*c.git_revwalk = null;
    try check(c.git_revwalk_new(&walk, repo));
    defer c.git_revwalk_free(walk);
    _ = c.git_revwalk_sorting(walk, c.GIT_SORT_TOPOLOGICAL | c.GIT_SORT_REVERSE);
    try pushImportTips(walk, repo);
    const origin: []const OriginTip = if (include_origin) try readOriginTips(alloc, repo) else &.{};
    defer if (include_origin) {
        for (origin) |tip| alloc.free(tip.name);
        alloc.free(origin);
    };
    for (origin) |*tip| {
        try check(c.git_revwalk_push(walk, &tip.id));
    }

    // Count the walk up front so the import bar has a real denominator. Only
    // worth the second pass when someone is watching it.
    const show_progress = progress != null and ui.isTty();
    const fresh_clone = include_origin and c.git_repository_is_bare(repo) == 1 and map.git_to_gr.count() == 0;
    const retain_commits = show_progress or fresh_clone;
    var commits: std.ArrayList(c.git_oid) = .empty;
    defer commits.deinit(alloc);
    if (retain_commits) {
        var cid: c.git_oid = undefined;
        while (true) {
            const next = c.git_revwalk_next(&cid, walk);
            if (next == c.GIT_ITEROVER) break;
            try check(next);
            try commits.append(alloc, cid);
        }
    }

    lfs_unresolved = 0;
    var session = lfsSessionFor(store, repo, null);
    defer if (session) |*s| {
        lfs_unresolved = s.unresolved;
        s.deinit();
    };

    // Import the whole reachable DAG oldest-first.
    errdefer if (progress) |p| p.finish();
    var batch: ImportBatch = .{};
    defer batch.deinit(alloc);
    if (fresh_clone) {
        batch.directories = .empty;
        batch.encoded_trees = true;
        batch.subtrees.remaining = 32 * 1024 * 1024;
        batch.subtrees.cache_internal = true;
    }
    const active_session = if (session) |*s| s else null;
    if (fresh_clone) try store.beginImportPack();
    errdefer if (fresh_clone) store.abortImportPack();
    if (fresh_clone) try preindexBlobs(store, repo, path_z, commits.items, &batch, if (active_session) |s| s.smudge else false, progress);
    if (retain_commits) {
        for (commits.items, 1..) |*cid, imported| {
            _ = try importCommit(store, repo, &map, cid, active_session, &batch);
            if (progress) |p| p.update(.importing, imported, commits.items.len);
        }
        if (progress) |p| p.finish();
    } else {
        var cid: c.git_oid = undefined;
        while (true) {
            const next = c.git_revwalk_next(&cid, walk);
            if (next == c.GIT_ITEROVER) break;
            try check(next);
            _ = try importCommit(store, repo, &map, &cid, active_session, &batch);
        }
    }

    if (fresh_clone) try store.finishImportPack();

    // Create sdt branch refs.
    {
        var iter: ?*c.git_branch_iterator = null;
        try check(c.git_branch_iterator_new(&iter, repo, c.GIT_BRANCH_LOCAL));
        defer c.git_branch_iterator_free(iter);
        var ref: ?*c.git_reference = null;
        var btype: c.git_branch_t = undefined;
        while (c.git_branch_next(&ref, &btype, iter) == 0) {
            defer c.git_reference_free(ref);
            var name_c: [*c]const u8 = null;
            if (c.git_branch_name(&name_c, ref) != 0) continue;
            var obj: ?*c.git_object = null;
            if (c.git_reference_peel(&obj, ref, c.GIT_OBJECT_COMMIT) != 0) continue;
            defer c.git_object_free(obj);
            const name = std.mem.span(name_c);
            if (map.lookupGr(c.git_object_id(obj))) |gr| {
                try writeImportedBranch(store, name, gr);
            }
        }
    }
    for (origin) |*tip| {
        if (store.refExists(tip.name)) continue;
        if (map.lookupGr(&tip.id)) |gr| try writeImportedBranch(store, tip.name, gr);
    }
    // Create gr tag refs (lightweight; hex + '\n').
    {
        var tagnames: c.git_strarray = undefined;
        if (c.git_tag_list(&tagnames, repo) == 0) {
            defer c.git_strarray_dispose(&tagnames);
            if (tagnames.count > 0) try store.root.createDirPath(store.io, "refs/tags");
            var i: usize = 0;
            while (i < tagnames.count) : (i += 1) {
                const tname = std.mem.span(tagnames.strings[i]);
                var rbuf: [512]u8 = undefined;
                const rn = std.mem.printSentinel(&rbuf, "refs/tags/{s}", .{tname}, 0) catch continue;
                var ref: ?*c.git_reference = null;
                if (c.git_reference_lookup(&ref, repo, rn.ptr) != 0) continue;
                defer c.git_reference_free(ref);
                var obj: ?*c.git_object = null;
                if (c.git_reference_peel(&obj, ref, c.GIT_OBJECT_COMMIT) != 0) continue;
                defer c.git_object_free(obj);
                if (map.lookupGr(c.git_object_id(obj))) |gr| {
                    var pbuf: [512]u8 = undefined;
                    const pth = std.fmt.bufPrint(&pbuf, "refs/tags/{s}", .{tname}) catch continue;
                    try store.root.createDirPath(store.io, std.fs.path.dirnamePosix(pth).?);
                    var hbuf: [65]u8 = undefined;
                    _ = gr.toHex(hbuf[0..64]);
                    hbuf[64] = '\n';
                    try store.root.writeFile(store.io, .{ .sub_path = pth, .data = hbuf[0..65] });
                }
            }
        }
    }

    // Point gr HEAD at the git repo's HEAD branch so gr commands resolve.
    {
        var hr: ?*c.git_reference = null;
        if (c.git_repository_head(&hr, repo) == 0) {
            defer c.git_reference_free(hr);
            const sh = c.git_reference_shorthand(hr);
            if (sh != null) {
                const name = std.mem.span(sh);
                const current = if (map.updated) null else store.headBranch() catch null;
                defer if (current) |branch| alloc.free(branch);
                if (current == null or !std.mem.eql(u8, current.?, name)) try store.setHeadBranch(name);
            }
        }
    }

    try map.save(store);
}

fn gitFilemode(mode: object.Mode) c.git_filemode_t {
    return switch (mode) {
        .executable => c.GIT_FILEMODE_BLOB_EXECUTABLE,
        .symlink => c.GIT_FILEMODE_LINK,
        .gitlink => c.GIT_FILEMODE_COMMIT,
        else => c.GIT_FILEMODE_BLOB,
    };
}

const ExportNode = struct {
    is_dir: bool,
    children: std.StringHashMapUnmanaged(*ExportNode),
    blob_oid: c.git_oid,
    filemode: c.git_filemode_t,

    fn newDir(alloc: std.mem.Allocator) !*ExportNode {
        const n = try alloc.create(ExportNode);
        n.* = .{ .is_dir = true, .children = .{}, .blob_oid = undefined, .filemode = 0 };
        return n;
    }
};

/// Recursively write an ExportNode directory into `repo`, returning its git tree Oid.
fn writeExportTree(repo: ?*c.git_repository, node: *ExportNode) !c.git_oid {
    var bld: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&bld, repo, null));
    defer c.git_treebuilder_free(bld);

    var it = node.children.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        const child = kv.value_ptr.*;
        var name_z_buf: [1024]u8 = undefined;
        if (name.len >= name_z_buf.len) return Error.GitError;
        @memcpy(name_z_buf[0..name.len], name);
        name_z_buf[name.len] = 0;
        const name_z: [*c]const u8 = @ptrCast(&name_z_buf);
        if (child.is_dir) {
            var sub = try writeExportTree(repo, child);
            try check(c.git_treebuilder_insert(null, bld, name_z, &sub, c.GIT_FILEMODE_TREE));
        } else {
            try check(c.git_treebuilder_insert(null, bld, name_z, &child.blob_oid, child.filemode));
        }
    }

    var out: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&out, bld));
    return out;
}

/// Split "Name <email>" into name/email spans. Falls back to the whole string.
fn splitAuthor(author: []const u8) struct { name: []const u8, email: []const u8 } {
    if (std.mem.lastIndexOfScalar(u8, author, '<')) |lt| {
        const gt = std.mem.lastIndexOfScalar(u8, author, '>') orelse author.len;
        const name = std.mem.trim(u8, author[0..lt], " \t");
        const email = if (gt > lt + 1) author[lt + 1 .. gt] else "";
        return .{
            .name = if (name.len == 0) "superdetermine" else name,
            .email = if (email.len == 0) "none@superdetermine" else email,
        };
    }
    return .{ .name = if (author.len == 0) "superdetermine" else author, .email = "none@superdetermine" };
}

/// Git blobs already written during one export, keyed by the superdetermine blob
/// they came from. Every saved state carries a FULL tree, so without this a file
/// that never changed is re-read and re-compressed once per state: exporting a
/// long history of a large tree turns quadratic and looks like a hang.
const BlobCache = struct {
    /// How the superdetermine blob was turned into git bytes. `plain` is the
    /// content verbatim, `pointer` is content that already was an LFS pointer,
    /// `cleaned` is content replaced by a pointer under the LFS rules of that
    /// state. The last two are only reusable where the same rules still apply.
    const Kind = enum { plain, pointer, cleaned };

    const Entry = struct {
        git_oid: c.git_oid,
        kind: Kind,
        lfs_oid_hex: [64]u8,
        lfs_size: u64,
    };

    map: std.AutoHashMapUnmanaged([Oid.len]u8, Entry) = .{},

    fn deinit(self: *BlobCache, alloc: std.mem.Allocator) void {
        self.map.deinit(alloc);
    }

    fn get(self: *const BlobCache, blob: Oid) ?Entry {
        return self.map.get(blob.bytes);
    }

    fn put(self: *BlobCache, alloc: std.mem.Allocator, blob: Oid, entry: Entry) !void {
        try self.map.put(alloc, blob.bytes, entry);
    }
};

/// Build a git tree object in `repo` from a superdetermine flat Tree, returning the
/// looked-up git tree (caller frees). Reuses the nested ExportNode builder.
fn buildGitTree(
    store: *Store,
    repo: ?*c.git_repository,
    tree: object.Tree,
    sess: ?*lfs.Session,
    cache: ?*BlobCache,
) !?*c.git_tree {
    const alloc = store.alloc;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const root = try ExportNode.newDir(aa);

    // `.gitattributes` travels in the tree itself, so each exported change gets
    // the LFS rules that were in force at that point in history.
    var attrs = try lfs.attributesFromTree(store, tree);
    defer attrs.deinit();

    for (tree.entries) |e| {
        if (e.mode == .sealed) continue;
        var blob_oid: ?c.git_oid = null;
        if (e.mode == .gitlink) {
            const hex = try store.readFileContent(e.blob);
            defer alloc.free(hex);
            if (hex.len != 40) return Store.Error.CorruptObject;
            blob_oid = parseGitOid(hex) orelse return Store.Error.CorruptObject;
        } else if (cache) |bc| {
            if (bc.get(e.blob)) |hit| {
                const usable = switch (hit.kind) {
                    .plain => sess == null or !attrs.isLfs(e.path),
                    .pointer => true,
                    .cleaned => sess != null and attrs.isLfs(e.path),
                };
                if (usable) {
                    if (sess) |s| {
                        if (hit.kind != .plain) s.markPending(&hit.lfs_oid_hex, hit.lfs_size) catch {};
                    }
                    blob_oid = hit.git_oid;
                }
            }
        }

        if (blob_oid == null) {
            const content = try store.readFileContent(e.blob);
            defer alloc.free(content);

            // Git LFS clean: a tracked path is committed to git as a pointer, with
            // the real bytes landing in the destination repo's LFS cache (and queued
            // for upload on push).
            var pointer: ?[]u8 = null;
            defer if (pointer) |p| alloc.free(p);
            var kind: BlobCache.Kind = .plain;
            var lfs_oid_hex: [64]u8 = @as([64]u8, @splat(0));
            var lfs_size: u64 = 0;
            if (sess) |s| {
                if (lfs.parsePointer(content)) |existing| {
                    s.markPending(&existing.oid_hex, existing.size) catch {};
                    kind = .pointer;
                    lfs_oid_hex = existing.oid_hex;
                    lfs_size = existing.size;
                } else if (attrs.isLfs(e.path)) {
                    const hex = try s.writeObject(content);
                    s.markPending(&hex, content.len) catch {};
                    pointer = try lfs.pointerForContent(alloc, content);
                    kind = .cleaned;
                    lfs_oid_hex = hex;
                    lfs_size = content.len;
                }
            }
            const payload: []const u8 = pointer orelse content;

            var id: c.git_oid = undefined;
            try check(c.git_blob_create_from_buffer(&id, repo, payload.ptr, payload.len));
            blob_oid = id;
            exported_blobs += 1;
            if (cache) |bc| try bc.put(alloc, e.blob, .{
                .git_oid = id,
                .kind = kind,
                .lfs_oid_hex = lfs_oid_hex,
                .lfs_size = lfs_size,
            });
        }

        exported_files += 1;
        if (live_progress) |p| p.update(.exporting, exported_files, null);

        var cur = root;
        var comp_it = std.mem.splitScalar(u8, e.path, '/');
        var comp = comp_it.next() orelse continue;
        while (comp_it.peek() != null) : (comp = comp_it.next().?) {
            if (comp.len == 0) continue;
            const gop = try cur.children.getOrPut(aa, comp);
            if (!gop.found_existing) {
                gop.key_ptr.* = try aa.dupe(u8, comp);
                gop.value_ptr.* = try ExportNode.newDir(aa);
            }
            cur = gop.value_ptr.*;
        }
        const gop = try cur.children.getOrPut(aa, comp);
        gop.key_ptr.* = try aa.dupe(u8, comp);
        const leaf = try aa.create(ExportNode);
        leaf.* = .{ .is_dir = false, .children = .{}, .blob_oid = blob_oid.?, .filemode = gitFilemode(e.mode) };
        gop.value_ptr.* = leaf;
    }

    var git_tree_oid = try writeExportTree(repo, root);
    var git_tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&git_tree, repo, &git_tree_oid));
    return git_tree;
}

/// Collect the ancestors of `tip` (inclusive) into `out` in oldest-first order
/// (a change appears after all its parents). `seen` dedups shared ancestors.
fn collectChain(store: *Store, o: Oid, out: *std.ArrayList(Oid), seen: *std.AutoHashMapUnmanaged([Oid.len]u8, void), repo: ?*c.git_repository, anchors: ?*const Gitmap) !void {
    const alloc = store.alloc;
    if ((try seen.getOrPut(alloc, o.bytes)).found_existing) return;
    if (anchors) |map| {
        if (existingGitCommit(repo, map, o) != null) return;
    }
    const change = try store.readChange(o);
    defer object.freeChange(alloc, change);
    for (change.parents) |p| try collectChain(store, p, out, seen, repo, anchors);
    try out.append(alloc, o);
}

fn existingGitCommit(repo: ?*c.git_repository, map: *const Gitmap, gr: Oid) ?c.git_oid {
    const id = map.lookupGit(gr) orelse return null;
    var commit: ?*c.git_commit = null;
    if (c.git_commit_lookup(&commit, repo, &id) != 0) return null;
    c.git_commit_free(commit);
    return id;
}

const ExportedCommits = std.AutoHashMapUnmanaged([Oid.len]u8, c.git_oid);

/// Export a single gr change as a git commit (parents already exported/mapped).
/// Reuses the mapped git commit if it still exists in `repo`. Root changes (no
/// gr parents) chain onto `graft` if provided (used to fast-forward onto an
/// existing branch tip). Returns the git commit id and records it in the map.
fn exportChange(store: *Store, repo: ?*c.git_repository, map: *Gitmap, written: *const ExportedCommits, gr: Oid, graft: ?*const c.git_oid, sess: ?*lfs.Session, cache: ?*BlobCache, fresh: bool) !c.git_oid {
    if (!fresh) {
        if (existingGitCommit(repo, map, gr)) |existing| return existing;
    }

    const alloc = store.alloc;
    const change = try store.readChange(gr);
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    const git_tree = try buildGitTree(store, repo, tree, sess, cache);
    defer c.git_tree_free(git_tree);

    const parsed = splitAuthor(change.author);
    const name_z = try alloc.dupeSentinel(u8, parsed.name, 0);
    defer alloc.free(name_z);
    const email_z = try alloc.dupeSentinel(u8, parsed.email, 0);
    defer alloc.free(email_z);
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, name_z.ptr, email_z.ptr, @intCast(change.timestamp), @intCast(change.tz_offset_min)));
    defer c.git_signature_free(sig);
    const msg_z = try alloc.dupeSentinel(u8, change.message, 0);
    defer alloc.free(msg_z);

    var parent_commits: std.ArrayList(?*const c.git_commit) = .empty;
    defer {
        for (parent_commits.items) |pc| c.git_commit_free(@constCast(pc));
        parent_commits.deinit(alloc);
    }
    if (change.parents.len == 0) {
        if (graft) |g| {
            var pc: ?*c.git_commit = null;
            if (c.git_commit_lookup(&pc, repo, g) == 0) try parent_commits.append(alloc, pc);
        }
    } else {
        for (change.parents) |p| {
            const goid = written.get(p.bytes) orelse map.lookupGit(p) orelse return Error.GitError;
            var pc: ?*c.git_commit = null;
            try check(c.git_commit_lookup(&pc, repo, &goid));
            errdefer c.git_commit_free(pc);
            try parent_commits.append(alloc, pc);
        }
    }

    var commit_oid: c.git_oid = undefined;
    const pn: usize = parent_commits.items.len;
    if (pn == 0) {
        try check(c.git_commit_create(&commit_oid, repo, null, sig, sig, null, msg_z.ptr, git_tree, 0, null));
    } else {
        try check(c.git_commit_create(&commit_oid, repo, null, sig, sig, null, msg_z.ptr, git_tree, @intCast(pn), parent_commits.items.ptr));
    }
    try map.insert(commit_oid, gr, fresh);
    return commit_oid;
}

/// Export the full history reachable from `tip` into `repo`, oldest-first.
/// Returns the git commit id of the tip.
fn exportChain(store: *Store, repo: ?*c.git_repository, map: *Gitmap, tip: Oid, graft: ?*const c.git_oid, sess: ?*lfs.Session, fresh: bool) !c.git_oid {
    const alloc = store.alloc;
    const can_anchor = !fresh and c.git_repository_is_shallow(repo) == 0;
    if (can_anchor) {
        if (existingGitCommit(repo, map, tip)) |existing| return existing;
    }
    var out: std.ArrayList(Oid) = .empty;
    defer out.deinit(alloc);
    var seen: std.AutoHashMapUnmanaged([Oid.len]u8, void) = .empty;
    defer seen.deinit(alloc);
    try collectChain(store, tip, &out, &seen, repo, if (can_anchor) map else null);
    if (out.items.len == 0) return existingGitCommit(repo, map, tip) orelse Error.GitError;
    var cache: BlobCache = .{};
    defer cache.deinit(alloc);
    var written: ExportedCommits = .empty;
    defer written.deinit(alloc);
    var last: c.git_oid = undefined;
    for (out.items) |o| {
        last = try exportChange(store, repo, map, &written, o, graft, sess, &cache, fresh);
        try written.put(alloc, o.bytes, last);
    }
    return last;
}

/// Pick the git branch that superdetermine branch `branch` mirrors onto, in the
/// dest repo `repo`. Caller frees.
///   - if `git_branch` is non-null, that branch is used verbatim;
///   - else if the dest repo already has a branch of the same name, that one is
///     used, so work on `feature` lands on git's `feature` and never on whatever
///     git happens to have checked out;
///   - else the dest repo's HEAD branch shorthand, unless that shorthand names
///     some OTHER superdetermine branch, in which case it is that branch's
///     mirror and must not be written to. This is what keeps the common
///     colocated case (sdt on `main`, git on `master`, no sdt `master`) updating
///     `master` as before;
///   - else it falls back to the superdetermine branch name.
fn resolveTargetBranch(
    store: *Store,
    repo: ?*c.git_repository,
    git_branch: ?[]const u8,
    branch: []const u8,
) ![]u8 {
    const alloc = store.alloc;
    if (git_branch) |gb| return alloc.dupe(u8, gb);

    var same_buf: [512]u8 = undefined;
    if (std.mem.printSentinel(&same_buf, "refs/heads/{s}", .{branch}, 0)) |same_ref| {
        var same_oid: c.git_oid = undefined;
        if (c.git_reference_name_to_id(&same_oid, repo, same_ref.ptr) == 0) {
            return alloc.dupe(u8, branch);
        }
    } else |_| {}

    var head_ref: ?*c.git_reference = null;
    if (c.git_repository_head_detached(repo) == 0 and c.git_repository_head(&head_ref, repo) == 0) {
        defer c.git_reference_free(head_ref);
        const short = c.git_reference_shorthand(head_ref);
        if (short != null) {
            const name = std.mem.span(short);
            if (!store.refExists(name)) return alloc.dupe(u8, name);
        }
    }
    return alloc.dupe(u8, branch);
}

/// Export the superdetermine store's HEAD branch (FULL history) into a git repo at
/// `dest_git_repo_path`, creating (init) the repo if absent. Into a fresh repo
/// this reproduces the whole branch history losslessly (git assigns new SHAs).
pub fn exportHead(store: *Store, dest_git_repo_path: []const u8) !void {
    try exportHeadTo(store, dest_git_repo_path, null);
}

/// Branch-aware full-history export. Materializes the entire gr HEAD-branch
/// history as commits in the dest git repo on a target git branch chosen by
/// `resolveTargetBranch`.
/// If the target branch already exists, the gr root(s) are grafted onto its tip
/// so the update fast-forwards rather than replacing existing history (unforced
/// exports only; see `exportHeadToForced`).
pub fn exportHeadTo(store: *Store, dest_git_repo_path: []const u8, git_branch: ?[]const u8) !void {
    try exportHeadToForced(store, dest_git_repo_path, git_branch, false);
}

/// As `exportHeadTo`, but `force` opts out of the fast-forward guard and of the
/// graft, and rebuilds the chain's commits from sdt truth instead of reusing the
/// gitmap's existing ones, so a chain that was previously exported grafted is
/// repaired rather than replayed. It is how the caller says "yes, drop the
/// git-side commits I was just shown".
pub fn exportHeadToForced(store: *Store, dest_git_repo_path: []const u8, git_branch: ?[]const u8, force: bool) !void {
    return exportHeadMode(store, dest_git_repo_path, git_branch, if (force) .rebuild else .graft);
}

/// As `exportHeadTo`, but for a branch superdetermine has rewritten under git's
/// feet: no graft onto git's tip and no fast-forward guard, and the commits sdt
/// already exported are reused for the changes the rewrite did not touch.
///
/// That reuse is the whole difference from `--force`. Rebuilding every commit
/// changes every id on the branch for content that did not move, which is not
/// something a split asked for.
pub fn exportHeadRewritten(store: *Store, dest_git_repo_path: []const u8, git_branch: ?[]const u8) !void {
    return exportHeadMode(store, dest_git_repo_path, git_branch, .rewrite);
}

/// How an export treats the commits already on the target git branch.
const ExportMode = enum {
    /// Graft sdt's roots onto git's tip, and refuse anything that is not a
    /// fast-forward.
    graft,
    /// Replace the branch, rebuilding every commit from sdt truth.
    rebuild,
    /// Replace the branch, reusing the commits sdt already exported for the
    /// changes a rewrite left alone.
    rewrite,
};

fn exportHeadMode(store: *Store, dest_git_repo_path: []const u8, git_branch: ?[]const u8, mode: ExportMode) !void {
    const target = try exportHeadModeTarget(store, dest_git_repo_path, git_branch, mode);
    store.alloc.free(target);
}

fn exportHeadModeTarget(store: *Store, dest_git_repo_path: []const u8, git_branch: ?[]const u8, mode: ExportMode) ![]u8 {
    ensureInit();
    exported_files = 0;
    exported_blobs = 0;
    const alloc = store.alloc;

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const tip_gr = try store.readRef(branch);

    const path_z = try alloc.dupeSentinel(u8, dest_git_repo_path, 0);
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) {
        try check(c.git_repository_init(&repo, path_z.ptr, 0));
    }
    defer c.git_repository_free(repo);

    const target = try resolveTargetBranch(store, repo, git_branch, branch);
    errdefer alloc.free(target);

    var ref_buf: [512]u8 = undefined;
    const ref_name = try std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{target}, 0);

    var graft_oid: c.git_oid = undefined;
    const have_graft = c.git_reference_name_to_id(&graft_oid, repo, ref_name.ptr) == 0;

    var map = try Gitmap.load(store);
    defer map.deinit();

    var session = lfsSessionFor(store, repo, null);
    defer if (session) |*s| s.deinit();

    const tip_git = try exportChain(
        store,
        repo,
        &map,
        tip_gr,
        if (have_graft and mode == .graft) &graft_oid else null,
        if (session) |*s| s else null,
        mode == .rebuild,
    );

    if (mode == .graft) try guardFastForward(repo, ref_name.ptr, &tip_git, target);

    var newref: ?*c.git_reference = null;
    try check(c.git_reference_create(&newref, repo, ref_name.ptr, &tip_git, 1, null));
    c.git_reference_free(newref);
    try check(c.git_repository_set_head(repo, ref_name.ptr));

    try map.save(store);
    return target;
}

/// Export ALL gr branches and tags (each with full history) into `dest`. Into a
/// fresh/empty git repo this reproduces the whole project graph.
pub fn exportAll(store: *Store, dest_git_repo_path: []const u8) !void {
    try exportAllForced(store, dest_git_repo_path, false);
}

pub fn exportAllForced(store: *Store, dest_git_repo_path: []const u8, force: bool) !void {
    ensureInit();
    exported_files = 0;
    exported_blobs = 0;
    const alloc = store.alloc;

    const path_z = try alloc.dupeSentinel(u8, dest_git_repo_path, 0);
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) {
        try check(c.git_repository_init(&repo, path_z.ptr, 0));
    }
    defer c.git_repository_free(repo);

    var map = try Gitmap.load(store);
    defer map.deinit();

    const head_branch = try store.headBranch();
    defer alloc.free(head_branch);

    var session = lfsSessionFor(store, repo, null);
    defer if (session) |*s| s.deinit();

    // Export every sdt branch.
    {
        const names = try branches.list(store, alloc);
        defer {
            for (names) |name| alloc.free(name);
            alloc.free(names);
        }
        for (names) |bname| {
            const tip_gr = store.readRef(bname) catch continue;

            var ref_buf: [512]u8 = undefined;
            const ref_name = try std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{bname}, 0);
            var graft_oid: c.git_oid = undefined;
            const have_graft = c.git_reference_name_to_id(&graft_oid, repo, ref_name.ptr) == 0;

            const tip_git = try exportChain(store, repo, &map, tip_gr, if (have_graft and !force) &graft_oid else null, if (session) |*s| s else null, force);
            if (!force) try guardFastForward(repo, ref_name.ptr, &tip_git, bname);
            var newref: ?*c.git_reference = null;
            try check(c.git_reference_create(&newref, repo, ref_name.ptr, &tip_git, 1, null));
            c.git_reference_free(newref);
        }
    }

    // Point HEAD at the gr HEAD branch if it was exported.
    {
        var ref_buf: [512]u8 = undefined;
        const ref_name = try std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{head_branch}, 0);
        var tmp_oid: c.git_oid = undefined;
        if (c.git_reference_name_to_id(&tmp_oid, repo, ref_name.ptr) == 0) {
            _ = c.git_repository_set_head(repo, ref_name.ptr);
        }
    }

    // Export every gr tag as a lightweight git tag.
    if (store.root.openDir(store.io, "refs/tags", .{ .iterate = true })) |*tdir_const| {
        var tdir = tdir_const.*;
        defer tdir.close(store.io);
        var it = try tdir.walk(alloc);
        defer it.deinit();
        while (try it.next(store.io)) |entry| {
            if (entry.kind != .file) continue;
            const data = tdir.readFileAlloc(store.io, entry.path, alloc, .unlimited) catch continue;
            defer alloc.free(data);
            const trimmed = std.mem.trim(u8, data, "\n \t\r");
            const gr = Oid.fromHex(trimmed) catch continue;
            const git_oid = existingGitCommit(repo, &map, gr) orelse
                try exportChain(store, repo, &map, gr, null, if (session) |*s| s else null, force);
            var tref_buf: [512]u8 = undefined;
            const tref = try std.mem.printSentinel(&tref_buf, "refs/tags/{s}", .{entry.path}, 0);
            var tag_ref: ?*c.git_reference = null;
            if (c.git_reference_create(&tag_ref, repo, tref.ptr, &git_oid, 1, null) == 0) {
                c.git_reference_free(tag_ref);
            }
        }
    } else |_| {}

    try map.save(store);
}

/// Export ONLY the gr HEAD tip change as a single commit chained onto the target
/// branch's existing tip (fast-forward). Used by `pushRemote` so pushing to an
/// existing remote does not rewrite or replay entire gr history there.
fn exportTipOnto(store: *Store, dest_git_repo_path: []const u8, git_branch: ?[]const u8, sess: ?*lfs.Session) !void {
    ensureInit();
    exported_files = 0;
    exported_blobs = 0;
    const alloc = store.alloc;

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const change_oid = try store.readRef(branch);
    const change = try store.readChange(change_oid);
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    const path_z = try alloc.dupeSentinel(u8, dest_git_repo_path, 0);
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) {
        try check(c.git_repository_init(&repo, path_z.ptr, 0));
    }
    defer c.git_repository_free(repo);

    const target = try resolveTargetBranch(store, repo, git_branch, branch);
    defer alloc.free(target);

    const git_tree = try buildGitTree(store, repo, tree, sess, null);
    defer c.git_tree_free(git_tree);

    const parsed = splitAuthor(change.author);
    const name_z = try alloc.dupeSentinel(u8, parsed.name, 0);
    defer alloc.free(name_z);
    const email_z = try alloc.dupeSentinel(u8, parsed.email, 0);
    defer alloc.free(email_z);

    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, name_z.ptr, email_z.ptr, @intCast(change.timestamp), @intCast(change.tz_offset_min)));
    defer c.git_signature_free(sig);

    const msg_z = try alloc.dupeSentinel(u8, change.message, 0);
    defer alloc.free(msg_z);

    var ref_buf: [512]u8 = undefined;
    const ref_name = try std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{target}, 0);

    var parent_commit: ?*c.git_commit = null;
    defer if (parent_commit) |pc| c.git_commit_free(pc);
    var tip_oid: c.git_oid = undefined;
    if (c.git_reference_name_to_id(&tip_oid, repo, ref_name.ptr) == 0) {
        _ = c.git_commit_lookup(&parent_commit, repo, &tip_oid);
    }

    var commit_oid: c.git_oid = undefined;
    if (parent_commit) |pc| {
        var parents = [_]?*const c.git_commit{pc};
        try check(c.git_commit_create(&commit_oid, repo, null, sig, sig, null, msg_z.ptr, git_tree, 1, &parents));
    } else {
        try check(c.git_commit_create(&commit_oid, repo, null, sig, sig, null, msg_z.ptr, git_tree, 0, null));
    }

    try guardFastForward(repo, ref_name.ptr, &commit_oid, target);

    var newref: ?*c.git_reference = null;
    try check(c.git_reference_create(&newref, repo, ref_name.ptr, &commit_oid, 1, null));
    c.git_reference_free(newref);

    try check(c.git_repository_set_head(repo, ref_name.ptr));
}

/// Clone a git repo (local path or file:// URL) into `into_dir`, then import its
/// HEAD into `store` so the superdetermine ref is populated.
pub fn cloneGit(store: *Store, url_or_path: []const u8, into_dir: []const u8) !void {
    try cloneGitOnly(store.alloc, url_or_path, into_dir, null);
    try importClonedHistory(store, into_dir, null);
}

pub fn cloneGitOnly(
    alloc: std.mem.Allocator,
    url_or_path: []const u8,
    into_dir: []const u8,
    progress: ?*Progress,
) !void {
    try cloneGitOnlyImpl(alloc, url_or_path, into_dir, progress, false);
}

pub fn cloneBareSource(
    alloc: std.mem.Allocator,
    url_or_path: []const u8,
    into_dir: []const u8,
    progress: ?*Progress,
) !void {
    try cloneGitOnlyImpl(alloc, url_or_path, into_dir, progress, true);
}

fn cloneGitOnlyImpl(
    alloc: std.mem.Allocator,
    url_or_path: []const u8,
    into_dir: []const u8,
    progress: ?*Progress,
    bare: bool,
) !void {
    ensureInit();

    const url_z = try alloc.dupeSentinel(u8, url_or_path, 0);
    defer alloc.free(url_z);
    const into_z = try alloc.dupeSentinel(u8, into_dir, 0);
    defer alloc.free(into_z);

    resetCredCache();
    g_cred.token = envToken();

    var opts: c.git_clone_options = undefined;
    try check(c.git_clone_options_init(&opts, c.GIT_CLONE_OPTIONS_VERSION));
    opts.fetch_opts.callbacks.credentials = credentialsCb;
    if (progress) |p| {
        opts.fetch_opts.callbacks.transfer_progress = transferProgressCb;
        opts.fetch_opts.callbacks.payload = @ptrCast(p);
        opts.checkout_opts.progress_cb = checkoutProgressCb;
        opts.checkout_opts.progress_payload = @ptrCast(p);
    }

    opts.bare = @intFromBool(bare);
    if (bare) opts.local = c.GIT_CLONE_LOCAL;
    var repo: ?*c.git_repository = null;
    defer c.git_repository_free(repo);
    errdefer if (progress) |p| p.finish();
    try check(c.git_clone(&repo, url_z.ptr, into_z.ptr, &opts));
    if (progress) |p| p.finish();
}

/// Ensure `.sdt/gitmirror` exists as a real git repo and return its absolute path.
/// Caller frees the returned slice.
fn mirrorRepoPath(store: *Store) ![:0]u8 {
    return namedMirrorRepoPath(store, "gitmirror");
}

fn namedMirrorRepoPath(store: *Store, name: []const u8) ![:0]u8 {
    const io = store.io;
    const alloc = store.alloc;
    try store.root.createDirPath(io, name);
    const abs = try store.root.realPathFileAlloc(io, name, alloc);
    errdefer alloc.free(abs);
    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, abs.ptr) != 0) {
        const dir = try store.root.openDir(io, name, .{});
        defer dir.close(io);
        const lock = try dir.createFile(io, "init.lock", .{ .truncate = false, .lock = .exclusive });
        defer lock.close(io);
        if (c.git_repository_open(&repo, abs.ptr) != 0) try check(c.git_repository_init(&repo, abs.ptr, 0));
    }
    c.git_repository_free(repo);
    return abs;
}

/// Collect every Git LFS pointer blob in a git tree, recursively, as batch
/// requests. Caller frees each `oid_hex` and the list.
fn collectTreePointers(
    alloc: std.mem.Allocator,
    repo: ?*c.git_repository,
    odb: ?*c.git_odb,
    tree: ?*c.git_tree,
    out: *std.ArrayList(lfs.Request),
) !void {
    const n = c.git_tree_entrycount(tree);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const entry = c.git_tree_entry_byindex(tree, i);
        const etype = c.git_tree_entry_type(entry);
        if (etype == c.GIT_OBJECT_TREE) {
            var sub: ?*c.git_tree = null;
            if (c.git_tree_lookup(&sub, repo, c.git_tree_entry_id(entry)) != 0) continue;
            defer c.git_tree_free(sub);
            try collectTreePointers(alloc, repo, odb, sub, out);
            continue;
        }
        if (etype != c.GIT_OBJECT_BLOB) continue;
        const id = c.git_tree_entry_id(entry);
        var declared_size: usize = undefined;
        var kind: c.git_object_t = undefined;
        if (c.git_odb_read_header(&declared_size, &kind, odb, id) == 0 and
            (kind != c.GIT_OBJECT_BLOB or declared_size == 0 or declared_size > lfs.max_pointer_bytes)) continue;
        var blob: ?*c.git_blob = null;
        if (c.git_blob_lookup(&blob, repo, id) != 0) continue;
        defer c.git_blob_free(blob);
        const size: usize = @intCast(c.git_blob_rawsize(blob));
        if (size == 0 or size > lfs.max_pointer_bytes) continue;
        const bytes = @as([*]const u8, @ptrCast(c.git_blob_rawcontent(blob)))[0..size];
        const p = lfs.parsePointer(bytes) orelse continue;
        const hex = try alloc.dupe(u8, &p.oid_hex);
        errdefer alloc.free(hex);
        try out.append(alloc, .{ .oid_hex = hex, .size = p.size });
    }
}

/// Upload the LFS objects backing `branch`'s tip tree that `remote_url` does not
/// already have. Runs before the git push so the remote never ends up with
/// pointers whose content is missing. Best-effort: a repo with no LFS content,
/// no endpoint or no local cache simply uploads nothing.
fn uploadLfsForBranch(
    store: *Store,
    repo: ?*c.git_repository,
    branch: []const u8,
    remote_url: []const u8,
) !usize {
    const alloc = store.alloc;

    var session = lfsSessionFor(store, repo, remote_url) orelse return 0;
    defer session.deinit();
    if (!session.uploads or session.endpoint == null) return 0;

    var ref_buf: [512]u8 = undefined;
    const ref_name = std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{branch}, 0) catch return 0;
    var tip: c.git_oid = undefined;
    if (c.git_reference_name_to_id(&tip, repo, ref_name.ptr) != 0) return 0;
    var commit: ?*c.git_commit = null;
    if (c.git_commit_lookup(&commit, repo, &tip) != 0) return 0;
    defer c.git_commit_free(commit);
    var tree: ?*c.git_tree = null;
    if (c.git_commit_tree(&tree, commit) != 0) return 0;
    defer c.git_tree_free(tree);

    var reqs: std.ArrayList(lfs.Request) = .empty;
    defer {
        for (reqs.items) |r| alloc.free(r.oid_hex);
        reqs.deinit(alloc);
    }
    var odb: ?*c.git_odb = null;
    try check(c.git_repository_odb(&odb, repo));
    defer c.git_odb_free(odb);
    try collectTreePointers(alloc, repo, odb, tree, &reqs);
    if (reqs.items.len == 0) return 0;

    return session.uploadObjects(reqs.items) catch 0;
}

/// Push `refspec` from the git repo at `repo_path` with the git CLI.
///
/// libgit2 builds the whole pack with the connection to the remote already
/// open, so a first push of a long history can spend minutes on delta
/// compression without writing a byte; the remote gives up and the push dies
/// with a bare transport error where `git push` of the very same refspec
/// succeeds. git streams the pack as it builds it, and brings the user's
/// credential helper with it, so it is the fallback for exactly that case.
/// stderr is inherited, so git's own progress and any refusal from the remote
/// reach the terminal.
fn pushViaGitCli(alloc: std.mem.Allocator, repo_path: []const u8, remote_url: []const u8, refspec: []const u8) !void {
    const out = proc.capture(alloc, &.{ "git", "-C", repo_path, "push", remote_url, refspec }, "") catch return Error.GitError;
    defer out.deinit(alloc);
    if (!out.ok()) return Error.GitError;
}

fn pushWithFallback(
    alloc: std.mem.Allocator,
    repo_path: []const u8,
    remote_url: []const u8,
    refspec: [:0]u8,
    remote: ?*c.git_remote,
    opts: *c.git_push_options,
) !void {
    var refspec_array = [_][*c]u8{refspec.ptr};
    var refspecs = c.git_strarray{ .strings = &refspec_array, .count = refspec_array.len };
    var state: PushState = .{ .progress = live_progress };
    opts.callbacks.payload = &state;
    opts.callbacks.push_update_reference = pushUpdateReferenceCb;
    if (state.progress != null) {
        opts.callbacks.pack_progress = packProgressCb;
        opts.callbacks.push_transfer_progress = pushTransferProgressCb;
    }

    const rc = c.git_remote_push(remote, &refspecs, opts);
    if (state.rejected) {
        if (state.progress) |p| p.finish();
        return Error.GitError;
    }
    check(rc) catch |err| {
        if (state.progress) |p| p.finish();
        pushViaGitCli(alloc, repo_path, remote_url, refspec) catch return err;
    };
}

/// Push superdetermine HEAD to an actual git remote (https/ssh/file://) via libgit2's
/// smart protocol. Exports HEAD into the managed `.sdt/gitmirror` repo, then
/// pushes `refspec` (default `refs/heads/<branch>:refs/heads/<branch>`) to
/// `remote_url`. Auth: GIT_TOKEN/GITHUB_TOKEN as https userpass, else ssh agent.
pub fn pushRemote(store: *Store, remote_url: []const u8, branch_opt: ?[]const u8) !void {
    ensureInit();
    const alloc = store.alloc;

    const gr_branch = try store.headBranch();
    defer alloc.free(gr_branch);
    const branch = if (branch_opt) |b| b else gr_branch;

    const mirror_abs = try mirrorRepoPath(store);
    defer alloc.free(mirror_abs);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, mirror_abs.ptr));
    defer c.git_repository_free(repo);

    const url_z = try alloc.dupeSentinel(u8, remote_url, 0);
    defer alloc.free(url_z);
    var remote: ?*c.git_remote = null;
    try check(c.git_remote_create_anonymous(&remote, repo, url_z.ptr));
    defer c.git_remote_free(remote);

    resetCredCache();
    g_cred.token = envToken();

    // Fetch-first: pull the remote branch (if it exists) into the mirror so that
    // our new commit chains onto the remote tip and pushes fast-forward.
    const fetch_rs = try std.fmt.allocPrintSentinel(alloc, "refs/heads/{s}:refs/heads/{s}", .{ branch, branch }, 0);
    defer alloc.free(fetch_rs);
    {
        var fr_arr = [_][*c]u8{fetch_rs.ptr};
        var fr_strarr = c.git_strarray{ .strings = &fr_arr, .count = 1 };
        var fopts: c.git_fetch_options = undefined;
        try check(c.git_fetch_options_init(&fopts, c.GIT_FETCH_OPTIONS_VERSION));
        fopts.callbacks.credentials = credentialsCb;
        // Best-effort: ignore errors (e.g. remote branch does not exist yet).
        _ = c.git_remote_fetch(remote, &fr_strarr, &fopts, null);
    }

    // Export superdetermine HEAD onto the target branch in the mirror. If the fetch
    // above populated refs/heads/<branch>, exportTipOnto chains onto that tip.
    lfs_uploaded = 0;
    var session = lfsSessionFor(store, repo, remote_url);
    defer if (session) |*s| s.deinit();
    try exportTipOnto(store, mirror_abs, branch, if (session) |*s| s else null);
    if (session) |*s| lfs_uploaded = s.flushPending() catch 0;

    const rs = try std.fmt.allocPrintSentinel(alloc, "refs/heads/{s}:refs/heads/{s}", .{ branch, branch }, 0);
    defer alloc.free(rs);

    var opts: c.git_push_options = undefined;
    try check(c.git_push_options_init(&opts, c.GIT_PUSH_OPTIONS_VERSION));
    opts.callbacks.credentials = credentialsCb;
    // Auto-detect the thread count instead of compressing on one core, so the
    // remote is not left waiting through a single-threaded delta search.
    opts.pb_parallelism = 0;
    try pushWithFallback(alloc, mirror_abs, remote_url, rs, remote, &opts);
}

/// Push a COLOCATED git repo's branch directly to a remote. Used when a `.git`
/// already exists next to `.sdt`: dual-write commits live in that repo, so we
/// push it as-is (keeping local `.git` and the remote identical) instead of
/// synthesizing a divergent history in the mirror.
pub fn pushColocated(store: *Store, work_dir_path: []const u8, remote_url: []const u8, branch: []const u8, force: bool) !void {
    ensureInit();
    const alloc = store.alloc;

    const path_z = try alloc.dupeSentinel(u8, work_dir_path, 0);
    defer alloc.free(path_z);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, path_z.ptr));
    defer c.git_repository_free(repo);

    const url_z = try alloc.dupeSentinel(u8, remote_url, 0);
    defer alloc.free(url_z);
    var remote: ?*c.git_remote = null;
    try check(c.git_remote_create_anonymous(&remote, repo, url_z.ptr));
    defer c.git_remote_free(remote);

    resetCredCache();
    g_cred.token = envToken();

    lfs_uploaded = uploadLfsForBranch(store, repo, branch, remote_url) catch 0;

    const prefix = if (force) "+" else "";
    const rs = try std.fmt.allocPrintSentinel(alloc, "{s}refs/heads/{s}:refs/heads/{s}", .{ prefix, branch, branch }, 0);
    defer alloc.free(rs);

    var opts: c.git_push_options = undefined;
    try check(c.git_push_options_init(&opts, c.GIT_PUSH_OPTIONS_VERSION));
    opts.callbacks.credentials = credentialsCb;
    // Auto-detect the thread count instead of compressing on one core, so the
    // remote is not left waiting through a single-threaded delta search.
    opts.pb_parallelism = 0;
    try pushWithFallback(alloc, work_dir_path, remote_url, rs, remote, &opts);
}

test "push status callback preserves the remote rejection" {
    var state: PushState = .{};
    try std.testing.expectEqual(@as(c_int, 0), pushUpdateReferenceCb("refs/heads/main", null, &state));
    try std.testing.expect(!state.rejected);
    try std.testing.expectEqual(@as(c_int, c.GIT_EUSER), pushUpdateReferenceCb("refs/heads/main", "hook declined", &state));
    try std.testing.expect(state.rejected);
    try std.testing.expectEqualStrings("hook declined", lastError());
}

/// Pull from an actual git remote (https/ssh/file://) into superdetermine. Fetches
/// heads into the managed `.sdt/gitmirror` repo, points its HEAD at the current
/// branch, then imports that HEAD so the superdetermine ref updates.
pub fn pullRemote(store: *Store, remote_url: []const u8) !void {
    var f = try fetchRemote(store, remote_url, null, null);
    f.deinit(store.alloc);
}

/// What a fetch brought back: the imported tip and the remote branch it came
/// from. `branch` is heap-allocated.
pub const Fetched = struct {
    tip: Oid,
    branch: []u8,

    pub fn deinit(self: *Fetched, alloc: std.mem.Allocator) void {
        alloc.free(self.branch);
    }
};

/// Fetch every branch of `remote_url` into the managed `.sdt/gitmirror`, then
/// import one of them into `store`. `branch_opt` names the wanted remote branch;
/// with none, the sdt HEAD branch is preferred, then `main`/`master`, then the
/// only branch there is. `dest_branch` is the sdt ref that ends up at the
/// imported tip (null means the sdt HEAD branch), so a caller can land the
/// remote history beside its own instead of on top of it.
pub fn fetchRemote(
    store: *Store,
    remote_url: []const u8,
    branch_opt: ?[]const u8,
    dest_branch: ?[]const u8,
) !Fetched {
    var fetched = try fetchRemoteTip(store, remote_url, branch_opt);
    errdefer fetched.deinit(store.alloc);
    const head_branch = try store.headBranch();
    defer store.alloc.free(head_branch);
    try store.updateRef(dest_branch orelse head_branch, fetched.tip);
    return fetched;
}

pub fn fetchRemoteTip(
    store: *Store,
    remote_url: []const u8,
    branch_opt: ?[]const u8,
) !Fetched {
    ensureInit();
    const alloc = store.alloc;

    var name_buf: [96]u8 = undefined;
    var hash_buf: [Oid.len * 2]u8 = undefined;
    const mirror_name = try std.fmt.bufPrint(&name_buf, "apricot-fetch-git-{s}", .{Oid.ofBytes(remote_url).toHex(&hash_buf)});
    const mirror_abs = try namedMirrorRepoPath(store, mirror_name);
    defer alloc.free(mirror_abs);

    const head_branch = try store.headBranch();
    defer alloc.free(head_branch);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, mirror_abs.ptr));
    defer c.git_repository_free(repo);

    const url_z = try alloc.dupeSentinel(u8, remote_url, 0);
    defer alloc.free(url_z);
    var remote: ?*c.git_remote = null;
    try check(c.git_remote_create_anonymous(&remote, repo, url_z.ptr));
    defer c.git_remote_free(remote);

    const rs = try alloc.dupeSentinel(u8, "+refs/heads/*:refs/heads/*", 0);
    defer alloc.free(rs);
    var rs_arr = [_][*c]u8{rs.ptr};
    var strarr = c.git_strarray{ .strings = &rs_arr, .count = 1 };

    resetCredCache();
    g_cred.token = envToken();
    var opts: c.git_fetch_options = undefined;
    try check(c.git_fetch_options_init(&opts, c.GIT_FETCH_OPTIONS_VERSION));
    opts.callbacks.credentials = credentialsCb;
    opts.update_fetchhead = 0;

    try check(c.git_remote_connect(remote, c.GIT_DIRECTION_FETCH, &opts.callbacks, &opts.proxy_opts, &opts.custom_headers));
    {
        const advertised = (try pickFetchedBranch(store, remote, branch_opt, head_branch)) orelse return Error.GitError;
        errdefer alloc.free(advertised.name);
        var map = try Gitmap.load(store);
        defer map.deinit();
        if (map.lookupGr(&advertised.id)) |tip| {
            if (store.has(tip)) {
                lfs_unresolved = 0;
                return .{ .tip = tip, .branch = advertised.name };
            }
        }
        alloc.free(advertised.name);
    }

    try check(c.git_remote_fetch(remote, &strarr, &opts, null));

    const chosen = (try pickFetchedBranch(store, remote, branch_opt, head_branch)) orelse {
        return Error.GitError;
    };
    errdefer alloc.free(chosen.name);

    var map = try Gitmap.load(store);
    defer map.deinit();
    var batch: ImportBatch = .{};
    defer batch.deinit(alloc);
    const tip = try importReachable(store, repo, &map, &chosen.id, &.{}, null, &batch);
    try map.save(store);
    return .{ .tip = tip, .branch = chosen.name };
}

/// Which branch in the mirror the pull should land. Records a message naming
/// what the remote actually has when nothing matches, so the caller can say so.
fn pickFetchedBranch(
    store: *Store,
    remote: ?*c.git_remote,
    branch_opt: ?[]const u8,
    head_branch: []const u8,
) !?struct { name: []u8, id: c.git_oid } {
    const alloc = store.alloc;

    var heads: [*c][*c]const c.git_remote_head = null;
    var count: usize = 0;
    try check(c.git_remote_ls(&heads, &count, remote));

    const Head = struct { name: []const u8, id: c.git_oid };
    var local: std.ArrayList(Head) = .empty;
    defer local.deinit(alloc);
    if (count != 0) for (heads[0..count]) |head| {
        const name = std.mem.span(head.*.name);
        if (!std.mem.startsWith(u8, name, "refs/heads/")) continue;
        try local.append(alloc, .{ .name = name["refs/heads/".len..], .id = head.*.oid });
    };

    const explicit = branch_opt != null;
    var wanted: [3][]const u8 = undefined;
    var nw: usize = 0;
    if (branch_opt) |b| {
        wanted[nw] = b;
        nw += 1;
    } else {
        wanted[nw] = head_branch;
        nw += 1;
        wanted[nw] = "main";
        nw += 1;
        wanted[nw] = "master";
        nw += 1;
    }
    for (wanted[0..nw]) |cand| {
        for (local.items) |have| {
            if (std.mem.eql(u8, have.name, cand)) return .{ .name = try alloc.dupe(u8, cand), .id = have.id };
        }
    }
    if (!explicit and local.items.len == 1) return .{ .name = try alloc.dupe(u8, local.items[0].name), .id = local.items[0].id };

    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(alloc);
    if (explicit) {
        try msg.appendSlice(alloc, "the remote has no branch '");
        try msg.appendSlice(alloc, branch_opt.?);
        try msg.appendSlice(alloc, "'");
    } else {
        try msg.appendSlice(alloc, "cannot tell which remote branch to pull");
    }
    if (local.items.len == 0) {
        try msg.appendSlice(alloc, "; it has no branches at all");
    } else {
        try msg.appendSlice(alloc, "; it has: ");
        for (local.items, 0..) |b, i| {
            if (i != 0) try msg.appendSlice(alloc, ", ");
            try msg.appendSlice(alloc, b.name);
        }
    }
    recordError(msg.items);
    return null;
}

/// Push superdetermine HEAD. If `target` looks like a URL/remote (contains "://",
/// "git@", or scp-style "user@host:"), performs a real remote push; otherwise
/// exports HEAD into a local git repo path (backward-compatible behavior).
pub fn pushHead(store: *Store, target: []const u8) !void {
    if (looksRemote(target)) return pushRemote(store, target, null);
    try exportHead(store, target);
}

/// Pull into superdetermine. If `target` looks like a URL/remote, performs a real
/// remote fetch; otherwise imports HEAD from a local git repo path.
pub fn pullHead(store: *Store, target: []const u8) !void {
    if (looksRemote(target)) return pullRemote(store, target);
    _ = try importHead(store, target);
}

/// Where a colocated git branch stands relative to superdetermine's own history.
pub const ColocatedState = enum {
    /// git's tip is a commit sdt exported for a change this branch still holds.
    /// The ordinary grafting mirror is right here.
    in_step,
    /// Every commit on the git branch is one sdt exported, but its tip is a
    /// change this branch no longer holds. Something rewrote sdt history out
    /// from under it, and only rebuilding git's chain from sdt truth will make
    /// the two agree.
    rewritten,
    /// The git branch holds commits sdt never exported, listed in `at_risk`.
    /// Nothing may be rewritten there.
    foreign,
    /// No colocated repo, no branch, or nothing readable to compare.
    unavailable,
};

/// Classify the colocated branch so a rewrite knows whether it may rebuild the
/// git chain, must graft, or must stop.
///
/// Errs toward `foreign`: anything unreadable counts as history worth keeping.
pub fn colocatedState(store: *Store, work_dir_path: []const u8, git_branch: ?[]const u8) ColocatedState {
    ensureInit();
    at_risk = .{};
    const alloc = store.alloc;

    const path_z = alloc.dupeSentinel(u8, work_dir_path, 0) catch return .foreign;
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) return .unavailable;
    defer c.git_repository_free(repo);

    const branch = store.headBranch() catch return .unavailable;
    defer alloc.free(branch);
    if (!store.refExists(branch)) return .unavailable;
    const sdt_tip = store.readRef(branch) catch return .unavailable;

    const target = resolveTargetBranch(store, repo, git_branch, branch) catch return .foreign;
    defer alloc.free(target);

    const bn = @min(target.len, at_risk.branch_buf.len);
    @memcpy(at_risk.branch_buf[0..bn], target[0..bn]);
    at_risk.branch_len = bn;

    var ref_buf: [512]u8 = undefined;
    const ref_name = std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{target}, 0) catch return .foreign;

    var tip: c.git_oid = undefined;
    // Nothing there yet: an ordinary export creates it.
    if (c.git_reference_name_to_id(&tip, repo, ref_name.ptr) != 0) return .in_step;

    var map = Gitmap.load(store) catch return .foreign;
    defer map.deinit();

    var walk: ?*c.git_revwalk = null;
    if (c.git_revwalk_new(&walk, repo) != 0) return .foreign;
    defer c.git_revwalk_free(walk);
    _ = c.git_revwalk_sorting(walk, c.GIT_SORT_TOPOLOGICAL);
    if (c.git_revwalk_push(walk, &tip) != 0) return .foreign;

    var woid: c.git_oid = undefined;
    var seen: usize = 0;
    while (c.git_revwalk_next(&woid, walk) == 0) {
        seen += 1;
        // A history this long is not one to move on an inference.
        if (seen > 100_000) return .foreign;

        if (map.lookupGr(&woid) != null) continue;

        at_risk.total += 1;
        const i = at_risk.shown;
        if (i >= at_risk.ids.len) continue;
        at_risk.ids[i] = gitOidHex(&woid);
        var commit: ?*c.git_commit = null;
        if (c.git_commit_lookup(&commit, repo, &woid) == 0) {
            defer c.git_commit_free(commit);
            const sm = c.git_commit_summary(commit);
            if (sm != null) {
                const text = std.mem.span(sm);
                const n = @min(text.len, at_risk.subject_bufs[i].len);
                @memcpy(at_risk.subject_bufs[i][0..n], text[0..n]);
                at_risk.subject_lens[i] = n;
            }
        }
        at_risk.shown += 1;
    }
    if (at_risk.total != 0) return .foreign;

    // Every commit there is ours. The question left is whether the change git
    // is standing on is still on this branch.
    const stands_on = map.lookupGr(&tip) orelse return .foreign;

    var cur = sdt_tip;
    var walked: usize = 0;
    while (walked < 100_000) : (walked += 1) {
        if (cur.eql(stands_on)) return .in_step;
        const change = store.readChange(cur) catch return .rewritten;
        defer object.freeChange(alloc, change);
        if (change.parents.len == 0) break;
        cur = change.parents[0];
    }
    return .rewritten;
}

/// Mirror superdetermine HEAD into a colocated git repo at `work_dir_path`, so `git log`
/// there reflects superdetermine's current change ("sdt and git coexist live").
pub fn syncColocated(store: *Store, work_dir_path: []const u8) !void {
    try syncColocatedTo(store, work_dir_path, null);
}

/// As `syncColocated`, but onto an explicit git branch. The sdt branch and the
/// git branch need not share a name: `init.defaultBranch = main` with a git repo
/// on `master` is the common case, and the sdt history lands on `master` there.
pub fn syncColocatedTo(store: *Store, work_dir_path: []const u8, git_branch: ?[]const u8) !void {
    try syncColocatedForced(store, work_dir_path, git_branch, false);
}

/// Mirror a rewritten sdt history onto the colocated branch, reusing the commits
/// the rewrite did not touch. See `exportHeadRewritten`.
pub fn syncColocatedRewrite(store: *Store, work_dir_path: []const u8, git_branch: ?[]const u8) !void {
    const target = try exportHeadModeTarget(store, work_dir_path, git_branch, .rewrite);
    defer store.alloc.free(target);
    rememberPair(store, target);
    resetIndexToHead(store, work_dir_path) catch {};
}

pub fn syncColocatedForced(store: *Store, work_dir_path: []const u8, git_branch: ?[]const u8, force: bool) !void {
    const target = try exportHeadModeTarget(store, work_dir_path, git_branch, if (force) .rebuild else .graft);
    defer store.alloc.free(target);
    rememberPair(store, target);
    // gr wrote the commit straight to the branch ref, which leaves git's index
    // stale relative to the new HEAD (so `git status`/`git diff` show garbage).
    // Reset the index (MIXED: HEAD + index, working tree untouched) so git stays
    // consistent and `git status` shows exactly what changed since the sdt save.
    resetIndexToHead(store, work_dir_path) catch {};
}

/// What a git revision string meant to superdetermine. `missing` covers both
/// "no colocated git repo" and "git does not know that revision"; `unmapped`
/// means git resolved it but sdt has never imported that commit.
pub const RefLookup = union(enum) {
    missing,
    unmapped: [40]u8,
    mapped: Oid,
};

fn resolveCommitOid(alloc: std.mem.Allocator, work_dir_path: []const u8, spec: []const u8) !?c.git_oid {
    ensureInit();
    const path_z = try alloc.dupeSentinel(u8, work_dir_path, 0);
    defer alloc.free(path_z);
    const spec_z = try alloc.dupeSentinel(u8, spec, 0);
    defer alloc.free(spec_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) return null;
    defer c.git_repository_free(repo);

    var obj: ?*c.git_object = null;
    if (c.git_revparse_single(&obj, repo, spec_z.ptr) != 0) return null;
    defer c.git_object_free(obj);

    var commit: ?*c.git_object = null;
    if (c.git_object_peel(&commit, obj, c.GIT_OBJECT_COMMIT) != 0) return null;
    defer c.git_object_free(commit);
    return c.git_object_id(commit).*;
}

pub fn resolveCommitHex(alloc: std.mem.Allocator, work_dir_path: []const u8, spec: []const u8) !?[40]u8 {
    const id = (try resolveCommitOid(alloc, work_dir_path, spec)) orelse return null;
    return gitOidHex(&id);
}

/// Resolve a git revision (`origin/master`, `HEAD~3`, a git sha) in the repo at
/// `work_dir_path` and translate it into the sdt change it was imported as.
pub fn lookupGitRef(store: *Store, work_dir_path: []const u8, spec: []const u8) RefLookup {
    const git_oid = (resolveCommitOid(store.alloc, work_dir_path, spec) catch null) orelse return .missing;
    var map = Gitmap.load(store) catch return .{ .unmapped = gitOidHex(&git_oid) };
    defer map.deinit();
    if (map.lookupGr(&git_oid)) |gr| return .{ .mapped = gr };
    return .{ .unmapped = gitOidHex(&git_oid) };
}

/// Hex id of `branch`'s tip in the git repo at `work_dir_path`, or null when the
/// repo or the branch is absent.
pub fn branchTipHex(store: *Store, work_dir_path: []const u8, branch: []const u8) ?[40]u8 {
    ensureInit();
    const alloc = store.alloc;
    const path_z = alloc.dupeSentinel(u8, work_dir_path, 0) catch return null;
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) return null;
    defer c.git_repository_free(repo);

    var ref_buf: [512]u8 = undefined;
    const ref_name = std.mem.printSentinel(&ref_buf, "refs/heads/{s}", .{branch}, 0) catch return null;
    var tip: c.git_oid = undefined;
    if (c.git_reference_name_to_id(&tip, repo, ref_name.ptr) != 0) return null;
    return gitOidHex(&tip);
}

fn resetIndexToHead(store: *Store, work_dir_path: []const u8) !void {
    ensureInit();
    const alloc = store.alloc;
    const path_z = try alloc.dupeSentinel(u8, work_dir_path, 0);
    defer alloc.free(path_z);

    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) return;
    defer c.git_repository_free(repo);

    var head: ?*c.git_object = null;
    if (c.git_revparse_single(&head, repo, "HEAD") != 0) return;
    defer c.git_object_free(head);

    _ = c.git_reset(repo, head, c.GIT_RESET_MIXED, null);
}

pub fn colocatedSyncOn(store: *Store, work_dir: std.Io.Dir) bool {
    work_dir.access(store.io, ".git", .{}) catch return false;
    const v = (config.get(store, store.alloc, "sync.git") catch return false) orelse return false;
    defer store.alloc.free(v);
    return std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1") or
        std.mem.eql(u8, v, "yes") or std.mem.eql(u8, v, "on");
}

fn headBranchName(repo: ?*c.git_repository, buf: []u8) ?[]const u8 {
    var ref: ?*c.git_reference = null;
    if (c.git_reference_lookup(&ref, repo, "HEAD") != 0) return null;
    defer c.git_reference_free(ref);
    if (c.git_reference_type(ref) != c.GIT_REFERENCE_SYMBOLIC) return null;
    const target = c.git_reference_symbolic_target(ref);
    if (target == null) return null;
    const full = std.mem.span(target);
    const prefix = "refs/heads/";
    if (!std.mem.startsWith(u8, full, prefix)) return null;
    const name = full[prefix.len..];
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

pub fn colocatedHead(store: *Store, work_dir_path: []const u8, buf: []u8) ?[]const u8 {
    ensureInit();
    const path_z = store.alloc.dupeSentinel(u8, work_dir_path, 0) catch return null;
    defer store.alloc.free(path_z);
    var repo: ?*c.git_repository = null;
    if (c.git_repository_open(&repo, path_z.ptr) != 0) return null;
    defer c.git_repository_free(repo);
    return headBranchName(repo, buf);
}

pub const Absorbed = struct {
    commits: usize = 0,
    branches: usize = 0,
    diverged: usize = 0,
    stashes: usize = 0,
    followed: bool = false,
    branch_buf: [256]u8 = undefined,
    branch_len: usize = 0,
    head_buf: [256]u8 = undefined,
    head_len: usize = 0,

    pub fn branch(self: *const Absorbed) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }

    pub fn head(self: *const Absorbed) []const u8 {
        return self.head_buf[0..self.head_len];
    }

    pub fn any(self: *const Absorbed) bool {
        return self.commits != 0 or self.branches != 0 or self.followed or self.stashes != 0;
    }

    fn fromFacade(r: facade.Absorbed, commits: usize) Absorbed {
        var out = Absorbed{
            .commits = commits,
            .branches = r.branches,
            .diverged = r.diverged,
            .stashes = r.stashes,
            .followed = r.followed,
        };
        out.branch_len = copyName(&out.branch_buf, r.branch());
        out.head_len = copyName(&out.head_buf, r.head());
        return out;
    }
};

fn copyName(buf: []u8, name: []const u8) usize {
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return n;
}

fn nowSeconds(store: *Store) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.real, store.io).nanoseconds, 1_000_000_000));
}

fn parseGitOid(hex: []const u8) ?c.git_oid {
    var o: c.git_oid = undefined;
    if (hex.len == 0 or c.git_oid_fromstrn(&o, hex.ptr, hex.len) != 0) return null;
    return o;
}

pub const FacadeAdapter = struct {
    store: *Store,
    path: []const u8,
    commits: usize = 0,
    batch: ImportBatch = .{},
    arena: std.heap.ArenaAllocator,
    refs: std.ArrayList(contract.NativeRef) = .empty,
    root: [1]contract.NativeRoot = .{.{ .role = "repository", .id = .{ .scheme = "superdetermine", .bytes = "store" } }},

    const capabilities = [_]contract.Capability{
        .{ .name = "foreign-operation-import", .support = .required },
        .{ .name = "commit-dag", .support = .required },
    };
    const kinds = [_][]const u8{"superdetermine-change"};

    pub fn init(store: *Store, path: []const u8) FacadeAdapter {
        return .{ .store = store, .path = path, .arena = std.heap.ArenaAllocator.init(store.alloc) };
    }

    pub fn deinit(self: *FacadeAdapter) void {
        self.batch.deinit(self.store.alloc);
        self.arena.deinit();
    }

    pub fn adapter(self: *FacadeAdapter) contract.Adapter {
        return .{ .context = self, .vtable = &vtable };
    }

    fn cast(context: *anyopaque) *FacadeAdapter {
        return @ptrCast(@alignCast(context));
    }

    fn openRepo(self: *FacadeAdapter) !?*c.git_repository {
        ensureInit();
        const path_z = try self.store.alloc.dupeSentinel(u8, self.path, 0);
        defer self.store.alloc.free(path_z);
        var repo: ?*c.git_repository = null;
        try check(c.git_repository_open(&repo, path_z.ptr));
        return repo;
    }

    fn snapshot(context: *anyopaque) !contract.Snapshot {
        const self = cast(context);
        _ = self.arena.reset(.retain_capacity);
        self.refs = .empty;
        const a = self.arena.allocator();
        const store = self.store;

        var map = try Gitmap.load(store);
        defer map.deinit();

        const names = try branches.list(store, store.alloc);
        defer {
            for (names) |n| store.alloc.free(n);
            store.alloc.free(names);
        }
        for (names) |n| {
            const tip = store.readRef(n) catch continue;
            var hex: [Oid.len * 2]u8 = undefined;
            const name = try a.dupe(u8, n);
            try self.refs.append(a, .{
                .namespace = facade.RefNamespace.heads,
                .name = name,
                .target = .{ .scheme = "superdetermine-change", .bytes = try a.dupe(u8, tip.toHex(&hex)) },
                .mutable = true,
            });
            if (map.lookupGit(tip)) |g| {
                const ghex = gitOidHex(&g);
                try self.refs.append(a, .{
                    .namespace = facade.RefNamespace.mirror,
                    .name = name,
                    .target = .{ .scheme = facade.git_commit_scheme, .bytes = try a.dupe(u8, &ghex) },
                    .mutable = true,
                });
            }
        }
        if (store.headBranch()) |head| {
            defer store.alloc.free(head);
            try self.refs.append(a, .{
                .namespace = facade.RefNamespace.head,
                .name = facade.head_ref_name,
                .target = .{ .scheme = facade.native_branch_scheme, .bytes = try a.dupe(u8, head) },
                .mutable = true,
            });
        } else |_| {}

        return .{
            .vcs = "superdetermine",
            .format_version = "colocated-git-v1",
            .roots = &self.root,
            .refs = self.refs.items,
            .capabilities = &capabilities,
            .closure = .{ .tier = .semantic_lossless, .authoritative_kinds = &kinds, .exclusions = &.{} },
        };
    }

    fn enumerate(_: *anyopaque, _: []const contract.NativeRoot, _: contract.ObjectSink) !void {
        return error.Unsupported;
    }

    fn restore(_: *anyopaque, _: contract.Snapshot, _: contract.ObjectSource) !contract.RestoreReport {
        return error.Unsupported;
    }

    fn project(_: *anyopaque, _: contract.Snapshot, _: contract.ProjectionSink) !void {
        return error.Unsupported;
    }

    fn inspectForeign(context: *anyopaque, op: contract.ForeignOperation) !contract.ForeignInspection {
        const self = cast(context);
        if (std.mem.eql(u8, op.kind, facade.OperationKind.branch_advance)) {
            if (op.base_projection.len == 0) return .{ .importable = .{ .strategy = facade.Strategy.import, .affected_refs = &.{} } };
            const base = parseGitOid(op.base_projection) orelse return .{ .refused = .{ .reason = facade.Reason.unsupported } };
            const observed = parseGitOid(op.observed_projection) orelse return .{ .refused = .{ .reason = facade.Reason.unsupported } };
            if (c.git_oid_equal(&base, &observed) != 0) return .{ .importable = .{ .strategy = facade.Strategy.in_step, .affected_refs = &.{} } };
            const repo = try self.openRepo();
            defer c.git_repository_free(repo);
            if (c.git_graph_descendant_of(repo, &observed, &base) == 1) return .{ .importable = .{ .strategy = facade.Strategy.fast_forward, .affected_refs = &.{} } };
            if (c.git_graph_descendant_of(repo, &base, &observed) == 1) return .{ .refused = .{ .reason = facade.Reason.native_ahead } };
            return .{ .requires_resolution = .{ .reason = facade.Reason.diverged, .affected_refs = &.{} } };
        }
        if (std.mem.eql(u8, op.kind, facade.OperationKind.head_move)) {
            return .{ .importable = .{ .strategy = facade.Strategy.follow, .affected_refs = &.{} } };
        }
        if (std.mem.eql(u8, op.kind, facade.OperationKind.stash)) {
            var map = try Gitmap.load(self.store);
            defer map.deinit();
            if (op.observed_projection.len == 40) {
                if (parseGitOid(op.observed_projection)) |git_oid| {
                    if (map.lookupGr(&git_oid) != null) return .{ .refused = .{ .reason = facade.Reason.known } };
                }
            }
            return .{ .importable = .{ .strategy = facade.Strategy.objects, .affected_refs = &.{} } };
        }
        return .{ .refused = .{ .reason = facade.Reason.unsupported } };
    }

    fn hiddenTips(self: *FacadeAdapter, map: *Gitmap) !std.ArrayList(c.git_oid) {
        const store = self.store;
        var hide: std.ArrayList(c.git_oid) = .empty;
        errdefer hide.deinit(store.alloc);
        const names = try branches.list(store, store.alloc);
        defer {
            for (names) |n| store.alloc.free(n);
            store.alloc.free(names);
        }
        for (names) |n| {
            const t = store.readRef(n) catch continue;
            if (map.lookupGit(t)) |g| try hide.append(store.alloc, g);
        }
        return hide;
    }

    fn importForeign(context: *anyopaque, op: contract.ForeignOperation, source: contract.ObjectSource) !contract.ForeignOutcome {
        _ = source;
        const self = cast(context);
        const store = self.store;
        if (!std.mem.eql(u8, op.kind, facade.OperationKind.head_move)) try self.batch.checkTime(store.io);
        switch (try inspectForeign(context, op)) {
            .importable => {},
            .requires_resolution => |r| return .{ .requires_resolution = .{ .reason = r.reason } },
            .refused => |r| return .{ .refused = .{ .reason = r.reason } },
        }
        if (std.mem.eql(u8, op.kind, facade.OperationKind.head_move)) {
            try store.setHeadBranch(op.observed_projection);
            return .{ .imported = .{ .roots = &self.root, .tier = .semantic_lossless } };
        }
        const tip = parseGitOid(op.observed_projection) orelse return .{ .refused = .{ .reason = facade.Reason.unsupported } };
        const repo = try self.openRepo();
        defer c.git_repository_free(repo);
        var map = try Gitmap.load(store);
        defer map.deinit();
        var hide = try self.hiddenTips(&map);
        defer hide.deinit(store.alloc);

        if (std.mem.eql(u8, op.kind, facade.OperationKind.stash)) {
            _ = try importReachable(store, repo, &map, &tip, hide.items, null, &self.batch);
            try map.save(store);
            return .{ .imported = .{ .roots = &self.root, .tier = .semantic_lossless } };
        }

        const native = facade.evidenceField(op.evidence, "native") orelse return .{ .refused = .{ .reason = facade.Reason.unsupported } };
        var imported: usize = 0;
        const known = if (op.observed_projection.len == 40) map.lookupGr(&tip) else null;
        const new = if (known != null and store.has(known.?))
            known.?
        else
            try importReachable(store, repo, &map, &tip, hide.items, &imported, &self.batch);
        if (new.isZero()) return .{ .refused = .{ .reason = facade.Reason.unsupported } };
        const prev = store.readRef(native) catch Oid.zero();
        if (imported != 0 or known == null or !known.?.eql(new)) try map.save(store);
        try store.updateRef(native, new);
        oplog.record(store, .{
            .kind = .import,
            .branch = native,
            .prev = prev,
            .new = new,
            .timestamp = nowSeconds(store),
        }) catch {};
        self.commits += imported;
        return .{ .imported = .{ .roots = &self.root, .tier = .semantic_lossless } };
    }

    const vtable = contract.Adapter.VTable{
        .snapshot = snapshot,
        .enumerate = enumerate,
        .restore = restore,
        .project = project,
        .inspectForeign = inspectForeign,
        .importForeign = importForeign,
    };
};

fn facadeFor(store: *Store, work_dir: std.Io.Dir, fa: *FacadeAdapter) facade.Facade {
    return .{
        .allocator = store.alloc,
        .io = store.io,
        .work_dir = work_dir,
        .state_dir = store.root,
        .adapter = fa.adapter(),
    };
}

pub fn facadeFingerprint(store: *Store, work_dir: std.Io.Dir) ?Oid {
    const print = facade.fingerprint(store.alloc, store.io, work_dir) orelse return null;
    return .{ .bytes = print };
}

pub fn absorbColocated(store: *Store, work_dir_path: []const u8, prev_head: ?[]const u8) !Absorbed {
    var work = try std.Io.Dir.openDirAbsolute(store.io, work_dir_path, .{ .iterate = true });
    defer work.close(store.io);
    var fa = FacadeAdapter.init(store, work_dir_path);
    defer fa.deinit();
    const r = try facadeFor(store, work, &fa).absorb(prev_head);
    return Absorbed.fromFacade(r, fa.commits);
}

pub fn absorbIfChanged(store: *Store, work_dir: std.Io.Dir, work_dir_path: []const u8) !?Absorbed {
    return absorbWithin(store, work_dir, work_dir_path, null);
}

pub fn absorbWithin(store: *Store, work_dir: std.Io.Dir, work_dir_path: []const u8, deadline: ?std.Io.Timestamp) !?Absorbed {
    var fa = FacadeAdapter.init(store, work_dir_path);
    defer fa.deinit();
    fa.batch.deadline = deadline;
    const r = (try facadeFor(store, work_dir, &fa).absorbIfChanged()) orelse return null;
    return Absorbed.fromFacade(r, fa.commits);
}

fn rememberPair(store: *Store, git_branch: []const u8) void {
    const head = store.headBranch() catch return;
    defer store.alloc.free(head);
    var fa = FacadeAdapter.init(store, "");
    defer fa.deinit();
    facadeFor(store, store.root, &fa).recordPair(head, git_branch);
}

pub fn pointColocatedHead(store: *Store, work_dir_path: []const u8, branch: []const u8) !void {
    var work = std.Io.Dir.openDirAbsolute(store.io, work_dir_path, .{ .iterate = true }) catch return;
    defer work.close(store.io);
    var fa = FacadeAdapter.init(store, work_dir_path);
    defer fa.deinit();
    const f = facadeFor(store, work, &fa);
    const pointed = f.pointHead(branch) catch false;
    if (!pointed) {
        if (!store.refExists(branch)) return;
        const target = f.pairedGitBranch(branch) orelse try store.alloc.dupe(u8, branch);
        defer store.alloc.free(target);
        return syncColocatedTo(store, work_dir_path, target);
    }
    resetIndexToHead(store, work_dir_path) catch {};
}

// --- tests ---

const testing = std.testing;

test "gitmap keeps legacy aliases and their canonical git id on disk" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const first_hex = repeat("01", 20);
    const second_hex = repeat("02", 20);
    const change_hex = repeat("04", 32);
    const first = parseGitOid(first_hex).?;
    const second = parseGitOid(second_hex).?;
    const change = try Oid.fromHex(change_hex);
    try store.writeFileAtomic("gitmap", first_hex ++ " " ++ change_hex ++ "\n" ++ second_hex ++ " " ++ change_hex ++ "\n");
    var map = try Gitmap.load(&store);
    defer map.deinit();
    try testing.expect(map.lookupGr(&first).?.eql(change));
    try testing.expect(map.lookupGr(&second).?.eql(change));
    const canonical = map.lookupGit(change).?;
    try testing.expect(c.git_oid_equal(&second, &canonical) != 0);

    try map.insert(first, change, true);
    try map.save(&store);
    const saved = try store.root.readFileAlloc(io, "gitmap", alloc, .unlimited);
    defer alloc.free(saved);
    try testing.expectEqualStrings(second_hex ++ " " ++ change_hex ++ "\n" ++ first_hex ++ " " ++ change_hex ++ "\n", saved);
    var reopened = try Gitmap.load(&store);
    defer reopened.deinit();
    const preferred = reopened.lookupGit(change).?;
    try testing.expect(c.git_oid_equal(&first, &preferred) != 0);
}

test "importHead from a libgit2-created repo" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create git repo in a subdir of the tmp dir.
    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs.ptr, 0));
    defer c.git_repository_free(repo);

    // Write a file into the workdir.
    try tmp.dir.writeFile(io, .{ .sub_path = "gitrepo/hello.txt", .data = "hello from git\n" });
    try tmp.dir.createDirPath(io, "gitrepo/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "gitrepo/sub/nested.txt", .data = "nested content\n" });

    var index: ?*c.git_index = null;
    try check(c.git_repository_index(&index, repo));
    defer c.git_index_free(index);
    try check(c.git_index_add_bypath(index, "hello.txt"));
    try check(c.git_index_add_bypath(index, "sub/nested.txt"));
    try check(c.git_index_write(index));

    var tree_oid: c.git_oid = undefined;
    try check(c.git_index_write_tree(&tree_oid, index));
    var gtree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&gtree, repo, &tree_oid));
    defer c.git_tree_free(gtree);

    var sig: ?*c.git_signature = null;
    try check(c.git_signature_now(&sig, "Nico", "nico@example.com"));
    defer c.git_signature_free(sig);

    var commit_oid: c.git_oid = undefined;
    try check(c.git_commit_create(
        &commit_oid,
        repo,
        "HEAD",
        sig,
        sig,
        null,
        "initial commit\n",
        gtree,
        0,
        null,
    ));

    // Now set up a superdetermine store in a different subdir and import.
    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const change_oid = try importHead(&store, abs);
    try testing.expect(!change_oid.isZero());

    const branch = try store.headBranch();
    defer alloc.free(branch);
    try testing.expect(store.refExists(branch));

    const change = try store.readChange(change_oid);
    defer object.freeChange(alloc, change);
    try testing.expectEqualStrings("Nico <nico@example.com>", change.author);

    const rtree = try store.readTree(change.tree);
    defer object.freeTree(alloc, rtree);
    try testing.expectEqual(@as(usize, 2), rtree.entries.len);

    var found_hello = false;
    var found_nested = false;
    for (rtree.entries) |e| {
        if (std.mem.eql(u8, e.path, "hello.txt")) found_hello = true;
        if (std.mem.eql(u8, e.path, "sub/nested.txt")) found_nested = true;
    }
    try testing.expect(found_hello);
    try testing.expect(found_nested);
}

test "Git import and export preserve a submodule commit absent from the parent repository" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const source = try initGitOnMain(io, alloc, &tmp.dir, "source");
    defer alloc.free(source.abs);
    defer c.git_repository_free(source.repo);

    const hex = "0123456789abcdef0123456789abcdef01234567";
    const target = parseGitOid(hex).?;
    var builder: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&builder, source.repo, null));
    defer c.git_treebuilder_free(builder);
    try check(c.git_treebuilder_insert(null, builder, "dependency", &target, c.GIT_FILEMODE_COMMIT));
    var git_blob: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&git_blob, source.repo, hex.ptr, hex.len));
    try check(c.git_treebuilder_insert(null, builder, "reference.txt", &git_blob, c.GIT_FILEMODE_BLOB));
    var source_tree_id: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&source_tree_id, builder));

    var source_tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&source_tree, source.repo, &source_tree_id));
    defer c.git_tree_free(source_tree);
    var parent: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&parent, source.repo, &source.tip));
    defer c.git_commit_free(parent);
    var parents = [_]?*const c.git_commit{parent};
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, "Auth", "auth@example.com", 1_600_000_001, 0));
    defer c.git_signature_free(sig);
    var source_head: c.git_oid = undefined;
    try check(c.git_commit_create(&source_head, source.repo, "HEAD", sig, sig, null, "record dependency\n", source_tree, parents.len, &parents));

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    const imported = try store.readChange(try importHead(&store, source.abs));
    defer object.freeChange(alloc, imported);
    const tree = try store.readTree(imported.tree);
    defer object.freeTree(alloc, tree);
    try testing.expectEqual(@as(usize, 2), tree.entries.len);
    try testing.expectEqualStrings("dependency", tree.entries[0].path);
    try testing.expectEqual(object.Mode.gitlink, tree.entries[0].mode);
    const content = try store.readFileContent(tree.entries[0].blob);
    defer alloc.free(content);
    try testing.expectEqualStrings(hex, content);

    try tmp.dir.createDirPath(io, "export");
    const export_path = try tmp.dir.realPathFileAlloc(io, "export", alloc);
    defer alloc.free(export_path);
    try exportHead(&store, export_path);
    var exported: ?*c.git_repository = null;
    try check(c.git_repository_open(&exported, export_path.ptr));
    defer c.git_repository_free(exported);
    var exported_tree: ?*c.git_object = null;
    try check(c.git_revparse_single(&exported_tree, exported, "HEAD^{tree}"));
    defer c.git_object_free(exported_tree);
    try testing.expect(c.git_oid_equal(c.git_object_id(exported_tree), &source_tree_id) != 0);
}

test "exportHead reproduces files, author and message in a git repo" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Build a superdetermine store directly.
    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const root_blob = try store.writeFileContent("root content\n");
    const nested_blob = try store.writeFileContent("nested content\n");
    const entries = [_]object.TreeEntry{
        .{ .mode = .regular, .path = "root.txt", .blob = root_blob },
        .{ .mode = .regular, .path = "dir/nested.txt", .blob = nested_blob },
    };
    var sorted = entries;
    std.mem.sort(object.TreeEntry, &sorted, {}, object.Tree.lessThan);
    const tree_oid = try store.writeTree(.{ .entries = &sorted });

    const change = object.Change{
        .tree = tree_oid,
        .parents = &[_]Oid{},
        .change_id = @as([16]u8, @splat(3)),
        .timestamp = 1_700_000_000,
        .tz_offset_min = -480,
        .author = "Jamil <jamil@example.com>",
        .message = "export test commit\n",
    };
    const change_oid = try store.writeChange(change);
    const branch = try store.headBranch();
    defer alloc.free(branch);
    try store.updateRef(branch, change_oid);

    // Export into a fresh git repo dir.
    try tmp.dir.createDirPath(io, "gitout");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitout", alloc);
    defer alloc.free(abs);
    try exportHead(&store, abs);

    // Reopen with libgit2 and verify.
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, abs.ptr));
    defer c.git_repository_free(repo);

    var head_ref: ?*c.git_reference = null;
    try check(c.git_repository_head(&head_ref, repo));
    defer c.git_reference_free(head_ref);

    var commit_obj: ?*c.git_object = null;
    try check(c.git_reference_peel(&commit_obj, head_ref, c.GIT_OBJECT_COMMIT));
    defer c.git_object_free(commit_obj);
    const commit: ?*c.git_commit = @ptrCast(commit_obj);

    const sig = c.git_commit_author(commit);
    try testing.expectEqualStrings("Jamil", std.mem.span(sig.*.name));
    try testing.expectEqualStrings("jamil@example.com", std.mem.span(sig.*.email));
    try testing.expectEqual(@as(i64, 1_700_000_000), @as(i64, @intCast(sig.*.when.time)));
    try testing.expectEqualStrings("export test commit\n", std.mem.span(c.git_commit_message(commit)));

    var gtree: ?*c.git_tree = null;
    try check(c.git_commit_tree(&gtree, commit));
    defer c.git_tree_free(gtree);

    // root.txt content
    var root_entry: ?*c.git_tree_entry = null;
    try check(c.git_tree_entry_bypath(&root_entry, gtree, "root.txt"));
    defer c.git_tree_entry_free(root_entry);
    var root_blob_obj: ?*c.git_blob = null;
    try check(c.git_blob_lookup(&root_blob_obj, repo, c.git_tree_entry_id(root_entry)));
    defer c.git_blob_free(root_blob_obj);
    const rsize: usize = @intCast(c.git_blob_rawsize(root_blob_obj));
    const rraw = @as([*]const u8, @ptrCast(c.git_blob_rawcontent(root_blob_obj)))[0..rsize];
    try testing.expectEqualStrings("root content\n", rraw);

    // dir/nested.txt content (verifies nested tree building)
    var nested_entry: ?*c.git_tree_entry = null;
    try check(c.git_tree_entry_bypath(&nested_entry, gtree, "dir/nested.txt"));
    defer c.git_tree_entry_free(nested_entry);
    var nested_blob_obj: ?*c.git_blob = null;
    try check(c.git_blob_lookup(&nested_blob_obj, repo, c.git_tree_entry_id(nested_entry)));
    defer c.git_blob_free(nested_blob_obj);
    const nsize: usize = @intCast(c.git_blob_rawsize(nested_blob_obj));
    const nraw = @as([*]const u8, @ptrCast(c.git_blob_rawcontent(nested_blob_obj)))[0..nsize];
    try testing.expectEqualStrings("nested content\n", nraw);
}

test "exportHead leaves a sealed entry out of the git tree entirely" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const code_blob = try store.writeFileContent("fn main() void {}\n");
    const env_blob = try store.writeFileContent("API_KEY=gr1:AAAA\n");
    const entries = [_]object.TreeEntry{
        .{ .mode = .sealed, .path = ".env", .blob = env_blob },
        .{ .mode = .regular, .path = "main.zig", .blob = code_blob },
    };
    const tree_oid = try store.writeTree(.{ .entries = &entries });
    const change = object.Change{
        .tree = tree_oid,
        .parents = &[_]Oid{},
        .change_id = @as([16]u8, @splat(4)),
        .timestamp = 1_700_000_000,
        .tz_offset_min = 0,
        .author = "Nico <nico@example.com>",
        .message = "sealed export\n",
    };
    const change_oid = try store.writeChange(change);
    const branch = try store.headBranch();
    defer alloc.free(branch);
    try store.updateRef(branch, change_oid);

    try tmp.dir.createDirPath(io, "gitout");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitout", alloc);
    defer alloc.free(abs);
    try exportHead(&store, abs);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, abs.ptr));
    defer c.git_repository_free(repo);
    var head_ref: ?*c.git_reference = null;
    try check(c.git_repository_head(&head_ref, repo));
    defer c.git_reference_free(head_ref);
    var commit_obj: ?*c.git_object = null;
    try check(c.git_reference_peel(&commit_obj, head_ref, c.GIT_OBJECT_COMMIT));
    defer c.git_object_free(commit_obj);
    const commit: ?*c.git_commit = @ptrCast(commit_obj);
    var gtree: ?*c.git_tree = null;
    try check(c.git_commit_tree(&gtree, commit));
    defer c.git_tree_free(gtree);

    try testing.expectEqual(@as(usize, 1), @as(usize, @intCast(c.git_tree_entrycount(gtree))));
    var code_entry: ?*c.git_tree_entry = null;
    try check(c.git_tree_entry_bypath(&code_entry, gtree, "main.zig"));
    defer c.git_tree_entry_free(code_entry);
    var env_entry: ?*c.git_tree_entry = null;
    try testing.expect(c.git_tree_entry_bypath(&env_entry, gtree, ".env") != 0);
}

fn buildStoreWithChange(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Store {
    var store = try Store.init(io, alloc, dir);
    errdefer store.deinit();
    const root_blob = try store.writeFileContent("remote root\n");
    const nested_blob = try store.writeFileContent("remote nested\n");
    const entries = [_]object.TreeEntry{
        .{ .mode = .regular, .path = "root.txt", .blob = root_blob },
        .{ .mode = .regular, .path = "dir/nested.txt", .blob = nested_blob },
    };
    var sorted = entries;
    std.mem.sort(object.TreeEntry, &sorted, {}, object.Tree.lessThan);
    const tree_oid = try store.writeTree(.{ .entries = &sorted });
    const change = object.Change{
        .tree = tree_oid,
        .parents = &[_]Oid{},
        .change_id = @as([16]u8, @splat(7)),
        .timestamp = 1_700_000_000,
        .tz_offset_min = 0,
        .author = "Remote <remote@example.com>",
        .message = "remote push test\n",
    };
    const change_oid = try store.writeChange(change);
    const branch = try store.headBranch();
    defer alloc.free(branch);
    try store.updateRef(branch, change_oid);
    return store;
}

test "pushRemote/pullRemote over file:// to a bare repo" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Bare git repo to act as the remote.
    try tmp.dir.createDirPath(io, "bare");
    const bare_abs = try tmp.dir.realPathFileAlloc(io, "bare", alloc);
    defer alloc.free(bare_abs);
    const bare_z = try alloc.dupeSentinel(u8, bare_abs, 0);
    defer alloc.free(bare_z);
    var bare_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&bare_repo, bare_z.ptr, 1));
    defer c.git_repository_free(bare_repo);

    const url = try std.fmt.allocPrint(alloc, "file://{s}", .{bare_abs});
    defer alloc.free(url);

    // Guardrail store with a change, then push.
    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try pushRemote(&store, url, null);

    // Reopen the bare repo and assert refs/heads/main now exists with our tree.
    var check_repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&check_repo, bare_z.ptr));
    defer c.git_repository_free(check_repo);

    var tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&tip, check_repo, "refs/heads/main"));
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, check_repo, &tip));
    defer c.git_commit_free(commit);
    var gtree: ?*c.git_tree = null;
    try check(c.git_commit_tree(&gtree, commit));
    defer c.git_tree_free(gtree);
    var nested_entry: ?*c.git_tree_entry = null;
    try check(c.git_tree_entry_bypath(&nested_entry, gtree, "dir/nested.txt"));
    c.git_tree_entry_free(nested_entry);

    // Now pull from the bare repo into a fresh store and assert the ref appears.
    try tmp.dir.createDirPath(io, "grrepo2");
    var gr_dir2 = try tmp.dir.openDir(io, "grrepo2", .{});
    defer gr_dir2.close(io);
    var store2 = try Store.init(io, alloc, gr_dir2);
    defer store2.deinit();

    const branch2 = try store2.headBranch();
    defer alloc.free(branch2);
    try testing.expect(!store2.refExists(branch2));

    try pullRemote(&store2, url);
    try testing.expect(store2.refExists(branch2));

    const pulled_oid = try store2.readRef(branch2);
    const pulled = try store2.readChange(pulled_oid);
    defer object.freeChange(alloc, pulled);
    const ptree = try store2.readTree(pulled.tree);
    defer object.freeTree(alloc, ptree);
    try testing.expectEqual(@as(usize, 2), ptree.entries.len);
}

test "embedded Git backend includes SSH transport" {
    ensureInit();
    try testing.expect(c.git_libgit2_features() & c.GIT_FEATURE_SSH != 0);
}

/// A store whose HEAD branch carries `states` saved changes over `files` paths,
/// each state rewriting exactly one of them. Every state still records the FULL
/// tree, which is what a naive export re-reads and re-compresses per state.
fn buildStoreWithHistory(
    io: std.Io,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    files: usize,
    states: usize,
) !Store {
    var store = try Store.init(io, alloc, dir);
    errdefer store.deinit();

    const entries = try alloc.alloc(object.TreeEntry, files);
    defer {
        for (entries) |e| alloc.free(e.path);
        alloc.free(entries);
    }
    for (entries, 0..) |*e, i| {
        const path = try std.fmt.allocPrint(alloc, "f{d}.txt", .{i});
        errdefer alloc.free(path);
        const body = try std.fmt.allocPrint(alloc, "file {d} v0\n", .{i});
        defer alloc.free(body);
        e.* = .{ .mode = .regular, .path = path, .blob = try store.writeFileContent(body) };
    }

    const branch = try store.headBranch();
    defer alloc.free(branch);

    var parent: [1]Oid = undefined;
    var have_parent = false;
    var n: usize = 0;
    while (n < states) : (n += 1) {
        if (n != 0) {
            const i = n % files;
            const body = try std.fmt.allocPrint(alloc, "file {d} v{d}\n", .{ i, n });
            defer alloc.free(body);
            entries[i].blob = try store.writeFileContent(body);
        }
        const sorted = try alloc.dupe(object.TreeEntry, entries);
        defer alloc.free(sorted);
        std.mem.sort(object.TreeEntry, sorted, {}, object.Tree.lessThan);
        const tree_oid = try store.writeTree(.{ .entries = sorted });
        const change_oid = try store.writeChange(.{
            .tree = tree_oid,
            .parents = if (have_parent) parent[0..1] else &[_]Oid{},
            .change_id = @as([16]u8, @splat(@intCast(n))),
            .timestamp = 1_700_000_000 + @as(i64, @intCast(n)),
            .tz_offset_min = 0,
            .author = "Historian <historian@example.com>",
            .message = "saved state\n",
        });
        parent[0] = change_oid;
        have_parent = true;
        try store.updateRef(branch, change_oid);
    }
    return store;
}

test "a first push of a history compresses each file once, not once per state" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The remote exists but is empty, as a just-created GitHub repo is: no refs
    // to negotiate against, so the whole history goes over in one push.
    try tmp.dir.createDirPath(io, "bare");
    const bare_abs = try tmp.dir.realPathFileAlloc(io, "bare", alloc);
    defer alloc.free(bare_abs);
    const bare_z = try alloc.dupeSentinel(u8, bare_abs, 0);
    defer alloc.free(bare_z);
    var bare_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&bare_repo, bare_z.ptr, 1));
    defer c.git_repository_free(bare_repo);

    const url = try std.fmt.allocPrint(alloc, "file://{s}", .{bare_abs});
    defer alloc.free(url);

    // A git repo colocated with the store, as `sdt push` finds in a repo that
    // was a git repo first.
    try tmp.dir.createDirPath(io, "work");
    const work_abs = try tmp.dir.realPathFileAlloc(io, "work", alloc);
    defer alloc.free(work_abs);
    const work_z = try alloc.dupeSentinel(u8, work_abs, 0);
    defer alloc.free(work_z);
    var work_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&work_repo, work_z.ptr, 0));
    c.git_repository_free(work_repo);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithHistory(io, alloc, gr_dir, 6, 5);
    defer store.deinit();

    try syncColocatedForced(&store, work_abs, "master", false);

    // 5 states x 6 files are walked, but only the 6 originals and the one file
    // each later state rewrites are ever read and compressed.
    try testing.expectEqual(@as(u64, 30), exported_files);
    try testing.expectEqual(@as(u64, 10), exported_blobs);

    try pushColocated(&store, work_abs, url, "master", false);

    var check_repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&check_repo, bare_z.ptr));
    defer c.git_repository_free(check_repo);
    try testing.expectEqual(@as(usize, 5), try countCommitsFrom(check_repo, "refs/heads/master"));
}

test "cloneGit populates the superdetermine ref" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create a source git repo with a commit.
    try tmp.dir.createDirPath(io, "src");
    const src_abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(src_abs);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, src_abs.ptr, 0));
    defer c.git_repository_free(repo);

    try tmp.dir.writeFile(io, .{ .sub_path = "src/file.txt", .data = "cloned\n" });
    var index: ?*c.git_index = null;
    try check(c.git_repository_index(&index, repo));
    defer c.git_index_free(index);
    try check(c.git_index_add_bypath(index, "file.txt"));
    try check(c.git_index_write(index));
    var t_oid: c.git_oid = undefined;
    try check(c.git_index_write_tree(&t_oid, index));
    var gtree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&gtree, repo, &t_oid));
    defer c.git_tree_free(gtree);
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_now(&sig, "Src", "src@example.com"));
    defer c.git_signature_free(sig);
    var commit_oid: c.git_oid = undefined;
    try check(c.git_commit_create(&commit_oid, repo, "HEAD", sig, sig, null, "src commit\n", gtree, 0, null));

    // Guardrail store to clone into.
    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const dest_abs = try tmp.dir.realPathFileAlloc(io, "grrepo", alloc);
    defer alloc.free(dest_abs);
    var clone_path_buf: [1024]u8 = undefined;
    const clone_path = try std.fmt.bufPrint(&clone_path_buf, "{s}/clone", .{dest_abs});

    try cloneGit(&store, src_abs, clone_path);

    const branch = try store.headBranch();
    defer alloc.free(branch);
    try testing.expect(store.refExists(branch));
    const checked_out = try tmp.dir.readFileAlloc(io, "grrepo/clone/file.txt", alloc, .limited(32));
    defer alloc.free(checked_out);
    try testing.expectEqualStrings("cloned\n", checked_out);
}

test "bare Git import keeps complete SDT history after removing the transfer repository" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try initGitOnMain(io, alloc, &tmp.dir, "source");
    defer alloc.free(source.abs);
    defer c.git_repository_free(source.repo);
    _ = try commitOnto(source.repo, "refs/heads/topic/side", "file.txt", "side content\n", "side", &source.tip, 1_600_000_001);
    const unused = "unreachable transport object";
    var unused_id: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&unused_id, source.repo, unused.ptr, unused.len));

    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const transfer = try std.fs.path.join(alloc, &.{ root, "transfer" });
    defer alloc.free(transfer);
    const source_url = try std.fmt.allocPrint(alloc, "file://{s}", .{source.abs});
    defer alloc.free(source_url);
    try cloneBareSource(alloc, source_url, transfer, null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "transfer/file.txt", .{}));
    {
        const transfer_z = try alloc.dupeSentinel(u8, transfer, 0);
        defer alloc.free(transfer_z);
        var repository: ?*c.git_repository = null;
        try check(c.git_repository_open(&repository, transfer_z.ptr));
        defer c.git_repository_free(repository);
        var database: ?*c.git_odb = null;
        try check(c.git_repository_odb(&database, repository));
        defer c.git_odb_free(database);
        try testing.expect(c.git_odb_exists(database, &unused_id) != 0);
    }

    try tmp.dir.createDirPath(io, "native");
    var native = try tmp.dir.openDir(io, "native", .{});
    defer native.close(io);
    {
        var store = try Store.init(io, alloc, native);
        defer store.deinit();
        try importClonedHistory(&store, transfer, null);
    }
    try tmp.dir.deleteTree(io, "transfer");

    var store = try Store.open(io, alloc, native);
    defer store.deinit();
    const side = try store.readChange(try store.readRef("topic/side"));
    defer object.freeChange(alloc, side);
    try testing.expectEqual(@as(usize, 1), side.parents.len);
    try testing.expect(side.parents[0].eql(try store.readRef("main")));
    const root_bytes = try store.readRaw(side.tree);
    defer alloc.free(root_bytes);
    try testing.expect(object.Directory.isEncoding(root_bytes));
    const tree = try store.readTree(side.tree);
    defer object.freeTree(alloc, tree);
    const content = try store.readFileContent(tree.entries[0].blob);
    defer alloc.free(content);
    try testing.expectEqualStrings("side content\n", content);
}

/// Make an initial commit on `refs/heads/master` in a repo, returning its tip oid.
fn commitInitialMaster(repo: ?*c.git_repository, file_name: [*c]const u8, content: []const u8) !c.git_oid {
    var bld: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&bld, repo, null));
    defer c.git_treebuilder_free(bld);
    var blob_oid: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&blob_oid, repo, content.ptr, content.len));
    try check(c.git_treebuilder_insert(null, bld, file_name, &blob_oid, c.GIT_FILEMODE_BLOB));
    var tree_oid: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&tree_oid, bld));
    var gtree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&gtree, repo, &tree_oid));
    defer c.git_tree_free(gtree);
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, "Orig", "orig@example.com", 1_600_000_000, 0));
    defer c.git_signature_free(sig);
    var commit_oid: c.git_oid = undefined;
    try check(c.git_commit_create(&commit_oid, repo, "refs/heads/master", sig, sig, null, "initial master\n", gtree, 0, null));
    return commit_oid;
}

test "colocated LFS scan keeps pointer blobs in nested trees" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, path.ptr, 1));
    defer c.git_repository_free(repo);

    const expected = repeat("0123456789abcdef", 4);
    const pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ expected.* ++ "\nsize 2050\n";
    const tip = try commitInitialMaster(repo, "pointer", pointer);
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, repo, &tip));
    defer c.git_commit_free(commit);
    const child = c.git_commit_tree_id(commit);

    var builder: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&builder, repo, null));
    defer c.git_treebuilder_free(builder);
    try check(c.git_treebuilder_insert(null, builder, "nested", child, c.GIT_FILEMODE_TREE));
    const padding: [lfs.max_pointer_bytes]u8 = @splat('\n');
    const oversized = pointer ++ padding;
    var blob: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&blob, repo, oversized.ptr, oversized.len));
    try check(c.git_treebuilder_insert(null, builder, "large", &blob, c.GIT_FILEMODE_BLOB));
    var root: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&root, builder));
    var tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&tree, repo, &root));
    defer c.git_tree_free(tree);

    var odb: ?*c.git_odb = null;
    try check(c.git_repository_odb(&odb, repo));
    defer c.git_odb_free(odb);
    var requests: std.ArrayList(lfs.Request) = .empty;
    defer {
        for (requests.items) |request| alloc.free(request.oid_hex);
        requests.deinit(alloc);
    }
    try collectTreePointers(alloc, repo, odb, tree, &requests);
    try testing.expectEqual(@as(usize, 1), requests.items.len);
    try testing.expectEqualStrings(expected, requests.items[0].oid_hex);
    try testing.expectEqual(@as(u64, 2050), requests.items[0].size);
}

test "exportHead lands on existing master branch and chains onto its tip" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Non-bare git repo whose HEAD points at master.
    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    const orig_tip = try commitInitialMaster(repo, "seed.txt", "seed\n");
    try check(c.git_repository_set_head(repo, "refs/heads/master"));

    // Guardrail store with a change (default branch "main").
    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try exportHead(&store, abs);

    // The commit must land on refs/heads/master, NOT main.
    var main_oid: c.git_oid = undefined;
    try testing.expect(c.git_reference_name_to_id(&main_oid, repo, "refs/heads/main") != 0);

    var master_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&master_tip, repo, "refs/heads/master"));
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, repo, &master_tip));
    defer c.git_commit_free(commit);

    // Chains onto the previous master tip (single parent).
    try testing.expectEqual(@as(c_uint, 1), c.git_commit_parentcount(commit));
    const parent_id = c.git_commit_parent_id(commit, 0);
    try testing.expect(c.git_oid_cmp(parent_id, &orig_tip) == 0);
}

test "pushRemote fetch-first fast-forwards an existing master branch" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Bare repo acting as the remote, seeded with an initial master commit.
    try tmp.dir.createDirPath(io, "bare");
    const bare_abs = try tmp.dir.realPathFileAlloc(io, "bare", alloc);
    defer alloc.free(bare_abs);
    const bare_z = try alloc.dupeSentinel(u8, bare_abs, 0);
    defer alloc.free(bare_z);
    var bare_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&bare_repo, bare_z.ptr, 1));
    defer c.git_repository_free(bare_repo);

    const orig_tip = try commitInitialMaster(bare_repo, "seed.txt", "seed\n");

    const url = try std.fmt.allocPrint(alloc, "file://{s}", .{bare_abs});
    defer alloc.free(url);

    // Guardrail store with a different change, push to master.
    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try pushRemote(&store, url, "master");

    // master must have advanced to a commit whose parent is the original tip.
    var check_repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&check_repo, bare_z.ptr));
    defer c.git_repository_free(check_repo);

    var new_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&new_tip, check_repo, "refs/heads/master"));
    try testing.expect(c.git_oid_cmp(&new_tip, &orig_tip) != 0);

    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, check_repo, &new_tip));
    defer c.git_commit_free(commit);
    try testing.expectEqual(@as(c_uint, 1), c.git_commit_parentcount(commit));
    const parent_id = c.git_commit_parent_id(commit, 0);
    try testing.expect(c.git_oid_cmp(parent_id, &orig_tip) == 0);
}

fn buildStoreOnFeature(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Store {
    var store = try buildStoreWithChange(io, alloc, dir);
    errdefer store.deinit();
    const base = try store.readRef("main");
    const tip = try writeChangeWith(&store, &[_]Oid{base}, "feature.txt", "feature\n", "feature work\n", 11, 1_700_000_200);
    try store.updateRef("feature", tip);
    try store.setHeadBranch("feature");
    return store;
}

fn initGitOnMain(io: std.Io, alloc: std.mem.Allocator, tmp: *std.Io.Dir, name: []const u8) !struct { abs: [:0]u8, repo: ?*c.git_repository, tip: c.git_oid } {
    try tmp.createDirPath(io, name);
    const abs = try tmp.realPathFileAlloc(io, name, alloc);
    errdefer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    errdefer c.git_repository_free(repo);
    const tip = try commitOnto(repo, "refs/heads/main", "seed.txt", "seed\n", "seed main\n", null, 1_600_000_000);
    try check(c.git_repository_set_head(repo, "refs/heads/main"));
    return .{ .abs = abs, .repo = repo, .tip = tip };
}

test "the mirror follows the sdt branch, not git's checked-out branch" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const git_repo = try initGitOnMain(io, alloc, &tmp.dir, "gitrepo");
    defer alloc.free(git_repo.abs);
    defer c.git_repository_free(git_repo.repo);
    const repo = git_repo.repo;
    const main_tip = git_repo.tip;

    const feature_tip = try commitOnto(repo, "refs/heads/feature", "feature.txt", "git feature\n", "git feature\n", &main_tip, 1_600_000_100);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreOnFeature(io, alloc, gr_dir);
    defer store.deinit();

    try syncColocated(&store, git_repo.abs);

    var main_after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&main_after, repo, "refs/heads/main"));
    try testing.expect(c.git_oid_cmp(&main_after, &main_tip) == 0);

    var feature_after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&feature_after, repo, "refs/heads/feature"));
    try testing.expect(c.git_oid_cmp(&feature_after, &feature_tip) != 0);
    try testing.expect(c.git_graph_descendant_of(repo, &feature_after, &feature_tip) == 1);
}

test "the mirror creates the sdt branch rather than writing git's checked-out one" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const git_repo = try initGitOnMain(io, alloc, &tmp.dir, "gitrepo");
    defer alloc.free(git_repo.abs);
    defer c.git_repository_free(git_repo.repo);
    const repo = git_repo.repo;
    const main_tip = git_repo.tip;

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreOnFeature(io, alloc, gr_dir);
    defer store.deinit();

    try syncColocated(&store, git_repo.abs);

    var main_after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&main_after, repo, "refs/heads/main"));
    try testing.expect(c.git_oid_cmp(&main_after, &main_tip) == 0);
    try testing.expectEqual(@as(usize, 1), try countCommitsFrom(repo, "refs/heads/main"));

    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(repo, "refs/heads/feature"));
}

test "an explicit branch beats both the sdt branch and git's HEAD" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const git_repo = try initGitOnMain(io, alloc, &tmp.dir, "gitrepo");
    defer alloc.free(git_repo.abs);
    defer c.git_repository_free(git_repo.repo);
    const repo = git_repo.repo;
    const main_tip = git_repo.tip;

    const feature_tip = try commitOnto(repo, "refs/heads/feature", "feature.txt", "git feature\n", "git feature\n", &main_tip, 1_600_000_100);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreOnFeature(io, alloc, gr_dir);
    defer store.deinit();

    try syncColocatedTo(&store, git_repo.abs, "release");

    var main_after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&main_after, repo, "refs/heads/main"));
    try testing.expect(c.git_oid_cmp(&main_after, &main_tip) == 0);
    var feature_after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&feature_after, repo, "refs/heads/feature"));
    try testing.expect(c.git_oid_cmp(&feature_after, &feature_tip) == 0);
    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(repo, "refs/heads/release"));
}

test "the resolved branch still repairs a grafted chain when forced" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const git_repo = try initGitOnMain(io, alloc, &tmp.dir, "gitrepo");
    defer alloc.free(git_repo.abs);
    defer c.git_repository_free(git_repo.repo);
    const repo = git_repo.repo;
    const main_tip = git_repo.tip;

    _ = try commitOnto(repo, "refs/heads/feature", "feature.txt", "git feature\n", "git feature\n", &main_tip, 1_600_000_100);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreOnFeature(io, alloc, gr_dir);
    defer store.deinit();

    try syncColocated(&store, git_repo.abs);
    try testing.expectEqual(@as(usize, 4), try countCommitsFrom(repo, "refs/heads/feature"));

    try syncColocatedForced(&store, git_repo.abs, null, true);
    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(repo, "refs/heads/feature"));

    var main_after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&main_after, repo, "refs/heads/main"));
    try testing.expect(c.git_oid_cmp(&main_after, &main_tip) == 0);
}

/// Commit `content` at `file_name` onto `branch_ref`, chaining onto `parent` if
/// non-null. Returns the new commit oid. `ts` sets a deterministic time.
fn commitOnto(
    repo: ?*c.git_repository,
    branch_ref: [*c]const u8,
    file_name: [*c]const u8,
    content: []const u8,
    message: [*c]const u8,
    parent: ?*const c.git_oid,
    ts: c.git_time_t,
) !c.git_oid {
    var bld: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&bld, repo, null));
    defer c.git_treebuilder_free(bld);
    var blob_oid: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&blob_oid, repo, content.ptr, content.len));
    try check(c.git_treebuilder_insert(null, bld, file_name, &blob_oid, c.GIT_FILEMODE_BLOB));
    var tree_oid: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&tree_oid, bld));
    var gtree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&gtree, repo, &tree_oid));
    defer c.git_tree_free(gtree);
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, "Auth", "auth@example.com", ts, 0));
    defer c.git_signature_free(sig);
    var commit_oid: c.git_oid = undefined;
    if (parent) |p| {
        var pc: ?*c.git_commit = null;
        try check(c.git_commit_lookup(&pc, repo, p));
        defer c.git_commit_free(pc);
        var parents = [_]?*const c.git_commit{pc};
        try check(c.git_commit_create(&commit_oid, repo, branch_ref, sig, sig, null, message, gtree, 1, &parents));
    } else {
        try check(c.git_commit_create(&commit_oid, repo, branch_ref, sig, sig, null, message, gtree, 0, null));
    }
    return commit_oid;
}

test "Git import resumes after its deadline and reuses unchanged blobs" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, path_z.ptr, 0));
    defer c.git_repository_free(repo);
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const first = try commitOnto(repo, "refs/heads/main", "a.txt", "same\n", "first", null, 1);
    const second = try commitOnto(repo, "refs/heads/main", "b.txt", "same\n", "second", &first, 2);
    var map = try Gitmap.load(&store);
    defer map.deinit();
    var batch: ImportBatch = .{};
    defer batch.deinit(alloc);
    const parent = try importCommit(&store, repo, &map, &first, null, &batch);
    batch.deadline = std.Io.Clock.now(.awake, io);
    try testing.expectError(error.GitImportDeferred, importReachable(&store, repo, &map, &second, &.{}, null, &batch));
    try testing.expectEqual(@as(usize, 1), map.git_to_gr.count());
    try testing.expectEqual(@as(usize, 1), batch.blobs.count());
    try map.save(&store);
    var reopened = try Gitmap.load(&store);
    defer reopened.deinit();
    batch.deadline = null;
    const child = try importReachable(&store, repo, &reopened, &second, &.{}, null, &batch);
    const change = try store.readChange(child);
    defer object.freeChange(alloc, change);
    try testing.expectEqualSlices(Oid, &.{parent}, change.parents);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);
    try testing.expectEqual(@as(usize, 1), tree.entries.len);
    try testing.expectEqualStrings("b.txt", tree.entries[0].path);
    const original = try store.readChange(parent);
    defer object.freeChange(alloc, original);
    const original_tree = try store.readTree(original.tree);
    defer object.freeTree(alloc, original_tree);
    try testing.expect(tree.entries[0].blob.eql(original_tree.entries[0].blob));
    try testing.expectEqual(@as(usize, 1), batch.blobs.count());
}

test "Git subtree memo owns paths and reuses only the same prefix" {
    const alloc = testing.allocator;
    var memo: SubtreeMemo = .{};
    defer memo.deinit(alloc);
    const id: [20]u8 = @splat(1);
    var prefix = "dir".*;
    var path = "dir/first".*;
    const files = [_]object.TreeEntry{
        .{ .path = &path, .blob = Oid.ofBytes("a"), .mode = .executable },
        .{ .path = "dir/second", .blob = Oid.ofBytes("b"), .mode = .regular },
    };
    try memo.remember(alloc, id, &prefix, &files);
    prefix[0] = 'x';
    path[0] = 'x';
    try testing.expect(memo.get(id, &prefix) == null);
    const cached = memo.get(id, "dir").?;
    try testing.expectEqualStrings("dir/first", cached[0].path);
    try testing.expectEqual(object.Mode.executable, cached[0].mode);
    try testing.expect(cached[1].blob.eql(files[1].blob));
}

test "encoded Git subtree memo keeps small runs across large replacements" {
    const alloc = std.testing.allocator;
    var memo: EncodedSubtreeMemo = .{};
    defer memo.deinit(alloc);

    const small_prefix = "small/";
    const large_prefix = "large/";
    const small = EncodedSubtreeKey.init(@splat(1), small_prefix);
    const previous = EncodedSubtreeKey.init(@splat(2), large_prefix);
    const next = EncodedSubtreeKey.init(@splat(3), large_prefix);
    const large_bytes = try alloc.alloc(u8, EncodedSubtreeMemo.small_run_bytes);
    defer alloc.free(large_bytes);
    @memset(large_bytes, 1);

    try memo.remember(alloc, small, small_prefix, "value", 2, 2);
    try memo.remember(alloc, previous, large_prefix, large_bytes, 100, 100);
    try memo.remember(alloc, next, large_prefix, large_bytes, 100, 49);
    try std.testing.expect(memo.get(next, large_prefix) == null);
    try std.testing.expect(memo.get(previous, large_prefix) != null);

    try memo.remember(alloc, next, large_prefix, large_bytes, 100, 50);
    try std.testing.expect(memo.get(previous, large_prefix) == null);
    try std.testing.expectEqualSlices(u8, large_bytes, memo.get(next, large_prefix).?.bytes());
    try std.testing.expectEqualStrings("value", memo.get(small, small_prefix).?.bytes());
}

test "encoded Git trees match flat trees across path collations and modes" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try initGitOnMain(io, alloc, &tmp.dir, "source");
    defer alloc.free(source.abs);
    defer c.git_repository_free(source.repo);

    var blob: c.git_oid = undefined;
    const content = "sample\n";
    try check(c.git_blob_create_from_buffer(&blob, source.repo, content.ptr, content.len));
    var child: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&child, source.repo, null));
    defer c.git_treebuilder_free(child);
    try check(c.git_treebuilder_insert(null, child, "exec", &blob, c.GIT_FILEMODE_BLOB_EXECUTABLE));
    try check(c.git_treebuilder_insert(null, child, "link", &blob, c.GIT_FILEMODE_LINK));
    try check(c.git_treebuilder_insert(null, child, "module", &source.tip, c.GIT_FILEMODE_COMMIT));
    var child_id: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&child_id, child));

    var root: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&root, source.repo, null));
    defer c.git_treebuilder_free(root);
    for ([_][:0]const u8{ "x!", "x-", "x.", "x0", "x~" }) |name| {
        try check(c.git_treebuilder_insert(null, root, name.ptr, &blob, c.GIT_FILEMODE_BLOB));
    }
    try check(c.git_treebuilder_insert(null, root, "x", &child_id, c.GIT_FILEMODE_TREE));
    try check(c.git_treebuilder_insert(null, root, "y", &child_id, c.GIT_FILEMODE_TREE));
    var root_id: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&root_id, root));
    var git_tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&git_tree, source.repo, &root_id));
    defer c.git_tree_free(git_tree);

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    var batch: ImportBatch = .{};
    defer batch.deinit(alloc);
    const files: ImportFileCtx = .{ .store = &store, .repo = source.repo, .lfs_session = null, .blobs = &batch.blobs };
    const flat = try importFlatTree(files, git_tree, &batch);
    const encoded = try importEncodedTree(files, git_tree, &batch);
    try testing.expect(flat.id.eql(encoded.id));
    const child_key = child_id.id[0..20].*;
    try testing.expect(batch.encoded_subtrees.get(EncodedSubtreeKey.init(child_key, "x/"), "x/") != null);
    try testing.expect(batch.encoded_subtrees.get(EncodedSubtreeKey.init(child_key, "y/"), "y/") != null);
    const cached = try importEncodedTree(files, git_tree, &batch);
    try testing.expect(flat.id.eql(cached.id));

    const legacy_bytes = try store.readRaw(flat.id);
    defer alloc.free(legacy_bytes);
    var directories: ImportMemo = .empty;
    defer directories.deinit(alloc);
    const directory = try importDirectoryTree(files, git_tree, &directories, true);
    try testing.expectEqual(@as(usize, 1), directories.count());
    const directory_view = try store.readTree(directory.id);
    defer object.freeTree(alloc, directory_view);
    const directory_flat = try directory_view.encode(alloc);
    defer alloc.free(directory_flat);
    try testing.expectEqualSlices(u8, legacy_bytes, directory_flat);
    const encoded_bytes = try store.readRaw(encoded.id);
    defer alloc.free(encoded_bytes);
    try testing.expectEqualSlices(u8, legacy_bytes, encoded_bytes);
    const native_tree = try store.readTree(encoded.id);
    defer object.freeTree(alloc, native_tree);
    try testing.expectEqual(@as(usize, 11), native_tree.entries.len);
    const paths = [_][]const u8{ "x!", "x-", "x.", "x/exec", "x/link", "x/module", "x0", "x~", "y/exec", "y/link", "y/module" };
    for (paths, native_tree.entries) |expected, entry| try testing.expectEqualStrings(expected, entry.path);
    try testing.expectEqual(object.Mode.executable, native_tree.entries[3].mode);
    try testing.expectEqual(object.Mode.symlink, native_tree.entries[4].mode);
    try testing.expectEqual(object.Mode.gitlink, native_tree.entries[5].mode);

    const last = "100644 z\x00";
    const first = "100644 a\x00";
    var unordered: [last.len + 20 + first.len + 20]u8 = undefined;
    @memcpy(unordered[0..last.len], last);
    @memcpy(unordered[last.len..][0..20], blob.id[0..20]);
    @memcpy(unordered[last.len + 20 ..][0..first.len], first);
    @memcpy(unordered[last.len + 20 + first.len ..], blob.id[0..20]);
    var odb: ?*c.git_odb = null;
    try check(c.git_repository_odb(&odb, source.repo));
    defer c.git_odb_free(odb);
    var unordered_id: c.git_oid = undefined;
    try check(c.git_odb_write(&unordered_id, odb, &unordered, unordered.len, c.GIT_OBJECT_TREE));
    var unordered_tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&unordered_tree, source.repo, &unordered_id));
    defer c.git_tree_free(unordered_tree);
    try testing.expectError(error.NoncanonicalGitTree, importEncodedTree(files, unordered_tree, &batch));
    const unordered_flat = try importFlatTree(files, unordered_tree, &batch);
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, "Auth", "auth@example.com", 1_600_000_001, 0));
    defer c.git_signature_free(sig);
    var commit_id: c.git_oid = undefined;
    try check(c.git_commit_create(&commit_id, source.repo, null, sig, sig, null, "unordered tree", unordered_tree, 0, null));
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, source.repo, &commit_id));
    defer c.git_commit_free(commit);
    batch.encoded_trees = true;
    const from_fallback = try importCommitTree(&store, source.repo, commit, null, &batch);
    try testing.expect(unordered_flat.id.eql(from_fallback));
}

test "importHead brings full history with parent chain" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    const abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    const c1 = try commitOnto(repo, "refs/heads/master", "f.txt", "one\n", "c1\n", null, 1_600_000_001);
    const c2 = try commitOnto(repo, "refs/heads/master", "f.txt", "two\n", "c2\n", &c1, 1_600_000_002);
    _ = try commitOnto(repo, "refs/heads/master", "f.txt", "three\n", "c3\n", &c2, 1_600_000_003);
    try check(c.git_repository_set_head(repo, "refs/heads/master"));

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const tip = try importHead(&store, abs);

    // Walk gr change parents from the tip back to the root, collecting messages.
    var msgs: std.ArrayList([]u8) = .empty;
    defer {
        for (msgs.items) |m| alloc.free(m);
        msgs.deinit(alloc);
    }
    var cur = tip;
    while (true) {
        const ch = try store.readChange(cur);
        try msgs.append(alloc, try alloc.dupe(u8, ch.message));
        const has_parent = ch.parents.len == 1;
        const next = if (has_parent) ch.parents[0] else Oid.zero();
        object.freeChange(alloc, ch);
        if (!has_parent) break;
        cur = next;
    }
    try testing.expectEqual(@as(usize, 3), msgs.items.len);
    // msgs is newest->oldest; verify oldest->newest ordering.
    try testing.expectEqualStrings("c3\n", msgs.items[0]);
    try testing.expectEqualStrings("c2\n", msgs.items[1]);
    try testing.expectEqualStrings("c1\n", msgs.items[2]);
}

test "importAll brings all branches and tags with history" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    const abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    // master: two commits; feature branches off m1 with its own commit.
    const m1 = try commitOnto(repo, "refs/heads/master", "f.txt", "m1\n", "m1\n", null, 1_600_000_001);
    const m2 = try commitOnto(repo, "refs/heads/master", "f.txt", "m2\n", "m2\n", &m1, 1_600_000_002);
    _ = try commitOnto(repo, "refs/heads/feature", "g.txt", "feat\n", "feat\n", &m1, 1_600_000_003);
    try check(c.git_repository_set_head(repo, "refs/heads/master"));

    // Tag v1 on master tip (lightweight).
    var m2_commit: ?*c.git_object = null;
    try check(c.git_object_lookup(&m2_commit, repo, &m2, c.GIT_OBJECT_COMMIT));
    defer c.git_object_free(m2_commit);
    var tag_ref: ?*c.git_reference = null;
    try check(c.git_reference_create(&tag_ref, repo, "refs/tags/v1", &m2, 0, null));
    c.git_reference_free(tag_ref);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    try importAll(&store, abs, null);

    try testing.expect(store.refExists("master"));
    try testing.expect(store.refExists("feature"));

    // feature's tip change parent is the branch point (m1's gr change).
    const feat_tip = try store.readRef("feature");
    const feat = try store.readChange(feat_tip);
    defer object.freeChange(alloc, feat);
    try testing.expectEqual(@as(usize, 1), feat.parents.len);
    const branch_point = feat.parents[0];
    const bp = try store.readChange(branch_point);
    defer object.freeChange(alloc, bp);
    try testing.expectEqualStrings("m1\n", bp.message);

    // Tag ref exists on disk pointing at the master-tip gr change.
    const master_tip = try store.readRef("master");
    const tag_data = try store.root.readFileAlloc(io, "refs/tags/v1", alloc, .unlimited);
    defer alloc.free(tag_data);
    const trimmed = std.mem.trim(u8, tag_data, "\n \t\r");
    const tag_oid = try Oid.fromHex(trimmed);
    try testing.expect(tag_oid.eql(master_tip));
}

test "clone imports direct origin branches without changing local refs" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try initGitOnMain(io, alloc, &tmp.dir, "source");
    defer alloc.free(source.abs);
    defer c.git_repository_free(source.repo);

    _ = try commitOnto(source.repo, "refs/remotes/origin/main", "file.txt", "remote main\n", "remote main", &source.tip, 1_600_000_001);
    const remote = try commitOnto(source.repo, "refs/remotes/origin/release/next", "file.txt", "next\n", "remote only", &source.tip, 1_600_000_002);
    var symbolic: ?*c.git_reference = null;
    try check(c.git_reference_symbolic_create(&symbolic, source.repo, "refs/remotes/origin/HEAD", "refs/remotes/origin/main", 0, null));
    c.git_reference_free(symbolic);

    try tmp.dir.createDirPath(io, "native");
    var dir = try tmp.dir.openDir(io, "native", .{});
    defer dir.close(io);
    var st = try Store.init(io, alloc, dir);
    defer st.deinit();
    try importAll(&st, source.abs, null);
    const main = try st.readRef("main");
    try testing.expect(!st.refExists("release/next"));
    try importClonedHistory(&st, source.abs, null);

    try testing.expect(main.eql(try st.readRef("main")));
    try testing.expect(!st.refExists("HEAD"));
    const branch_names = try branches.list(&st, alloc);
    defer {
        for (branch_names) |name| alloc.free(name);
        alloc.free(branch_names);
    }
    try testing.expectEqual(@as(usize, 2), branch_names.len);
    var map = try Gitmap.load(&st);
    defer map.deinit();
    const next = try st.readRef("release/next");
    try testing.expect(next.eql(map.lookupGr(&remote).?));
    const change = try st.readChange(next);
    defer object.freeChange(alloc, change);
    try testing.expectEqualStrings("remote only", change.message);
    try testing.expectEqual(@as(usize, 1), change.parents.len);
    try testing.expect(main.eql(change.parents[0]));
    var git_local: c.git_oid = undefined;
    try testing.expectEqual(c.GIT_ENOTFOUND, c.git_reference_name_to_id(&git_local, source.repo, "refs/heads/release/next"));
}

test "parallel Git preindex keeps canonical blob ids and skips LFS smudging" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try initGitOnMain(io, alloc, &tmp.dir, "source");
    defer alloc.free(source.abs);
    defer c.git_repository_free(source.repo);
    const path = try alloc.dupeSentinel(u8, source.abs, 0);
    defer alloc.free(path);

    var builder: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&builder, source.repo, null));
    defer c.git_treebuilder_free(builder);
    for (0..130) |i| {
        var buf: [64]u8 = undefined;
        const name = try std.mem.printSentinel(&buf, "file-{d:0>3}", .{i}, 0);
        var blob: c.git_oid = undefined;
        try check(c.git_blob_create_from_buffer(&blob, source.repo, name.ptr, name.len));
        try check(c.git_treebuilder_insert(null, builder, name.ptr, &blob, c.GIT_FILEMODE_BLOB));
    }
    const pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:" ++ repeat("1", 64).* ++ "\nsize 42\n";
    var pointer_id: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&pointer_id, source.repo, pointer.ptr, pointer.len));
    try check(c.git_treebuilder_insert(null, builder, "pointer", &pointer_id, c.GIT_FILEMODE_BLOB));
    var tree_id: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&tree_id, builder));
    var tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&tree, source.repo, &tree_id));
    defer c.git_tree_free(tree);
    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, "Auth", "auth@example.com", 1_600_000_001, 0));
    defer c.git_signature_free(sig);

    var commits: [8]c.git_oid = undefined;
    var prior = source.tip;
    for (&commits) |*id| {
        var parent: ?*c.git_commit = null;
        try check(c.git_commit_lookup(&parent, source.repo, &prior));
        defer c.git_commit_free(parent);
        var parents = [_]?*const c.git_commit{parent};
        try check(c.git_commit_create(id, source.repo, "refs/heads/main", sig, sig, null, "packed source", tree, 1, &parents));
        prior = id.*;
    }

    var dir = try tmp.dir.openDir(io, "source", .{});
    defer dir.close(io);
    var st = try Store.init(io, alloc, dir);
    defer st.deinit();
    var batch: ImportBatch = .{};
    defer batch.deinit(alloc);
    try st.beginImportPack();
    try preindexBlobs(&st, source.repo, path, &commits, &batch, true, null);
    try st.finishImportPack();
    if ((std.Thread.getCpuCount() catch 1) < 2) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 130), batch.blobs.count());
    try testing.expect(batch.blobs.get(pointer_id.id[0..20].*) == null);
    const git_entry = c.git_tree_entry_byname(tree, "file-042");
    try testing.expect(git_entry != null);
    const git_id = c.git_tree_entry_id(git_entry).*.id[0..20].*;
    const native = batch.blobs.get(git_id).?;
    try testing.expect(native.eql(try st.hashFileContent("file-042")));
    const bytes = try st.readFileContent(native);
    defer alloc.free(bytes);
    try testing.expectEqualStrings("file-042", bytes);
}

test "exportAll writes full history and multiple branches into fresh repo" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    // Build a 3-change linear history on the HEAD branch (main).
    const branch = try store.headBranch();
    defer alloc.free(branch);

    var prev: ?Oid = null;
    const msgs = [_][]const u8{ "a\n", "b\n", "c\n" };
    var last: Oid = undefined;
    for (msgs, 0..) |m, i| {
        var namebuf: [16]u8 = undefined;
        const fname = try std.fmt.bufPrint(&namebuf, "f{d}.txt", .{i});
        const blob = try store.writeFileContent(m);
        const entries = [_]object.TreeEntry{.{ .mode = .regular, .path = fname, .blob = blob }};
        const tree_oid = try store.writeTree(.{ .entries = &entries });
        const parents: []const Oid = if (prev) |p| &[_]Oid{p} else &[_]Oid{};
        const change = object.Change{
            .tree = tree_oid,
            .parents = parents,
            .change_id = @as([16]u8, @splat(@intCast(i))),
            .timestamp = 1_700_000_000 + @as(i64, @intCast(i)),
            .tz_offset_min = 0,
            .author = "X <x@example.com>",
            .message = m,
        };
        const coid = try store.writeChange(change);
        try store.updateRef(branch, coid);
        prev = coid;
        last = coid;
    }
    // Second branch: point "side" at the root change ("a"), found by walking back.
    var walk_oid = last;
    while (true) {
        const ch = try store.readChange(walk_oid);
        const has = ch.parents.len == 1;
        const nxt = if (has) ch.parents[0] else Oid.zero();
        object.freeChange(alloc, ch);
        if (!has) break;
        walk_oid = nxt;
    }
    try store.updateRef("side", walk_oid);

    const source = try store.readChange(last);
    defer object.freeChange(alloc, source);
    var tagged = source;
    tagged.parents = &.{walk_oid};
    tagged.change_id = @splat(8);
    tagged.message = "tagged only\n";
    const tag_id = try store.writeChange(tagged);
    var tag_content: [Oid.len * 2 + 1]u8 = undefined;
    _ = tag_id.toHex(&tag_content);
    tag_content[tag_content.len - 1] = '\n';
    try store.root.createDirPath(io, "refs/tags/releases");
    try store.root.writeFile(io, .{ .sub_path = "refs/tags/releases/side", .data = &tag_content });

    // Export everything into a fresh git repo.
    try tmp.dir.createDirPath(io, "gitout");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitout", alloc);
    defer alloc.free(abs);
    try exportAll(&store, abs);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, abs.ptr));
    defer c.git_repository_free(repo);

    // main has 3 commits in order c (tip) -> b -> a.
    var main_tip: c.git_oid = undefined;
    var main_ref_buf: [64]u8 = undefined;
    const main_ref = try std.mem.printSentinel(&main_ref_buf, "refs/heads/{s}", .{branch}, 0);
    try check(c.git_reference_name_to_id(&main_tip, repo, main_ref.ptr));

    var walk: ?*c.git_revwalk = null;
    try check(c.git_revwalk_new(&walk, repo));
    defer c.git_revwalk_free(walk);
    _ = c.git_revwalk_sorting(walk, c.GIT_SORT_TOPOLOGICAL);
    try check(c.git_revwalk_push(walk, &main_tip));

    var seen_msgs: std.ArrayList([]u8) = .empty;
    defer {
        for (seen_msgs.items) |mm| alloc.free(mm);
        seen_msgs.deinit(alloc);
    }
    var woid: c.git_oid = undefined;
    while (c.git_revwalk_next(&woid, walk) == 0) {
        var cm: ?*c.git_commit = null;
        try check(c.git_commit_lookup(&cm, repo, &woid));
        defer c.git_commit_free(cm);
        try seen_msgs.append(alloc, try alloc.dupe(u8, std.mem.span(c.git_commit_message(cm))));
    }
    try testing.expectEqual(@as(usize, 3), seen_msgs.items.len);
    // Topological (default newest-first): c, b, a.
    try testing.expectEqualStrings("c\n", seen_msgs.items[0]);
    try testing.expectEqualStrings("b\n", seen_msgs.items[1]);
    try testing.expectEqualStrings("a\n", seen_msgs.items[2]);

    // The second branch exists.
    var side_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&side_tip, repo, "refs/heads/side"));
    var side_commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&side_commit, repo, &side_tip));
    defer c.git_commit_free(side_commit);
    try testing.expectEqualStrings("a\n", std.mem.span(c.git_commit_message(side_commit)));

    var tag_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&tag_tip, repo, "refs/tags/releases/side"));
    var tag_commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&tag_commit, repo, &tag_tip));
    defer c.git_commit_free(tag_commit);
    try testing.expectEqualStrings("tagged only\n", std.mem.span(c.git_commit_message(tag_commit)));
    try testing.expectEqual(@as(c_uint, 1), c.git_commit_parentcount(tag_commit));
    try testing.expect(c.git_oid_equal(c.git_commit_parent_id(tag_commit, 0), &side_tip) == 1);

    exported_blobs = 0;
    try exportAll(&store, abs);
    try testing.expectEqual(@as(usize, 0), exported_blobs);
}

test "export preserves ancestry when projected Git ids differ from imported ids" {
    ensureInit();
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const input = try initGitOnMain(io, alloc, &tmp.dir, "input");
    defer alloc.free(input.abs);
    defer c.git_repository_free(input.repo);

    var initial: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&initial, input.repo, &input.tip));
    defer c.git_commit_free(initial);
    var tree: ?*c.git_tree = null;
    try check(c.git_commit_tree(&tree, initial));
    defer c.git_tree_free(tree);
    var committer: ?*c.git_signature = null;
    try check(c.git_signature_new(&committer, "Committer", "different@example.com", 1_600_000_000, 0));
    defer c.git_signature_free(committer);
    var changed_root: c.git_oid = undefined;
    try check(c.git_commit_create(&changed_root, input.repo, null, c.git_commit_author(initial), committer, null, "root\n", tree, 0, null));
    var main_ref: ?*c.git_reference = null;
    try check(c.git_reference_create(&main_ref, input.repo, "refs/heads/main", &changed_root, 1, null));
    c.git_reference_free(main_ref);
    const head = try commitOnto(input.repo, "refs/heads/main", "added.txt", "contents\n", "top\n", &changed_root, 1_600_000_002);

    const native = try tmp.dir.createDirPathOpen(io, "native", .{});
    defer native.close(io);
    var store = try Store.init(io, alloc, native);
    defer store.deinit();
    try importAll(&store, input.abs, null);
    try tmp.dir.createDir(io, "output", .default_dir);
    const output = try tmp.dir.realPathFileAlloc(io, "output", alloc);
    defer alloc.free(output);
    try exportAll(&store, output);

    var projected: ?*c.git_repository = null;
    try check(c.git_repository_open(&projected, output.ptr));
    defer c.git_repository_free(projected);
    var projected_head: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&projected_head, projected, "refs/heads/main"));
    try testing.expect(c.git_oid_equal(&projected_head, &head) == 0);
    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(projected, "refs/heads/main"));
}

/// Seed a git repo with an LFS-tracked file: `.gitattributes`, a pointer blob
/// standing in for `payload`, and `payload` itself in the repo's LFS cache.
fn commitLfsFixture(
    io: std.Io,
    alloc: std.mem.Allocator,
    tmp_dir: std.Io.Dir,
    repo: ?*c.git_repository,
    repo_sub: []const u8,
    payload: []const u8,
    cache_it: bool,
) !void {
    const pointer = try lfs.pointerForContent(alloc, payload);
    defer alloc.free(pointer);

    var bld: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&bld, repo, null));
    defer c.git_treebuilder_free(bld);

    const attrs = "*.bin filter=lfs diff=lfs merge=lfs -text\n";
    var attr_oid: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&attr_oid, repo, attrs.ptr, attrs.len));
    try check(c.git_treebuilder_insert(null, bld, ".gitattributes", &attr_oid, c.GIT_FILEMODE_BLOB));

    var ptr_oid: c.git_oid = undefined;
    try check(c.git_blob_create_from_buffer(&ptr_oid, repo, pointer.ptr, pointer.len));
    try check(c.git_treebuilder_insert(null, bld, "big.bin", &ptr_oid, c.GIT_FILEMODE_BLOB));

    var tree_oid: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&tree_oid, bld));
    var gtree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&gtree, repo, &tree_oid));
    defer c.git_tree_free(gtree);

    var sig: ?*c.git_signature = null;
    try check(c.git_signature_new(&sig, "Lfs", "lfs@example.com", 1_600_000_000, 0));
    defer c.git_signature_free(sig);
    var commit_oid: c.git_oid = undefined;
    try check(c.git_commit_create(&commit_oid, repo, "refs/heads/master", sig, sig, null, "lfs fixture\n", gtree, 0, null));
    try check(c.git_repository_set_head(repo, "refs/heads/master"));

    if (!cache_it) return;
    const hex = lfs.sha256Hex(payload);
    var rel_buf: [128]u8 = undefined;
    const rel = try lfs.objectRelPath(&rel_buf, &hex);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.git/{s}", .{ repo_sub, std.fs.path.dirname(rel).? });
    defer alloc.free(dir);
    try tmp_dir.createDirPath(io, dir);
    const path = try std.fmt.allocPrint(alloc, "{s}/.git/{s}", .{ repo_sub, rel });
    defer alloc.free(path);
    try tmp_dir.writeFile(io, .{ .sub_path = path, .data = payload });
}

test "import smudges lfs pointers into real content, export cleans them back" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = repeat("PAYLOAD ", 64);

    try tmp.dir.createDirPath(io, "src");
    const src_abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(src_abs);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, src_abs.ptr, 0));
    defer c.git_repository_free(repo);
    try commitLfsFixture(io, alloc, tmp.dir, repo, "src", payload, true);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const tip = try importHead(&store, src_abs);
    try testing.expectEqual(@as(usize, 0), lfs_unresolved);

    // gr's own tree holds the real bytes, not the pointer.
    const change = try store.readChange(tip);
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    var found = false;
    for (tree.entries) |e| {
        if (!std.mem.eql(u8, e.path, "big.bin")) continue;
        found = true;
        const content = try store.readFileContent(e.blob);
        defer alloc.free(content);
        try testing.expectEqualStrings(payload, content);
        try testing.expect(lfs.parsePointer(content) == null);
    }
    try testing.expect(found);

    // Exporting puts the pointer back in git and the bytes in the dest cache.
    try tmp.dir.createDirPath(io, "gitout");
    const out_abs = try tmp.dir.realPathFileAlloc(io, "gitout", alloc);
    defer alloc.free(out_abs);
    try exportHead(&store, out_abs);

    var out_repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&out_repo, out_abs.ptr));
    defer c.git_repository_free(out_repo);

    var head_ref: ?*c.git_reference = null;
    try check(c.git_repository_head(&head_ref, out_repo));
    defer c.git_reference_free(head_ref);
    var commit_obj: ?*c.git_object = null;
    try check(c.git_reference_peel(&commit_obj, head_ref, c.GIT_OBJECT_COMMIT));
    defer c.git_object_free(commit_obj);
    var out_tree: ?*c.git_tree = null;
    try check(c.git_commit_tree(&out_tree, @ptrCast(commit_obj)));
    defer c.git_tree_free(out_tree);

    var entry: ?*c.git_tree_entry = null;
    try check(c.git_tree_entry_bypath(&entry, out_tree, "big.bin"));
    defer c.git_tree_entry_free(entry);
    var blob: ?*c.git_blob = null;
    try check(c.git_blob_lookup(&blob, out_repo, c.git_tree_entry_id(entry)));
    defer c.git_blob_free(blob);
    const bsize: usize = @intCast(c.git_blob_rawsize(blob));
    const braw = @as([*]const u8, @ptrCast(c.git_blob_rawcontent(blob)))[0..bsize];

    const p = lfs.parsePointer(braw) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, payload.len), p.size);
    try testing.expectEqualStrings(&lfs.sha256Hex(payload), &p.oid_hex);

    var rel_buf: [128]u8 = undefined;
    const rel = try lfs.objectRelPath(&rel_buf, &p.oid_hex);
    const cached_path = try std.fmt.allocPrint(alloc, "gitout/.git/{s}", .{rel});
    defer alloc.free(cached_path);
    const cached = try tmp.dir.readFileAlloc(io, cached_path, alloc, .unlimited);
    defer alloc.free(cached);
    try testing.expectEqualStrings(payload, cached);
}

test "lfs.smudge off keeps pointers verbatim through import and export" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = repeat("OTHER PAYLOAD ", 32);

    try tmp.dir.createDirPath(io, "src");
    const src_abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(src_abs);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, src_abs.ptr, 0));
    defer c.git_repository_free(repo);
    try commitLfsFixture(io, alloc, tmp.dir, repo, "src", payload, true);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();
    try @import("config.zig").set(&store, "lfs.smudge", "false");

    const tip = try importHead(&store, src_abs);
    const change = try store.readChange(tip);
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    for (tree.entries) |e| {
        if (!std.mem.eql(u8, e.path, "big.bin")) continue;
        const content = try store.readFileContent(e.blob);
        defer alloc.free(content);
        const p = lfs.parsePointer(content) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(&lfs.sha256Hex(payload), &p.oid_hex);
    }
}

test "import leaves a pointer alone when the object cannot be resolved" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = repeat("UNCACHED ", 16);

    try tmp.dir.createDirPath(io, "src");
    const src_abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(src_abs);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, src_abs.ptr, 0));
    defer c.git_repository_free(repo);
    // cache_it = false: the bytes exist nowhere, and there is no remote.
    try commitLfsFixture(io, alloc, tmp.dir, repo, "src", payload, false);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const tip = try importHead(&store, src_abs);
    try testing.expectEqual(@as(usize, 1), lfs_unresolved);

    const change = try store.readChange(tip);
    defer object.freeChange(alloc, change);
    const tree = try store.readTree(change.tree);
    defer object.freeTree(alloc, tree);
    for (tree.entries) |e| {
        if (!std.mem.eql(u8, e.path, "big.bin")) continue;
        const content = try store.readFileContent(e.blob);
        defer alloc.free(content);
        try testing.expect(lfs.parsePointer(content) != null);
    }
}

test "syncColocatedTo refuses to drop git-side commits" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try exportHeadTo(&store, abs, "master");

    var mirrored: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&mirrored, repo, "refs/heads/master"));

    // Git moves on by itself, exactly as a `git merge origin/master` would.
    const git_side = try commitOnto(repo, "refs/heads/master", "merged.txt", "from git\n", "merge from the remote\n", &mirrored, 1_700_000_100);

    try testing.expectError(Error.NotFastForward, syncColocatedTo(&store, abs, "master"));

    var after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&after, repo, "refs/heads/master"));
    try testing.expect(c.git_oid_cmp(&after, &git_side) == 0);

    try testing.expectEqual(@as(usize, 1), at_risk.total);
    try testing.expectEqual(@as(usize, 1), at_risk.shown);
    try testing.expectEqualStrings("master", at_risk.branch());
    try testing.expectEqualStrings(&gitOidHex(&git_side), at_risk.id(0));
    try testing.expectEqualStrings("merge from the remote", at_risk.subject(0));
    try testing.expect(lastError().len != 0);
}

test "syncColocatedForced drops git-side commits only when asked" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try exportHeadTo(&store, abs, "master");
    var mirrored: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&mirrored, repo, "refs/heads/master"));
    const git_side = try commitOnto(repo, "refs/heads/master", "merged.txt", "from git\n", "merge from the remote\n", &mirrored, 1_700_000_100);

    try syncColocatedForced(&store, abs, "master", true);

    var after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&after, repo, "refs/heads/master"));
    try testing.expect(c.git_oid_cmp(&after, &git_side) != 0);
    try testing.expect(c.git_oid_cmp(&after, &mirrored) == 0);
}

fn countCommitsFrom(repo: ?*c.git_repository, ref_name: [*:0]const u8) !usize {
    var tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&tip, repo, ref_name));
    var walk: ?*c.git_revwalk = null;
    try check(c.git_revwalk_new(&walk, repo));
    defer c.git_revwalk_free(walk);
    try check(c.git_revwalk_push(walk, &tip));
    var n: usize = 0;
    var cur: c.git_oid = undefined;
    while (c.git_revwalk_next(&cur, walk) == 0) n += 1;
    return n;
}

test "forced sync replaces a rewritten chain instead of grafting it" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try exportHeadTo(&store, abs, "master");
    try testing.expectEqual(@as(usize, 1), try countCommitsFrom(repo, "refs/heads/master"));

    const blob = try store.writeFileContent("rewritten\n");
    const entries = [_]object.TreeEntry{.{ .mode = .regular, .path = "root.txt", .blob = blob }};
    var sorted = entries;
    std.mem.sort(object.TreeEntry, &sorted, {}, object.Tree.lessThan);
    const tree_oid = try store.writeTree(.{ .entries = &sorted });
    const rewritten = object.Change{
        .tree = tree_oid,
        .parents = &[_]Oid{},
        .change_id = @as([16]u8, @splat(9)),
        .timestamp = 1_700_000_500,
        .tz_offset_min = 0,
        .author = "Remote <remote@example.com>",
        .message = "rewritten root\n",
    };
    const rewritten_oid = try store.writeChange(rewritten);
    const branch = try store.headBranch();
    defer alloc.free(branch);
    try store.updateRef(branch, rewritten_oid);

    try syncColocatedForced(&store, abs, "master", true);
    try testing.expectEqual(@as(usize, 1), try countCommitsFrom(repo, "refs/heads/master"));

    var after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&after, repo, "refs/heads/master"));
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, repo, &after));
    defer c.git_commit_free(commit);
    try testing.expectEqual(@as(c_uint, 0), c.git_commit_parentcount(commit));
}

fn writeChangeWith(
    store: *Store,
    parents: []const Oid,
    path: []const u8,
    content: []const u8,
    msg: []const u8,
    id: u8,
    ts: i64,
) !Oid {
    const blob = try store.writeFileContent(content);
    const entries = [_]object.TreeEntry{.{ .mode = .regular, .path = path, .blob = blob }};
    var sorted = entries;
    std.mem.sort(object.TreeEntry, &sorted, {}, object.Tree.lessThan);
    const tree_oid = try store.writeTree(.{ .entries = &sorted });
    return store.writeChange(.{
        .tree = tree_oid,
        .parents = parents,
        .change_id = @as([16]u8, @splat(id)),
        .timestamp = ts,
        .tz_offset_min = 0,
        .author = "Remote <remote@example.com>",
        .message = msg,
    });
}

test "forced export repairs a chain that was already exported grafted" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    const branch = try store.headBranch();
    defer alloc.free(branch);

    const c1 = try store.readRef(branch);
    const c2 = try writeChangeWith(&store, &[_]Oid{c1}, "second.txt", "second\n", "second\n", 8, 1_700_000_100);
    try store.updateRef(branch, c2);

    try exportHeadTo(&store, abs, "master");
    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(repo, "refs/heads/master"));
    const old_tip = branchTipHex(&store, abs, "master").?;

    const r1 = try writeChangeWith(&store, &[_]Oid{}, "root.txt", "rewritten\n", "rewritten root\n", 9, 1_700_000_500);
    const r2 = try writeChangeWith(&store, &[_]Oid{r1}, "second.txt", "rewritten second\n", "rewritten second\n", 10, 1_700_000_600);
    try store.updateRef(branch, r2);

    try exportHeadTo(&store, abs, "master");
    try testing.expectEqual(@as(usize, 4), try countCommitsFrom(repo, "refs/heads/master"));

    try exportHeadToForced(&store, abs, "master", true);
    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(repo, "refs/heads/master"));

    var tip_oid: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&tip_oid, repo, "refs/heads/master"));
    var tip_commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&tip_commit, repo, &tip_oid));
    defer c.git_commit_free(tip_commit);
    try testing.expectEqual(@as(c_uint, 1), c.git_commit_parentcount(tip_commit));
    var root_commit: ?*c.git_commit = null;
    try check(c.git_commit_parent(&root_commit, tip_commit, 0));
    defer c.git_commit_free(root_commit);
    try testing.expectEqual(@as(c_uint, 0), c.git_commit_parentcount(root_commit));

    switch (lookupGitRef(&store, abs, "master")) {
        .mapped => |o| try testing.expect(o.eql(r2)),
        else => return error.TestUnexpectedResult,
    }
    switch (lookupGitRef(&store, abs, old_tip[0..])) {
        .mapped => |o| try testing.expect(o.eql(c2)),
        else => return error.TestUnexpectedResult,
    }

    try exportHeadTo(&store, abs, "master");
    try testing.expectEqual(@as(usize, 2), try countCommitsFrom(repo, "refs/heads/master"));
    var again: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&again, repo, "refs/heads/master"));
    try testing.expect(c.git_oid_cmp(&again, &tip_oid) == 0);
}

test "rewritten export preserves unchanged ancestor commit ids" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const c1 = try store.readRef(branch);
    const c2 = try writeChangeWith(&store, &[_]Oid{c1}, "second.txt", "second\n", "second\n", 8, 1_700_000_100);
    try store.updateRef(branch, c2);
    try exportHeadTo(&store, abs, "master");

    var map = try Gitmap.load(&store);
    const old_root = map.lookupGit(c1).?;
    map.deinit();

    const rewritten = try writeChangeWith(&store, &[_]Oid{c1}, "second.txt", "rewritten\n", "rewritten\n", 9, 1_700_000_200);
    try store.updateRef(branch, rewritten);
    try exportHeadRewritten(&store, abs, "master");

    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, abs_z.ptr));
    defer c.git_repository_free(repo);

    var tip_oid: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&tip_oid, repo, "refs/heads/master"));
    var tip_commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&tip_commit, repo, &tip_oid));
    defer c.git_commit_free(tip_commit);
    try testing.expect(c.git_oid_cmp(c.git_commit_parent_id(tip_commit, 0), &old_root) == 0);
}

test "pushRemote refuses when the mirror would drop fetched remote commits" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "bare");
    const bare_abs = try tmp.dir.realPathFileAlloc(io, "bare", alloc);
    defer alloc.free(bare_abs);
    const bare_z = try alloc.dupeSentinel(u8, bare_abs, 0);
    defer alloc.free(bare_z);
    var bare_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&bare_repo, bare_z.ptr, 1));
    defer c.git_repository_free(bare_repo);

    const url = try std.fmt.allocPrint(alloc, "file://{s}", .{bare_abs});
    defer alloc.free(url);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try pushRemote(&store, url, "master");

    var pushed: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&pushed, bare_repo, "refs/heads/master"));

    // Someone else lands a commit on the remote between the two pushes.
    const theirs = try commitOnto(bare_repo, "refs/heads/master", "theirs.txt", "theirs\n", "their work\n", &pushed, 1_700_000_200);

    try pushRemote(&store, url, "master");

    var after: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&after, bare_repo, "refs/heads/master"));
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, bare_repo, &after));
    defer c.git_commit_free(commit);
    try testing.expectEqual(@as(c_uint, 1), c.git_commit_parentcount(commit));
    try testing.expect(c.git_oid_cmp(c.git_commit_parent_id(commit, 0), &theirs) == 0);
}

test "fetchRemote picks a differently named remote branch" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "bare");
    const bare_abs = try tmp.dir.realPathFileAlloc(io, "bare", alloc);
    defer alloc.free(bare_abs);
    const bare_z = try alloc.dupeSentinel(u8, bare_abs, 0);
    defer alloc.free(bare_z);
    var bare_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&bare_repo, bare_z.ptr, 1));
    defer c.git_repository_free(bare_repo);
    const seed = try commitInitialMaster(bare_repo, "seed.txt", "seed\n");

    const url = try std.fmt.allocPrint(alloc, "file://{s}", .{bare_abs});
    defer alloc.free(url);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const branch = try store.headBranch();
    defer alloc.free(branch);
    try testing.expectEqualStrings("main", branch);

    const imported = try importRefChange(&store, bare_abs, "master");
    var incoming = try fetchRemoteTip(&store, url, null);
    defer incoming.deinit(alloc);
    try testing.expectEqualStrings("master", incoming.branch);
    try testing.expect(imported.eql(incoming.tip));
    try testing.expect(!store.refExists("sdt-remote"));
    try testing.expect(!store.refExists("main"));

    var name_buf: [128]u8 = undefined;
    var hash_buf: [Oid.len * 2]u8 = undefined;
    const mirror_ref = try std.fmt.bufPrint(&name_buf, "apricot-fetch-git-{s}/.git/refs/heads/master", .{Oid.ofBytes(url).toHex(&hash_buf)});
    try testing.expectError(error.FileNotFound, store.root.access(io, mirror_ref, .{}));

    _ = try commitOnto(bare_repo, "refs/heads/master", "seed.txt", "changed\n", "remote update\n", &seed, 1_700_000_200);
    var fetched = try fetchRemote(&store, url, null, "sdt-remote");
    defer fetched.deinit(alloc);
    const change = try store.readChange(fetched.tip);
    defer object.freeChange(alloc, change);
    try testing.expectEqual(@as(usize, 1), change.parents.len);
    try testing.expect(change.parents[0].eql(incoming.tip));
    try testing.expectEqualStrings("master", fetched.branch);
    try testing.expect(store.refExists("sdt-remote"));
    try testing.expect(!store.refExists("main"));
}

test "fetchRemote names the branches the remote actually has" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "bare");
    const bare_abs = try tmp.dir.realPathFileAlloc(io, "bare", alloc);
    defer alloc.free(bare_abs);
    const bare_z = try alloc.dupeSentinel(u8, bare_abs, 0);
    defer alloc.free(bare_z);
    var bare_repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&bare_repo, bare_z.ptr, 1));
    defer c.git_repository_free(bare_repo);
    _ = try commitInitialMaster(bare_repo, "seed.txt", "seed\n");

    const url = try std.fmt.allocPrint(alloc, "file://{s}", .{bare_abs});
    defer alloc.free(url);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    recordError("");
    try testing.expectError(Error.GitError, fetchRemote(&store, url, "nope", null));
    const msg = lastError();
    try testing.expect(std.mem.indexOf(u8, msg, "nope") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "master") != null);
}

test "fetchRemote surfaces the real error for an unreachable remote" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const missing = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(missing);
    const url = try std.fmt.allocPrint(alloc, "file://{s}/no-such-repo", .{missing});
    defer alloc.free(url);

    recordError("");
    try testing.expectError(Error.GitError, fetchRemote(&store, url, null, null));
    try testing.expect(lastError().len != 0);
}

test "lookupGitRef translates a git revision into an sdt change" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "gitrepo");
    const abs = try tmp.dir.realPathFileAlloc(io, "gitrepo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try buildStoreWithChange(io, alloc, gr_dir);
    defer store.deinit();

    try exportHeadTo(&store, abs, "master");

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const tip = try store.readRef(branch);

    switch (lookupGitRef(&store, abs, "master")) {
        .mapped => |o| try testing.expect(o.eql(tip)),
        else => return error.TestUnexpectedResult,
    }

    // A commit git has but sdt never imported is reported as such, not as a
    // missing ref.
    var master_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&master_tip, repo, "refs/heads/master"));
    const other_tip = try commitOnto(repo, "refs/heads/other", "extra.txt", "extra\n", "git only\n", &master_tip, 1_700_000_300);
    try testing.expectEqual(gitOidHex(&other_tip), (try resolveCommitHex(alloc, abs, "other")).?);
    try testing.expectEqual(gitOidHex(&master_tip), (try resolveCommitHex(alloc, abs, "other~1")).?);
    try testing.expectEqual(@as(?[40]u8, null), try resolveCommitHex(alloc, abs, "other^{tree}"));
    switch (lookupGitRef(&store, abs, "other")) {
        .unmapped => {},
        else => return error.TestUnexpectedResult,
    }

    switch (lookupGitRef(&store, abs, "no-such-ref")) {
        .missing => {},
        else => return error.TestUnexpectedResult,
    }
}

test "importRefChange resolves a tag or a raw sha and moves no sdt ref" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    const abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);

    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);

    const m1 = try commitOnto(repo, "refs/heads/master", "f.txt", "m1\n", "m1\n", null, 1_600_000_001);
    const m2 = try commitOnto(repo, "refs/heads/master", "f.txt", "m2\n", "m2\n", &m1, 1_600_000_002);
    try check(c.git_repository_set_head(repo, "refs/heads/master"));

    var tag_ref: ?*c.git_reference = null;
    try check(c.git_reference_create(&tag_ref, repo, "refs/tags/v1", &m1, 0, null));
    c.git_reference_free(tag_ref);

    try tmp.dir.createDirPath(io, "grrepo");
    var gr_dir = try tmp.dir.openDir(io, "grrepo", .{});
    defer gr_dir.close(io);
    var store = try Store.init(io, alloc, gr_dir);
    defer store.deinit();

    const branch = try store.headBranch();
    defer alloc.free(branch);

    const tagged = try importRefChange(&store, abs, "v1");
    const tc = try store.readChange(tagged);
    defer object.freeChange(alloc, tc);
    try testing.expectEqualStrings("m1\n", tc.message);
    try testing.expect(!store.refExists(branch));

    const hex = gitOidHex(&m2);
    const by_sha = try importRefChange(&store, abs, hex[0..]);
    const sc = try store.readChange(by_sha);
    defer object.freeChange(alloc, sc);
    try testing.expectEqualStrings("m2\n", sc.message);
    try testing.expectEqual(@as(usize, 1), sc.parents.len);
    try testing.expect(sc.parents[0].eql(tagged));
    try testing.expect(!store.refExists(branch));

    const to_tip = try importRefTo(&store, abs, "master", "graded");
    try testing.expect(store.refExists("graded"));
    try testing.expect(to_tip.eql(by_sha));
}

fn openColocatedRepo(alloc: std.mem.Allocator, abs: []const u8) !?*c.git_repository {
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_open(&repo, abs_z.ptr));
    return repo;
}

fn gitHeadTip(repo: ?*c.git_repository) !c.git_oid {
    var head_ref: ?*c.git_reference = null;
    try check(c.git_repository_head(&head_ref, repo));
    defer c.git_reference_free(head_ref);
    var tip: c.git_oid = undefined;
    _ = c.git_oid_cpy(&tip, c.git_reference_target(head_ref));
    return tip;
}

fn gitHeadRefName(repo: ?*c.git_repository, buf: []u8) ![]const u8 {
    var head_ref: ?*c.git_reference = null;
    try check(c.git_reference_lookup(&head_ref, repo, "HEAD"));
    defer c.git_reference_free(head_ref);
    const target = std.mem.span(c.git_reference_symbolic_target(head_ref));
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return buf[0..n];
}

test "a commit made through git on the colocated branch becomes an sdt change" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var dir = try tmp.dir.openDir(io, "repo", .{});
    defer dir.close(io);
    var store = try buildStoreWithChange(io, alloc, dir);
    defer store.deinit();
    const abs = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    defer alloc.free(abs);
    try syncColocated(&store, abs);

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const before = try store.readRef(branch);

    const repo = try openColocatedRepo(alloc, abs);
    defer c.git_repository_free(repo);
    var parent = try gitHeadTip(repo);
    var ref_buf: [256]u8 = undefined;
    const head_name = try gitHeadRefName(repo, &ref_buf);
    const head_z = try alloc.dupeSentinel(u8, head_name, 0);
    defer alloc.free(head_z);
    const app = try commitOnto(repo, head_z.ptr, "app.txt", "from the app\n", "app: add app.txt\n", &parent, 1_700_000_100);

    const r = try absorbColocated(&store, abs, null);
    try testing.expectEqual(@as(usize, 1), r.commits);
    try testing.expectEqual(@as(usize, 1), r.branches);
    try testing.expectEqualStrings(branch, r.branch());
    try testing.expect(!r.followed);

    const after = try store.readRef(branch);
    try testing.expect(!after.eql(before));
    const change = try store.readChange(after);
    defer object.freeChange(alloc, change);
    try testing.expectEqualStrings("app: add app.txt\n", change.message);
    try testing.expectEqual(@as(usize, 1), change.parents.len);
    try testing.expect(change.parents[0].eql(before));

    const again = try absorbColocated(&store, abs, null);
    try testing.expectEqual(@as(usize, 0), again.commits);
    try testing.expectEqual(@as(usize, 0), again.branches);
    try testing.expectEqual(@as(usize, 0), again.diverged);

    const next = try writeChangeWith(&store, &.{after}, "sdt.txt", "from sdt\n", "sdt: after the app\n", 9, 1_700_000_200);
    try store.updateRef(branch, next);
    try syncColocated(&store, abs);

    const tip = try gitHeadTip(repo);
    var commit: ?*c.git_commit = null;
    try check(c.git_commit_lookup(&commit, repo, &tip));
    defer c.git_commit_free(commit);
    try testing.expectEqualStrings("sdt: after the app\n", std.mem.span(c.git_commit_message(commit)));
    try testing.expectEqual(@as(c_uint, 1), c.git_commit_parentcount(commit));
    try testing.expect(c.git_oid_equal(c.git_commit_parent_id(commit, 0), &app) != 0);
}

test "a branch checked out through git moves sdt HEAD only after git moved it" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var dir = try tmp.dir.openDir(io, "repo", .{});
    defer dir.close(io);
    var store = try buildStoreWithChange(io, alloc, dir);
    defer store.deinit();
    const abs = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    defer alloc.free(abs);
    try syncColocated(&store, abs);

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const tip_sdt = try store.readRef(branch);

    const repo = try openColocatedRepo(alloc, abs);
    defer c.git_repository_free(repo);
    var tip = try gitHeadTip(repo);
    var topic: ?*c.git_reference = null;
    try check(c.git_reference_create(&topic, repo, "refs/heads/topic", &tip, 0, null));
    c.git_reference_free(topic);
    try check(c.git_repository_set_head(repo, "refs/heads/topic"));

    const first = try absorbColocated(&store, abs, null);
    try testing.expect(!first.followed);
    try testing.expectEqual(@as(usize, 1), first.branches);
    try testing.expect(store.refExists("topic"));
    try testing.expect((try store.readRef("topic")).eql(tip_sdt));
    const still = try store.headBranch();
    defer alloc.free(still);
    try testing.expectEqualStrings(branch, still);

    const second = try absorbColocated(&store, abs, branch);
    try testing.expect(second.followed);
    try testing.expectEqualStrings("topic", second.head());
    const now = try store.headBranch();
    defer alloc.free(now);
    try testing.expectEqualStrings("topic", now);
}

test "a git branch that diverged from sdt is left alone" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var dir = try tmp.dir.openDir(io, "repo", .{});
    defer dir.close(io);
    var store = try buildStoreWithChange(io, alloc, dir);
    defer store.deinit();
    const abs = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    defer alloc.free(abs);
    try syncColocated(&store, abs);

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const shared = try store.readRef(branch);
    const ahead = try writeChangeWith(&store, &.{shared}, "sdt.txt", "sdt only\n", "sdt only\n", 5, 1_700_000_150);
    try store.updateRef(branch, ahead);

    const repo = try openColocatedRepo(alloc, abs);
    defer c.git_repository_free(repo);
    var parent = try gitHeadTip(repo);
    var ref_buf: [256]u8 = undefined;
    const head_name = try gitHeadRefName(repo, &ref_buf);
    const head_z = try alloc.dupeSentinel(u8, head_name, 0);
    defer alloc.free(head_z);
    _ = try commitOnto(repo, head_z.ptr, "app.txt", "app only\n", "app only\n", &parent, 1_700_000_160);

    const r = try absorbColocated(&store, abs, null);
    try testing.expectEqual(@as(usize, 0), r.commits);
    try testing.expectEqual(@as(usize, 1), r.diverged);
    try testing.expect((try store.readRef(branch)).eql(ahead));
}

test "absorbIfChanged does the work once per git-side change" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var dir = try tmp.dir.openDir(io, "repo", .{});
    defer dir.close(io);
    var store = try buildStoreWithChange(io, alloc, dir);
    defer store.deinit();
    const abs = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    defer alloc.free(abs);
    try syncColocated(&store, abs);
    var work = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer work.close(io);

    try testing.expect((try absorbIfChanged(&store, work, abs)) != null);
    try testing.expect((try absorbIfChanged(&store, work, abs)) == null);

    const repo = try openColocatedRepo(alloc, abs);
    defer c.git_repository_free(repo);
    var parent = try gitHeadTip(repo);
    var ref_buf: [256]u8 = undefined;
    const head_name = try gitHeadRefName(repo, &ref_buf);
    const head_z = try alloc.dupeSentinel(u8, head_name, 0);
    defer alloc.free(head_z);
    _ = try commitOnto(repo, head_z.ptr, "app.txt", "from the app\n", "app commit\n", &parent, 1_700_000_100);

    const r = (try absorbIfChanged(&store, work, abs)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), r.commits);
    try testing.expect((try absorbIfChanged(&store, work, abs)) == null);
}

test "pointColocatedHead moves git HEAD with sdt, exporting a branch git lacks" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    var dir = try tmp.dir.openDir(io, "repo", .{});
    defer dir.close(io);
    var store = try buildStoreWithChange(io, alloc, dir);
    defer store.deinit();
    const abs = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    defer alloc.free(abs);
    try syncColocated(&store, abs);

    const branch = try store.headBranch();
    defer alloc.free(branch);
    const tip = try store.readRef(branch);
    try store.updateRef("feature", tip);
    try store.setHeadBranch("feature");
    try pointColocatedHead(&store, abs, "feature");

    const repo = try openColocatedRepo(alloc, abs);
    defer c.git_repository_free(repo);
    var ref_buf: [256]u8 = undefined;
    try testing.expectEqualStrings("refs/heads/feature", try gitHeadRefName(repo, &ref_buf));
    var feature_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&feature_tip, repo, "refs/heads/feature"));
    var main_buf: [512]u8 = undefined;
    const main_ref = try std.mem.printSentinel(&main_buf, "refs/heads/{s}", .{branch}, 0);
    var main_tip: c.git_oid = undefined;
    try check(c.git_reference_name_to_id(&main_tip, repo, main_ref.ptr));
    try testing.expect(c.git_oid_equal(&feature_tip, &main_tip) != 0);

    try store.setHeadBranch(branch);
    try pointColocatedHead(&store, abs, branch);
    try testing.expectEqualStrings(main_ref, try gitHeadRefName(repo, &ref_buf));
}

test "a git branch under another name stays paired with the sdt branch it mirrors" {
    ensureInit();
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const abs = try tmp.dir.realPathFileAlloc(io, "repo", alloc);
    defer alloc.free(abs);
    const abs_z = try alloc.dupeSentinel(u8, abs, 0);
    defer alloc.free(abs_z);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, abs_z.ptr, 0));
    defer c.git_repository_free(repo);
    _ = try commitOnto(repo, "refs/heads/master", "seed.txt", "seed\n", "seed master\n", null, 1_600_000_000);
    try check(c.git_repository_set_head(repo, "refs/heads/master"));

    var dir = try tmp.dir.openDir(io, "repo", .{});
    defer dir.close(io);
    var store = try buildStoreWithChange(io, alloc, dir);
    defer store.deinit();
    const branch = try store.headBranch();
    defer alloc.free(branch);
    try testing.expect(!std.mem.eql(u8, branch, "master"));
    try syncColocated(&store, abs);
    const mirrored = try store.readRef(branch);

    var parent = try gitHeadTip(repo);
    _ = try commitOnto(repo, "refs/heads/master", "app.txt", "from the app\n", "app on master\n", &parent, 1_700_000_100);

    const r = try absorbColocated(&store, abs, "master");
    try testing.expectEqual(@as(usize, 1), r.commits);
    try testing.expectEqualStrings(branch, r.branch());
    try testing.expect(!r.followed);
    try testing.expect(!store.refExists("master"));
    const after = try store.readRef(branch);
    try testing.expect(!after.eql(mirrored));
    const change = try store.readChange(after);
    defer object.freeChange(alloc, change);
    try testing.expect(change.parents[0].eql(mirrored));
}

test "the facade fingerprint moves when git moves a ref" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/refs/heads/main", .data = "aaaa\n" });
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    var work = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer work.close(io);

    const a = facadeFingerprint(&store, work) orelse return error.TestUnexpectedResult;
    const a2 = facadeFingerprint(&store, work) orelse return error.TestUnexpectedResult;
    try testing.expect(a.eql(a2));

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/refs/heads/main", .data = "bbbb\n" });
    const b = facadeFingerprint(&store, work) orelse return error.TestUnexpectedResult;
    try testing.expect(!a.eql(b));

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/topic\n" });
    const d = facadeFingerprint(&store, work) orelse return error.TestUnexpectedResult;
    try testing.expect(!b.eql(d));

    try tmp.dir.createDirPath(io, "bare");
    var bare = try tmp.dir.openDir(io, "bare", .{ .iterate = true });
    defer bare.close(io);
    try testing.expect(facadeFingerprint(&store, bare) == null);
}
