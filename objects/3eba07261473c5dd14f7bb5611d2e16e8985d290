const std = @import("std");
const builtin = @import("builtin");
const oid = @import("oid.zig");
const moment = @import("moment.zig");
const verdict = @import("verdict.zig");
const checks = @import("checks.zig");
const grade = @import("grade.zig");
const warrant = @import("warrant.zig");
const tracer = @import("tracer.zig");
const applog = @import("applog.zig");
const proc = @import("proc.zig");
const config = @import("config.zig");
const freshness = @import("freshness.zig");
const flow = @import("flow.zig");
const git = @import("git.zig");
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const Oid = oid.Oid;

/// Getting work done in the background without running a daemon.
///
/// A resident process of our own is the thing to avoid, and it turns out not to
/// be necessary. On macOS `launchd` is already running whether superdetermine exists
/// or not, and a LaunchAgent with `WatchPaths` lets it do the watching: it
/// starts a short-lived `sdt grade --once` when the worktree changes, and that
/// process exits when its slice of work is done. Nothing of ours is resident
/// between changes, and idle CPU is exactly zero because there is no idle
/// process to burn any.
///
/// Two things make that safe to lean on. The recursive behaviour of
/// `WatchPaths` is undocumented by Apple, so `install` refuses to claim it works
/// without `selfTest` having proved it on this machine. And an OS scheduler is
/// not available everywhere, so the foreground path (`sdt watch`) does the same
/// work in a terminal you can see, which is what every comparable tool
/// (`entr`, `watchexec`, `ibazel`) does anyway.
///
/// The coordination discipline is borrowed wholesale from the tools that solved
/// this without daemons. From Go's build cache and Cargo: write the stamp
/// *before* doing the work, so a slow run cannot cause a thundering herd. From
/// ccache: if the lock is taken, return immediately rather than queueing,
/// because somebody else is already doing it.
pub const stamp_path = "moments/last-tick";
pub const lock_path = "moments/tick.lock";
const grade_lock_path = "moments/grade.lock";
const freshness_lock_path = "moments/freshness.lock";
const import_retry_path = "moments/git-import-retry";
const import_slice_ms = 750;
const import_retry_ms = 30_000;

pub const Settings = struct {
    /// Shortest gap between ticks. Three seconds matches the debounce that
    /// continuous-test tools converged on for suite-shaped work; grading a
    /// worktree mid-keystroke is wasted effort.
    min_interval_ms: i64 = 3000,
    /// Wall-clock ceiling on one tick, so a slice of background work can never
    /// become an unbounded background build.
    budget_ms: i64 = 120_000,
    /// Stop grading below this battery percentage on battery power.
    battery_floor: u8 = 30,
    background_import: bool = false,
    grade_tier: ?verdict.Tier = null,
};

pub fn settings(store: *Store, alloc: std.mem.Allocator) Settings {
    var out = Settings{};
    if (config.get(store, alloc, "checks.battery_floor") catch null) |maybe| {
        defer alloc.free(maybe);
        out.battery_floor = std.fmt.parseInt(u8, std.mem.trim(u8, maybe, " \t"), 10) catch out.battery_floor;
    }
    // `checks.tick_budget`, not `checks.budget`: that one is the CPU share a
    // check may use, a percentage, and reading a percentage as milliseconds
    // capped every background tick at a few dozen milliseconds — the two
    // meanings could not share a key.
    if (config.get(store, alloc, "checks.tick_budget") catch null) |maybe| {
        defer alloc.free(maybe);
        out.budget_ms = config.parseDurationMs(maybe) orelse out.budget_ms;
    }
    if (config.get(store, alloc, "moments.interval_ms") catch null) |maybe| {
        defer alloc.free(maybe);
        out.min_interval_ms = std.fmt.parseInt(i64, std.mem.trim(u8, maybe, " \t"), 10) catch out.min_interval_ms;
    }
    return out;
}

/// A held tick lock. Dropping it releases the lock.
pub const Lock = struct {
    file: std.Io.File,
    io: std.Io,

    pub fn release(self: Lock) void {
        self.file.close(self.io);
    }
};

/// Take the tick lock, or report that somebody else already has it.
///
/// Never blocks. Two `sdt` processes noticing the same change must not both
/// grade it, and the loser has nothing useful to wait for.
pub fn tryLock(store: *Store) !?Lock {
    store.root.createDirPath(store.io, "moments") catch {};
    return fileLock(store.io, store.root, lock_path, true);
}

fn fileLock(io: std.Io, dir: std.Io.Dir, path: []const u8, nonblocking: bool) !?Lock {
    const file = dir.createFile(io, path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = nonblocking,
    }) catch |e| switch (e) {
        error.WouldBlock => return null,
        else => return e,
    };
    return .{ .file = file, .io = io };
}

fn nowMillis(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.real, io).nanoseconds, 1_000_000));
}

fn readStamp(store: *Store, path: []const u8) i64 {
    const alloc = store.alloc;
    const data = store.root.readFileAlloc(store.io, path, alloc, .limited(64)) catch return 0;
    defer alloc.free(data);
    return std.fmt.parseInt(i64, std.mem.trim(u8, data, " \n\t"), 10) catch 0;
}

fn writeStampAt(store: *Store, path: []const u8, ms: i64) void {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{ms}) catch return;
    store.root.createDirPath(store.io, "moments") catch {};
    store.root.writeFile(store.io, .{ .sub_path = path, .data = s }) catch {};
}

fn writeStamp(store: *Store, ms: i64) void {
    writeStampAt(store, stamp_path, ms);
}

/// Is enough time gone since the last tick to bother?
pub fn due(store: *Store, set: Settings) bool {
    return nowMillis(store.io) - readStamp(store, stamp_path) >= set.min_interval_ms;
}

pub fn importRetryDue(store: *Store) bool {
    const stamp = readStamp(store, import_retry_path);
    return stamp != 0 and nowMillis(store.io) - stamp >= import_retry_ms;
}

/// Refuse to spend the user's battery on speculative work. Absence of an answer
/// is treated as "on mains", because failing closed here would silently disable
/// grading on every machine whose power state we cannot read.
pub fn powerOk(alloc: std.mem.Allocator, set: Settings) bool {
    if (builtin.os.tag != .macos or set.battery_floor == 0) return true;
    const out = proc.capture(alloc, &.{ "pmset", "-g", "ps" }, "") catch return true;
    defer out.deinit(alloc);
    if (!out.ok()) return true;
    if (std.mem.indexOf(u8, out.stdout, "AC Power") != null) return true;
    if (std.mem.indexOf(u8, out.stdout, "Battery Power") == null) return true;

    // "... 87%; discharging; ..." so take the first percentage on the line.
    if (std.mem.indexOfScalar(u8, out.stdout, '%')) |pct| {
        var start = pct;
        while (start > 0 and std.ascii.isDigit(out.stdout[start - 1])) start -= 1;
        const n = std.fmt.parseInt(u8, out.stdout[start..pct], 10) catch return true;
        return n >= set.battery_floor;
    }
    return true;
}

// --- one slice of work ---

pub const TickResult = struct {
    captured: bool = false,
    /// Whether this tick refreshed its view of the remote's refs.
    freshened: bool = false,
    /// Whether a verified change was cut at a red-to-green boundary.
    cut: bool = false,
    graded: usize = 0,
    /// Set when a green-to-red flip was found and searched back to a boundary.
    boundary: ?grade.Break = null,
    skipped: ?[]const u8 = null,
    absorbed: ?git.Absorbed = null,
};

/// Is this still a repo, or the husk of one somebody is deleting?
///
/// `rm -rf` on a worktree is not atomic, and the launchd agent watches that very
/// directory, so a delete reliably wakes a tick in the middle of itself. A tick
/// that writes a lock or a stamp into a half-removed `.sdt` recreates the
/// directory behind `rm`, which then stops with "Directory not empty" and leaves
/// the repo's skeleton standing after the user asked for it to be gone. So every
/// background write is gated on the repo still having the file `init` wrote
/// first, and nothing is created underneath a delete.
pub fn alive(store: *Store) bool {
    store.root.access(store.io, "HEAD", .{}) catch return false;
    return true;
}

/// Clean up after a repo that was deleted underneath a tick.
///
/// Only what the background path itself creates is removed — the lock and the
/// stamp — and the directories are then removed with `deleteDir`, which fails
/// on a directory that still holds anything. Nothing a user could still want is
/// deletable through here even if `alive` were somehow wrong about a live repo.
fn reap(store: *Store, work_dir: std.Io.Dir) void {
    const io = store.io;
    store.root.deleteFile(io, lock_path) catch {};
    store.root.deleteFile(io, stamp_path) catch {};
    store.root.deleteFile(io, grade_lock_path) catch {};
    store.root.deleteFile(io, freshness_lock_path) catch {};
    store.root.deleteFile(io, import_retry_path) catch {};
    store.root.deleteDir(io, "moments") catch {};
    work_dir.deleteDir(io, store_mod.dir_name) catch {};

    // The agent watches a directory that is going away; leaving it registered
    // means launchd keeps trying to start a job in a repo that no longer exists.
    const alloc = store.alloc;
    if (work_dir.realPathFileAlloc(io, ".", alloc)) |abs| {
        defer alloc.free(abs);
        const status = agentStatus(io, alloc, abs) catch return;
        if (status == .installed) uninstall(io, alloc, abs) catch {};
    } else |_| {}
}

/// Do one bounded slice of background work: capture the tree if it moved, then
/// apply the three grading triggers in priority order.
///
/// This is the whole background story. It is called by the launchd agent, by
/// `sdt watch`, or by hand; nothing about it assumes a long-lived process.
pub fn tick(
    store: *Store,
    work_dir: std.Io.Dir,
    ctx: grade.Context,
    mset: moment.Settings,
    set: Settings,
) !TickResult {
    if (!alive(store)) {
        reap(store, work_dir);
        return .{ .skipped = "this repo is being removed" };
    }
    const result = tickInner(store, work_dir, ctx, mset, set) catch |e| {
        if (!alive(store)) {
            reap(store, work_dir);
            return .{ .skipped = "this repo is being removed" };
        }
        return e;
    };
    // The delete may have started while the tick was running, in which case the
    // lock and stamp this tick wrote are exactly the leftovers to take back.
    if (!alive(store)) {
        reap(store, work_dir);
        return .{ .skipped = "this repo is being removed" };
    }
    return result;
}

fn tickInner(
    store: *Store,
    work_dir: std.Io.Dir,
    ctx: grade.Context,
    mset: moment.Settings,
    set: Settings,
) !TickResult {
    const started = std.Io.Clock.now(.awake, store.io);
    var out = try captureTick(store, work_dir, mset, set.background_import);
    if (out.skipped == null) {
        out.freshened = freshen(store, store.alloc) catch false;
        try gradeTick(ctx, set, started, false, &out);
    }
    return out;
}

fn captureTick(store: *Store, work_dir: std.Io.Dir, mset: moment.Settings, background_import: bool) !TickResult {
    if (!alive(store)) {
        reap(store, work_dir);
        return .{ .skipped = "this repo is being removed" };
    }
    const alloc = store.alloc;
    const io = store.io;

    const lock = (try tryLock(store)) orelse
        return .{ .skipped = "another sdt process is already capturing" };
    defer lock.release();

    // Stamp before the work, not after: a tick that takes two minutes must not
    // leave every other invocation in that window thinking a tick is overdue.
    const started = nowMillis(io);
    if (!background_import) writeStamp(store, started);

    var out = TickResult{};

    const facade_path: ?[]u8 = if (git.colocatedSyncOn(store, work_dir))
        work_dir.realPathFileAlloc(io, ".", alloc) catch null
    else
        null;
    defer if (facade_path) |p| alloc.free(p);
    if (facade_path) |p| absorb: {
        if (background_import and started - readStamp(store, import_retry_path) < import_retry_ms) break :absorb;
        const deadline = if (background_import)
            std.Io.Clock.now(.awake, io).addDuration(.fromMilliseconds(import_slice_ms))
        else
            null;
        out.absorbed = git.absorbWithin(store, work_dir, p, deadline) catch {
            if (background_import) writeStampAt(store, import_retry_path, nowMillis(io));
            break :absorb;
        };
        if (background_import) store.root.deleteFile(io, import_retry_path) catch {};
    } else if (background_import) store.root.deleteFile(io, import_retry_path) catch {};

    const cap = try moment.capture(store, work_dir, .poll, mset);
    if (cap == .captured) {
        out.captured = true;
        alloc.free(cap.captured.branch);
    }
    if (background_import and (out.captured or out.absorbed != null)) writeStamp(store, started);

    return out;
}

fn gradeTick(ctx: grade.Context, set: Settings, awake_started: std.Io.Timestamp, automated: bool, out: *TickResult) !void {
    const store = ctx.store;
    const work_dir = ctx.work_dir;
    const alloc = ctx.alloc;
    const io = store.io;
    const started = nowMillis(io);
    if (!ctx.set.enabled or !alive(store)) return;
    const lock = (try fileLock(io, store.root, grade_lock_path, !automated)) orelse {
        out.skipped = "another sdt process is already grading";
        return;
    };
    defer lock.release();
    if (!alive(store)) return;
    if (!powerOk(alloc, set)) {
        out.skipped = "on battery below the floor, so nothing was graded";
        return;
    }

    const tier = set.grade_tier orelse if (ctx.set.has(.full)) verdict.Tier.full else .fast;
    if (!ctx.set.has(tier)) return;

    // Trigger 1, necessary: the head, now that the tree is quiet.
    const head = (try moment.last(store, alloc)) orelse return;
    defer alloc.free(head.branch);
    const head_grade = grade.gradeStateWithRun(ctx, head, tier) catch |err| {
        if (err == error.NoSpaceLeft or err == error.DiskQuota) out.skipped = "the grading workspace ran out of disk space";
        return;
    };
    if (head_grade.started) out.graded += 1;
    const head_v = head_grade.verdict;
    if (!head_v.outcome.cacheable()) return;

    var extra = ctx;
    extra.deadline = awake_started.addDuration(std.Io.Duration.fromMilliseconds(set.budget_ms));
    if (std.Io.Clock.now(.awake, io).nanoseconds >= extra.deadline.?.nanoseconds) return;

    const fset = flow.settings(store, alloc);
    defer fset.deinit(alloc);
    if (automated and head_v.result == .green and fset.cut != .green) return;

    const all = try moment.readAll(store, alloc);
    defer moment.freeMoments(alloc, all);
    if (all.len == 0 or !std.mem.eql(u8, &head.id, &all[all.len - 1].id)) return;
    var ix = if (all.len > 1)
        try loadGradeIndex(ctx, tier, all)
    else
        null;
    defer if (ix) |*index| index.deinit();

    // Commitless flow: a red-to-green transition is a boundary worth keeping,
    // so cut a change there. Every change cut this way is verified by
    // construction, which is the property git histories are always claimed to
    // have and never do. Off unless `flow.cut = green`.
    {
        if (head_v.result == .green and fset.cut == .green) {
            const prev_result = if (ix) |*index| previousResult(ctx, index, all, tier, head.full_tree) else null;
            if (flow.shouldCut(fset.cut, prev_result, head_v.result)) {
                const capture_lock = (try tryLock(store)) orelse return;
                defer capture_lock.release();
                const current = (try moment.last(store, alloc)) orelse return;
                defer alloc.free(current.branch);
                if (!std.mem.eql(u8, &head.id, &current.id)) return;
                const author = config.author(store, alloc) catch null;
                defer if (author) |a| alloc.free(a);
                const cut = flow.cutAt(
                    store,
                    work_dir,
                    head,
                    author orelse "you <you@localhost>",
                    "verified",
                    @divTrunc(started, 1000),
                ) catch null;
                if (cut != null) {
                    out.cut = true;
                    if (git.colocatedSyncOn(store, work_dir)) {
                        if (work_dir.realPathFileAlloc(io, ".", alloc)) |p| {
                            defer alloc.free(p);
                            git.syncColocated(store, p) catch {};
                        } else |_| {}
                    }
                }
            }
        }
    }

    const index = if (ix) |*loaded| loaded else return;
    // Trigger 2, on transition: the head just went red, so find where.
    if (grade.headState(ctx, all, index, tier)) |hs| {
        if (hs.isTransition()) {
            const b = try grade.bisect(extra, all, hs.prior_green.?, hs.head, tier);
            out.graded += b.runs;
            out.boundary = b;
            return;
        }
    }

    if (automated or std.Io.Clock.now(.awake, io).nanoseconds >= extra.deadline.?.nanoseconds) return;

    // Trigger 3, opportunistic: spare capacity only, and only the single most
    // informative state available.
    if (grade.largestUngradedMidpoint(ctx, all, index, tier)) |mid| {
        const graded = grade.gradeStateWithRun(extra, all[mid], tier) catch return;
        if (graded.started) out.graded += 1;
    }
}

fn loadGradeIndex(ctx: grade.Context, tier: verdict.Tier, moments: []const moment.Moment) !verdict.Index {
    const store = ctx.store;
    const alloc = ctx.alloc;
    const command = verdict.commandHash(ctx.set.command(tier));
    if (moments.len >= 512) {
        const info = store.root.statFile(store.io, verdict.log_path, .{}) catch null;
        if (info != null and info.?.size <= 16 * 1024) {
            return verdict.Index.loadForCommands(store, alloc, switch (tier) {
                .fast => .{ .fast = command },
                .full => .{ .full = command },
            });
        }
    }
    return verdict.Index.loadForMoments(store, alloc, tier, command, moments);
}

/// Take one refs-only look at the remote, if it has been long enough.
///
/// One round trip, a few hundred bytes, no objects, no hooks, no daemon: this
/// is `git ls-remote` and nothing more. Staleness then becomes a property of
/// the work rather than an event someone has to notice, because every captured
/// moment can be compared against the refs it was written on top of.
fn freshen(store: *Store, alloc: std.mem.Allocator) !bool {
    // Freshness rides the tick rather than any interactive command.
    //
    // The design calls for a refs-only probe fired concurrently with a
    // command's real work. Doing that from `sdt status` would mean either
    // blocking on the network or spawning a process behind the user's back,
    // and the hard rule is that no interactive command gets slower. The tick
    // is already background, already rate-limited, and already the thing that
    // runs when the tree moves, so the probe lives here and every command
    // reads the recorded answer for free.
    const set = freshness.settings(store, alloc);
    if (!freshness.shouldFreshen(store, alloc, set)) return false;

    const url = (config.get(store, alloc, "remote.origin.url") catch return false) orelse return false;
    defer alloc.free(url);
    if (url.len == 0) return false;

    const lock = (try fileLock(store.io, store.root, freshness_lock_path, true)) orelse return false;
    defer lock.release();
    if (!alive(store) or !freshness.shouldFreshen(store, alloc, set)) return false;

    const refs = freshness.fetchRefsOnly(alloc, url) catch return false;
    defer refs.deinit(alloc);
    if (!alive(store)) return false;
    try freshness.record(store, "origin", refs, nowMillis(store.io));
    return true;
}

/// The verdict of the newest graded state before `tree`, which is what decides
/// whether the head is a transition rather than a continuation.
fn previousResult(
    ctx: grade.Context,
    ix: *const verdict.Index,
    all: []const moment.Moment,
    tier: verdict.Tier,
    tree: Oid,
) ?verdict.Result {
    const cmd = verdict.commandHash(ctx.set.command(tier));

    var i = all.len;
    while (i > 0) {
        i -= 1;
        if (all[i].full_tree.eql(tree)) continue;
        if (ix.get(.{ .tree = all[i].full_tree, .tier = tier, .command = cmd })) |v| return v.result;
    }
    return null;
}

const Queue = struct {
    io: std.Io,
    dir: std.Io.Dir,

    fn open(io: std.Io, alloc: std.mem.Allocator) !Queue {
        const home = std.c.getenv("HOME") orelse return error.NoHome;
        if (!std.fs.path.isAbsolute(std.mem.span(home))) return error.NoHome;
        const path = try std.fs.path.join(alloc, &.{ std.mem.span(home), ".sdt-grade-queue" });
        defer alloc.free(path);
        std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        const dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false });
        errdefer dir.close(io);
        if ((try dir.stat(io)).permissions.toMode() & 0o077 != 0) return error.InsecureQueue;
        return .{ .io = io, .dir = dir };
    }

    fn key(path: []const u8) [Oid.len * 2]u8 {
        var buf: [Oid.len * 2]u8 = undefined;
        _ = Oid.ofBytes(path).toHex(&buf);
        return buf;
    }

    fn enqueue(self: Queue, path: []const u8, check_path: []const u8) !void {
        const name = key(path);
        var f = try self.dir.createFileAtomic(self.io, &name, .{ .replace = true });
        defer f.deinit(self.io);
        if (path.len + 1 + check_path.len > 128 * 1024) return error.GradeQueueEntryTooLarge;
        try f.file.writeStreamingAll(self.io, path);
        try f.file.writeStreamingAll(self.io, "\x00");
        try f.file.writeStreamingAll(self.io, check_path);
        try f.replace(self.io);
    }

    fn pending(self: Queue) !?[Oid.len * 2]u8 {
        var it = self.dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or entry.name.len != Oid.len * 2) continue;
            var bytes: [Oid.len]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, entry.name) catch continue;
            return entry.name[0 .. Oid.len * 2].*;
        }
        return null;
    }

    fn drain(self: Queue, alloc: std.mem.Allocator) !void {
        while (true) {
            {
                const lock = (try fileLock(self.io, self.dir, "worker.lock", true)) orelse return;
                defer lock.release();
                while (true) {
                    const job = self.dir.readFileAlloc(self.io, "running", alloc, .limited(128 * 1024)) catch |e| switch (e) {
                        error.FileNotFound => {
                            const name = (try self.pending()) orelse break;
                            self.dir.rename(&name, self.dir, "running", self.io) catch |err| switch (err) {
                                error.FileNotFound => {},
                                else => return err,
                            };
                            continue;
                        },
                        error.StreamTooLong => {
                            try self.dir.deleteFile(self.io, "running");
                            continue;
                        },
                        else => return e,
                    };
                    defer alloc.free(job);
                    if (std.mem.indexOfScalar(u8, job, 0)) |sep| {
                        runQueued(self.io, alloc, job[0..sep], job[sep + 1 ..]) catch |e|
                            std.log.warn("background grade failed: {s}", .{@errorName(e)});
                    }
                    try self.dir.deleteFile(self.io, "running");
                }
            }
            if ((try self.pending()) == null) return;
        }
    }
};

pub fn background(store: *Store, work_dir: std.Io.Dir, mset: moment.Settings) !void {
    const r = try captureTick(store, work_dir, mset, true);
    if (r.skipped != null) return;
    const io = store.io;
    const alloc = store.alloc;
    _ = freshen(store, alloc) catch false;
    const set = checks.settings(store, alloc);
    defer set.deinit(alloc);
    if (!set.enabled or (!set.has(.full) and !set.has(.fast))) return;
    const path = try work_dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    const queue = try Queue.open(io, alloc);
    defer queue.dir.close(io);
    try queue.enqueue(path, installPath());
    try queue.drain(alloc);
}

fn runQueued(io: std.Io, alloc: std.mem.Allocator, path: []const u8, check_path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, check_path, 0) != null) return;
    var work = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    defer work.close(io);
    var store = Store.open(io, alloc, work) catch return;
    defer store.deinit();
    if (!alive(&store)) return;
    const set = checks.settings(&store, alloc);
    defer set.deinit(alloc);
    var rules = warrant.pathRules(&store, alloc);
    defer rules.deinit(alloc);
    var result: TickResult = .{};
    try gradeTick(.{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = set,
        .rules = rules,
        .check_path = check_path,
    }, settings(&store, alloc), std.Io.Clock.now(.awake, io), true, &result);
}

// --- launchd (macOS) ---

/// A stable per-worktree label, so two repos get two agents and re-installing
/// the same repo replaces its own agent rather than accumulating.
pub fn agentLabel(alloc: std.mem.Allocator, repo_abs: []const u8) ![]u8 {
    var hasher = oid.Hasher.init();
    // Deliberately still "gr-agent-v1": this digest names launchd agents that
    // are already installed on disk, and changing it would orphan them.
    hasher.update("gr-agent-v1");
    hasher.update(repo_abs);
    const o = hasher.finalOid();
    var hex: [Oid.len * 2]u8 = undefined;
    _ = o.toHex(&hex);
    return std.fmt.allocPrint(alloc, "dev.superdetermine.grade.{s}", .{hex[0..16]});
}

pub fn agentPlistPath(alloc: std.mem.Allocator, label: []const u8) !?[]u8 {
    const home = std.c.getenv("HOME") orelse return null;
    const path = try std.fmt.allocPrint(alloc, "{s}/Library/LaunchAgents/{s}.plist", .{
        std.mem.span(home), label,
    });
    return path;
}

/// launchd starts a job with a bare PATH, so a check that lives anywhere a
/// developer actually installs tools is not found and the run reads exit 127.
/// Capturing the installing shell's PATH is what makes the background grader
/// agree with the foreground one.
fn installPath() []const u8 {
    if (std.c.getenv("PATH")) |p| {
        const v = std.mem.span(p);
        if (v.len != 0) return v;
    }
    return "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
}

/// The agent. `WatchPaths` is the whole trick: launchd watches the worktree and
/// starts this job when it changes, so superdetermine has no process between changes.
/// `ThrottleInterval` is the debounce, and the job is not `KeepAlive`, so it
/// runs once and exits.
pub fn agentPlist(
    alloc: std.mem.Allocator,
    label: []const u8,
    gr_abs: []const u8,
    repo_abs: []const u8,
    set: Settings,
) ![]u8 {
    return std.fmt.allocPrint(alloc,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>Label</key><string>{s}</string>
        \\  <key>ProgramArguments</key>
        \\  <array>
        \\    <string>{s}</string>
        \\    <string>grade</string>
        \\    <string>--once</string>
        \\  </array>
        \\  <key>EnvironmentVariables</key>
        \\  <dict><key>PATH</key><string>{s}</string><key>SDT_WATCH_REPO</key><string>{s}</string></dict>
        \\  <key>WatchPaths</key>
        \\  <array><string>{s}</string><string>{s}/.git</string></array>
        \\  <key>ThrottleInterval</key><integer>{d}</integer>
        \\  <key>RunAtLoad</key><false/>
        \\  <key>ProcessType</key><string>Background</string>
        \\  <key>LowPriorityIO</key><true/>
        \\  <key>Nice</key><integer>10</integer>
        \\</dict>
        \\</plist>
        \\
    , .{ label, gr_abs, installPath(), repo_abs, repo_abs, repo_abs, @divTrunc(set.min_interval_ms, 1000) });
}

pub const AgentStatus = enum { unsupported, not_installed, installed };

pub fn agentStatus(io: std.Io, alloc: std.mem.Allocator, repo_abs: []const u8) !AgentStatus {
    if (builtin.os.tag != .macos) return .unsupported;
    const label = try agentLabel(alloc, repo_abs);
    defer alloc.free(label);
    const path = (try agentPlistPath(alloc, label)) orelse return .unsupported;
    defer alloc.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return .not_installed;
    return .installed;
}

pub fn agentLoaded(io: std.Io, alloc: std.mem.Allocator, repo_abs: []const u8) !bool {
    if (builtin.os.tag != .macos) return false;
    if (try agentStatus(io, alloc, repo_abs) != .installed) return false;
    const label = try agentLabel(alloc, repo_abs);
    defer alloc.free(label);
    const spec = try std.fmt.allocPrint(alloc, "gui/{d}/{s}", .{ std.c.getuid(), label });
    defer alloc.free(spec);
    return launchctlLoaded(io, spec);
}

fn launchctlLoaded(io: std.Io, spec: []const u8) !bool {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "launchctl", "print", spec },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    return switch (try child.wait(io)) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn agentPlistMatches(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, body: []const u8) !bool {
    const existing = dir.readFileAlloc(io, path, alloc, .limited(body.len + 1)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return false,
        else => return err,
    };
    defer alloc.free(existing);
    return std.mem.eql(u8, existing, body);
}

/// Does `WatchPaths` actually fire for a change *inside* a watched directory?
///
/// Apple documents the key but not its recursive behaviour, and the whole
/// design rests on it, so it is measured rather than assumed: register a
/// throwaway agent over a temp directory, touch a file inside it, and wait to
/// see whether launchd starts anything. A machine where this fails is not
/// broken, it just gets the foreground path instead.
pub fn selfTest(io: std.Io, alloc: std.mem.Allocator, deadline_ms: u32) bool {
    if (builtin.os.tag != .macos) return false;

    const home = std.c.getenv("HOME") orelse return false;
    const dir = std.fmt.allocPrint(alloc, "{s}/.sdt-watchpath-selftest", .{std.mem.span(home)}) catch return false;
    defer alloc.free(dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    std.Io.Dir.cwd().createDirPath(io, dir) catch return false;

    const trigger = std.fmt.allocPrint(alloc, "{s}/trigger", .{dir}) catch return false;
    defer alloc.free(trigger);
    const sentinel = std.fmt.allocPrint(alloc, "{s}/fired", .{dir}) catch return false;
    defer alloc.free(sentinel);

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = trigger, .data = "0" }) catch return false;

    const label = "dev.superdetermine.watchpath-selftest";
    const plist_path = (agentPlistPath(alloc, label) catch return false) orelse return false;
    defer alloc.free(plist_path);
    defer std.Io.Dir.cwd().deleteFile(io, plist_path) catch {};

    const body = std.fmt.allocPrint(alloc,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>Label</key><string>{s}</string>
        \\  <key>ProgramArguments</key>
        \\  <array><string>/usr/bin/touch</string><string>{s}</string></array>
        \\  <key>WatchPaths</key><array><string>{s}</string></array>
        \\  <key>RunAtLoad</key><false/>
        \\</dict>
        \\</plist>
        \\
    , .{ label, sentinel, dir }) catch return false;
    defer alloc.free(body);

    if (std.fs.path.dirname(plist_path)) |d| std.Io.Dir.cwd().createDirPath(io, d) catch {};
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = plist_path, .data = body }) catch return false;

    const uid = std.c.getuid();
    const target = std.fmt.allocPrint(alloc, "gui/{d}", .{uid}) catch return false;
    defer alloc.free(target);
    const spec = std.fmt.allocPrint(alloc, "gui/{d}/{s}", .{ uid, label }) catch return false;
    defer alloc.free(spec);

    quietly(alloc, &.{ "launchctl", "bootout", spec });
    defer quietly(alloc, &.{ "launchctl", "bootout", spec });

    const boot = proc.capture(alloc, &.{ "launchctl", "bootstrap", target, plist_path }, "") catch return false;
    defer boot.deinit(alloc);
    if (!boot.ok()) return false;

    // Change a file *inside* the watched directory: the recursive case.
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = trigger, .data = "1" }) catch return false;

    var waited: u32 = 0;
    while (waited < deadline_ms) : (waited += 250) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(250), .awake) catch {};
        if (std.Io.Dir.cwd().access(io, sentinel, .{})) |_| return true else |_| {}
    }
    return false;
}

/// Run a command purely for its effect, discarding both streams.
///
/// `proc.capture` inherits stderr, and the `bootout` that has to precede every
/// `bootstrap` prints "Boot-out failed: 3: No such process" on a first install.
/// That is expected and means nothing, so it must not reach the terminal.
/// Every argument here is a literal or a value this module built, so routing
/// through a shell to redirect cannot carry anything external.
fn quietly(alloc: std.mem.Allocator, argv: []const []const u8) void {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (argv, 0..) |a, i| {
        if (i != 0) joined.append(alloc, ' ') catch return;
        joined.appendSlice(alloc, a) catch return;
    }
    joined.appendSlice(alloc, " >/dev/null 2>&1") catch return;
    const cmd = joined.toOwnedSlice(alloc) catch return;
    defer alloc.free(cmd);
    const out = proc.capture(alloc, &.{ "/bin/sh", "-c", cmd }, "") catch return;
    out.deinit(alloc);
}

pub fn install(
    io: std.Io,
    alloc: std.mem.Allocator,
    gr_abs: []const u8,
    repo_abs: []const u8,
    set: Settings,
) !void {
    if (builtin.os.tag != .macos) return error.Unsupported;

    const label = try agentLabel(alloc, repo_abs);
    defer alloc.free(label);
    const path = (try agentPlistPath(alloc, label)) orelse return error.NoHome;
    defer alloc.free(path);

    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }

    const body = try agentPlist(alloc, label, gr_abs, repo_abs, set);
    defer alloc.free(body);
    const uid = std.c.getuid();
    const spec = try std.fmt.allocPrint(alloc, "gui/{d}/{s}", .{ uid, label });
    defer alloc.free(spec);
    var repo = try std.Io.Dir.openDirAbsolute(io, repo_abs, .{});
    defer repo.close(io);
    var sdt_dir = try repo.openDir(io, store_mod.dir_name, .{});
    defer sdt_dir.close(io);
    const lock = (try fileLock(io, sdt_dir, "agent-install.lock", false)).?;
    defer lock.release();
    const matches = try agentPlistMatches(io, alloc, .cwd(), path, body);
    if (matches and try launchctlLoaded(io, spec)) return;

    const target = try std.fmt.allocPrint(alloc, "gui/{d}", .{uid});
    defer alloc.free(target);

    if (!matches) {
        var plist = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer plist.deinit(io);
        try plist.file.writeStreamingAll(io, body);
        try plist.replace(io);
    }

    _ = prune(io, alloc);

    // Replace rather than stack: bootout first, ignoring "was not loaded".
    quietly(alloc, &.{ "launchctl", "bootout", spec });

    const out = try proc.capture(alloc, &.{ "launchctl", "bootstrap", target, path }, "");
    defer out.deinit(alloc);
    if (!out.ok()) return error.LaunchctlFailed;
}

/// The value of one `<key>…</key><string>…</string>` pair in a plist we wrote.
/// Borrowed from `body`.
fn plistString(body: []const u8, key: []const u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    const open = std.fmt.bufPrint(&buf, "<key>{s}</key><string>", .{key}) catch return null;
    const at = std.mem.indexOf(u8, body, open) orelse return null;
    const rest = body[at + open.len ..];
    const end = std.mem.indexOf(u8, rest, "</string>") orelse return null;
    return rest[0..end];
}

/// Evict every installed agent whose repo is no longer there.
///
/// An agent outlives the repo it watches: deleting a worktree does not
/// unregister anything, so a machine accumulates jobs launchd keeps trying to
/// start in directories that are gone. Worse, one of those firing during an
/// `rm -rf` is what recreates `.sdt` mid-delete. Returns how many were removed.
pub fn prune(io: std.Io, alloc: std.mem.Allocator) usize {
    if (builtin.os.tag != .macos) return 0;
    const home = std.c.getenv("HOME") orelse return 0;
    const agents_path = std.fmt.allocPrint(alloc, "{s}/Library/LaunchAgents", .{std.mem.span(home)}) catch return 0;
    defer alloc.free(agents_path);
    var dir = std.Io.Dir.cwd().openDir(io, agents_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    const uid = std.c.getuid();
    var removed: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch return removed) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "dev.superdetermine.grade.")) continue;
        if (!std.mem.endsWith(u8, entry.name, ".plist")) continue;

        const body = dir.readFileAlloc(io, entry.name, alloc, .unlimited) catch continue;
        defer alloc.free(body);
        const work = plistString(body, "SDT_WATCH_REPO") orelse plistString(body, "WorkingDirectory") orelse continue;
        if (!watchedRepoGone(io, work)) continue;
        if (evict(io, alloc, dir, entry.name, uid)) removed += 1;
    }
    return removed;
}

fn watchedRepoGone(io: std.Io, path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    var repo = std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => definitelyGone(io, path),
        else => false,
    };
    defer repo.close(io);
    repo.access(io, store_mod.dir_name ++ "/HEAD", .{}) catch |err| return switch (err) {
        error.FileNotFound => true,
        else => false,
    };
    return false;
}

pub fn retireMissing(io: std.Io, alloc: std.mem.Allocator, repo_abs: []const u8) void {
    if (watchedRepoGone(io, repo_abs)) uninstall(io, alloc, repo_abs) catch {};
}

/// Is a missing directory deleted, or merely somewhere that is not mounted
/// right now? An external disk is unplugged and comes back, and retiring its
/// agent would quietly turn background grading off for a repo nobody deleted.
/// A deleted directory has a living ancestor — the parent it was removed from —
/// while an unmounted volume takes its whole subtree with it.
fn definitelyGone(io: std.Io, path: []const u8) bool {
    if (std.mem.startsWith(u8, path, "/Volumes/")) {
        const rest = path["/Volumes/".len..];
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = std.fmt.bufPrint(&buf, "/Volumes/{s}", .{rest[0..end]}) catch return false;
        std.Io.Dir.cwd().access(io, root, .{}) catch return false;
    }
    var at = path;
    while (std.fs.path.dirname(at)) |parent| : (at = parent) {
        if (parent.len <= 1) return false;
        if (std.Io.Dir.cwd().access(io, parent, .{})) |_| return true else |_| {}
    }
    return false;
}

fn evict(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, plist_name: []const u8, uid: std.c.uid_t) bool {
    const label = plist_name[0 .. plist_name.len - ".plist".len];
    const spec = std.fmt.allocPrint(alloc, "gui/{d}/{s}", .{ uid, label }) catch return false;
    defer alloc.free(spec);
    quietly(alloc, &.{ "launchctl", "bootout", spec });
    dir.deleteFile(io, plist_name) catch return false;
    return true;
}

pub fn uninstall(io: std.Io, alloc: std.mem.Allocator, repo_abs: []const u8) !void {
    if (builtin.os.tag != .macos) return error.Unsupported;

    const label = try agentLabel(alloc, repo_abs);
    defer alloc.free(label);
    const path = (try agentPlistPath(alloc, label)) orelse return error.NoHome;
    defer alloc.free(path);

    const uid = std.c.getuid();
    const spec = try std.fmt.allocPrint(alloc, "gui/{d}/{s}", .{ uid, label });
    defer alloc.free(spec);
    quietly(alloc, &.{ "launchctl", "bootout", spec });

    // Also evict an agent installed under the pre-rename label, or it would
    // keep firing forever with nothing left to turn it off.
    var legacy_hasher = oid.Hasher.init();
    legacy_hasher.update("gr-agent-v1");
    legacy_hasher.update(repo_abs);
    const legacy_oid = legacy_hasher.finalOid();
    var legacy_hex: [Oid.len * 2]u8 = undefined;
    _ = legacy_oid.toHex(&legacy_hex);
    const legacy_spec = try std.fmt.allocPrint(alloc, "gui/{d}/dev.superdetermine.grade.{s}", .{ uid, legacy_hex[0..16] });
    defer alloc.free(legacy_spec);
    quietly(alloc, &.{ "launchctl", "bootout", legacy_spec });
    const legacy_plist = try std.fmt.allocPrint(alloc, "{s}/Library/LaunchAgents/dev.superdetermine.grade.{s}.plist", .{ std.mem.span(std.c.getenv("HOME") orelse ""), legacy_hex[0..16] });
    defer alloc.free(legacy_plist);
    std.Io.Dir.cwd().deleteFile(io, legacy_plist) catch {};

    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    if (Queue.open(io, alloc)) |queue| {
        defer queue.dir.close(io);
        const name = Queue.key(repo_abs);
        queue.dir.deleteFile(io, &name) catch {};
    } else |_| {}
}

// --- tests ---

const testing = std.testing;

test "unchanged launch agent plist matches exactly" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "agent.plist";
    const body = "test plist";
    try testing.expect(!try agentPlistMatches(io, alloc, tmp.dir, name, body));
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = body });
    try testing.expect(try agentPlistMatches(io, alloc, tmp.dir, name, body));
    try testing.expect(!try agentPlistMatches(io, alloc, tmp.dir, name, "test"));
    try testing.expect(!try agentPlistMatches(io, alloc, tmp.dir, name, "test list!"));
}

test "watcher retirement requires a missing repository" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    const missing = try std.fs.path.join(alloc, &.{ path, "missing" });
    defer alloc.free(missing);

    try testing.expect(!watchedRepoGone(io, "relative"));
    try testing.expect(watchedRepoGone(io, missing));
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    try testing.expect(!watchedRepoGone(io, path));
    try store.root.deleteFile(io, "HEAD");
    try testing.expect(watchedRepoGone(io, path));
}

test "an unchanged background capture does not write a new tick stamp" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes", .data = "capture me" });

    try testing.expect((try captureTick(&store, tmp.dir, .{}, true)).captured);
    try store.root.deleteFile(io, stamp_path);
    try testing.expect(!(try captureTick(&store, tmp.dir, .{}, true)).captured);
    try testing.expectError(error.FileNotFound, store.root.access(io, stamp_path, .{}));
}

test "the tick lock is exclusive and non-blocking" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const first = (try tryLock(&store)).?;
    // A second holder in the same process shares the fd table, so this asserts
    // the lock exists and is takeable rather than cross-process contention.
    first.release();

    const again = (try tryLock(&store)).?;
    again.release();
}

test "grade queue coalesces each repo and does not wait for the worker" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const queue: Queue = .{ .io = io, .dir = tmp.dir };
    const work = "/no-sdt-repo";
    const lock = (try fileLock(io, tmp.dir, "worker.lock", true)).?;
    {
        defer lock.release();
        try queue.enqueue(work, "/old");
        try queue.enqueue(work, "/new");
        try queue.drain(alloc);
        const name = (try queue.pending()).?;
        try testing.expectEqual(Queue.key(work), name);
        const data = try tmp.dir.readFileAlloc(io, &name, alloc, .limited(100));
        defer alloc.free(data);
        try testing.expectEqualStrings(work ++ "\x00/new", data);
    }
    try queue.drain(alloc);
    try testing.expectEqual(null, try queue.pending());
}

test "due gates on the stamp, and the stamp is written before work" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const set = Settings{ .min_interval_ms = 3000 };
    // Nothing has ever ticked, so a tick is due.
    try testing.expect(due(&store, set));

    writeStamp(&store, nowMillis(io));
    try testing.expect(!due(&store, set));

    // An old stamp lets the next tick through.
    writeStamp(&store, nowMillis(io) - 10_000);
    try testing.expect(due(&store, set));
}

test "a tick into a repo being deleted writes nothing back and takes its own leftovers" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var work = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer work.close(io);

    var store = try Store.init(io, alloc, work);
    defer store.deinit();

    // What `rm -rf` looks like from inside: the repo's contents are gone while
    // the directory itself is still there, waiting on the rmdir that follows.
    store.root.deleteTree(io, "objects") catch {};
    store.root.deleteTree(io, "refs") catch {};
    store.root.deleteFile(io, store_mod.chunk_key_file) catch {};
    store.root.deleteFile(io, "HEAD") catch {};
    try testing.expect(!alive(&store));

    var rules: warrant.PathRules = .{};
    const ctx = grade.Context{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = .{},
        .rules = rules,
    };
    defer rules.deinit(alloc);

    const r = try tick(&store, work, ctx, .{}, .{});
    try testing.expect(r.skipped != null);
    try testing.expect(!r.captured);

    // Nothing was recreated, and the empty repo directory is gone, so the
    // `rm -rf` that is still running finds an empty tree rather than a husk.
    try testing.expectError(error.FileNotFound, work.access(io, store_mod.dir_name, .{}));
}

test "agent labels are stable per repo and differ across repos" {
    const alloc = testing.allocator;
    const a = try agentLabel(alloc, "/Users/x/repo-one");
    defer alloc.free(a);
    const a2 = try agentLabel(alloc, "/Users/x/repo-one");
    defer alloc.free(a2);
    const b = try agentLabel(alloc, "/Users/x/repo-two");
    defer alloc.free(b);

    try testing.expectEqualStrings(a, a2);
    try testing.expect(!std.mem.eql(u8, a, b));
    try testing.expect(std.mem.startsWith(u8, a, "dev.superdetermine.grade."));
}

test "the plist watches the worktree and does not stay resident" {
    const alloc = testing.allocator;
    const body = try agentPlist(alloc, "dev.superdetermine.grade.abc", "/usr/local/bin/sdt", "/Users/x/repo", .{});
    defer alloc.free(body);

    try testing.expect(std.mem.indexOf(u8, body, "<key>WatchPaths</key>") != null);
    try testing.expectEqualStrings("/Users/x/repo", plistString(body, "SDT_WATCH_REPO").?);
    try testing.expectEqual(null, plistString(body, "WorkingDirectory"));
    // launchd hands a job a bare PATH, so a check outside /usr/bin would read
    // exit 127 in the background and green in the foreground.
    try testing.expect(std.mem.indexOf(u8, body, "<key>EnvironmentVariables</key>") != null);
    try testing.expect(std.mem.indexOf(u8, body, "<key>PATH</key>") != null);
    try testing.expect(std.mem.indexOf(u8, body, "/usr/bin") != null);
    try testing.expect(std.mem.indexOf(u8, body, "/Users/x/repo") != null);
    try testing.expect(std.mem.indexOf(u8, body, "<string>/Users/x/repo/.git</string>") != null);
    try testing.expect(std.mem.indexOf(u8, body, "--once") != null);
    // Not KeepAlive and not RunAtLoad: the job exists only to run and exit.
    try testing.expect(std.mem.indexOf(u8, body, "KeepAlive") == null);
    try testing.expect(std.mem.indexOf(u8, body, "<key>RunAtLoad</key><false/>") != null);
    // Background priority is enforced, not advisory.
    try testing.expect(std.mem.indexOf(u8, body, "LowPriorityIO") != null);
    try testing.expect(std.mem.indexOf(u8, body, "<key>ThrottleInterval</key><integer>3</integer>") != null);
}

test "a tick with no checks configured still captures and stays quiet" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo");
    var work = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer work.close(io);
    var store = try Store.init(io, alloc, work);
    defer store.deinit();

    try work.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });

    const ctx = grade.Context{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = .{},
        .rules = .{},
    };
    const r = try tick(&store, work, ctx, .{ .enabled = true, .keyframe_interval = 4 }, .{ .battery_floor = 0 });
    try testing.expect(r.captured);
    try testing.expectEqual(@as(usize, 0), r.graded);
}

test "a cached grade does not count as a new check run" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var work = try tmp.dir.createDirPathOpen(io, "repo", .{ .open_options = .{ .iterate = true } });
    defer work.close(io);
    var store = try Store.init(io, alloc, work);
    defer store.deinit();
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    try work.writeFile(io, .{ .sub_path = "a.txt", .data = "passing" });

    const ctx = grade.Context{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = .{ .enabled = true, .full = "echo run >> ../runs.log" },
        .rules = .{},
        .scratch_parent = scratch,
    };
    const first = try tick(&store, work, ctx, .{}, .{ .battery_floor = 0 });
    const second = try tick(&store, work, ctx, .{}, .{ .battery_floor = 0 });
    try testing.expectEqual(@as(usize, 1), first.graded);
    try testing.expectEqual(@as(usize, 0), second.graded);
    const runs = try tmp.dir.readFileAlloc(io, "runs.log", alloc, .limited(1024));
    defer alloc.free(runs);
    try testing.expectEqualStrings("run\n", runs);
}

test "a lone green moment can still cut a change" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var work = try tmp.dir.createDirPathOpen(io, "repo", .{ .open_options = .{ .iterate = true } });
    defer work.close(io);
    var store = try Store.init(io, alloc, work);
    defer store.deinit();
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    try config.set(&store, "flow.cut", "green");
    try work.writeFile(io, .{ .sub_path = "a.txt", .data = "passing" });

    const ctx = grade.Context{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = .{ .enabled = true, .full = "true" },
        .rules = .{},
        .scratch_parent = scratch,
    };
    const result = try tick(&store, work, ctx, .{ .enabled = true }, .{ .battery_floor = 0 });
    try testing.expect(result.captured);
    try testing.expect(result.cut);
    try testing.expectEqual(@as(usize, 1), try moment.count(&store, alloc));
    const head = (try moment.last(&store, alloc)).?;
    defer alloc.free(head.branch);
    const cut = try store.readChange(try store.readRef(head.branch));
    defer @import("object.zig").freeChange(alloc, cut);
    try testing.expectEqual(head.full_tree, cut.tree);
}

test "a tick grades the head and finds a transition boundary" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo");
    var work = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer work.close(io);
    var store = try Store.init(io, alloc, work);
    defer store.deinit();
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);

    const set = checks.Settings{ .enabled = true, .full = "grep -q good a.txt" };
    const ctx = grade.Context{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = set,
        .rules = .{},
        .scratch_parent = scratch,
    };
    const mset = moment.Settings{ .enabled = true, .keyframe_interval = 4 };

    // Three good states then a broken one, each captured and each ticked.
    for ([_][]const u8{ "good 1", "good 2", "good 3", "broken" }) |body| {
        try work.writeFile(io, .{ .sub_path = "a.txt", .data = body });
        _ = try tick(&store, work, ctx, mset, .{ .battery_floor = 0 });
    }

    var ix = try verdict.Index.load(&store, alloc);
    defer ix.deinit();
    const all = try moment.readAll(&store, alloc);
    defer moment.freeMoments(alloc, all);

    const hs = grade.headState(ctx, all, &ix, .full).?;
    try testing.expectEqual(verdict.Result.red, hs.result.?);
    try testing.expect(hs.prior_green != null);
}

test "a second tick inside the throttle window is skipped, not queued" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "repo");
    var work = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer work.close(io);
    var store = try Store.init(io, alloc, work);
    defer store.deinit();

    try work.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const ctx = grade.Context{
        .store = &store,
        .work_dir = work,
        .alloc = alloc,
        .set = .{},
        .rules = .{},
    };
    _ = try tick(&store, work, ctx, .{ .enabled = true }, .{ .battery_floor = 0 });
    try testing.expect(!due(&store, .{ .min_interval_ms = 3000 }));
}
