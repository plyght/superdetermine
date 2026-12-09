const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const oid = @import("oid.zig");
const object = @import("object.zig");
const store = @import("store.zig");
const sync = @import("sync.zig");
const Oid = oid.Oid;
const Store = store.Store;

const net = std.Io.net;

pub const Error = error{
    ObjectMissing,
    ProtocolError,
};

// --- local-store transport (filesystem) ---

/// Open a store rooted directly at a `.sdt` directory path. Caller deinits.
fn openGrDir(io: std.Io, alloc: std.mem.Allocator, gr_dir: []const u8) !Store {
    const root = try std.Io.Dir.cwd().openDir(io, gr_dir, .{});
    return .{ .io = io, .alloc = alloc, .root = root };
}

fn openFetchSource(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !Store {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    errdefer dir.close(io);
    if (Store.open(io, alloc, dir)) |source| {
        dir.close(io);
        return source;
    } else |_| {}
    dir.access(io, "HEAD", .{}) catch |err| switch (err) {
        error.FileNotFound => return Store.Error.NotARepo,
        else => return err,
    };
    return .{ .io = io, .alloc = alloc, .root = dir };
}

/// Copy one object's raw bytes from `from` to `to` if not already present.
fn copyObject(from: anytype, to: *Store, o: Oid) !void {
    if (to.has(o)) return;
    const raw = try from.readRaw(o);
    defer from.alloc.free(raw);
    try to.writeRawMatching(o, raw);
}

fn copyAndDecode(comptime T: type, from: anytype, to: *Store, o: Oid) !T {
    const raw = try from.readRaw(o);
    defer from.alloc.free(raw);
    if (!to.has(o)) try to.writeRawMatching(o, raw);
    return T.decode(from.alloc, raw);
}

/// Core sparse transfer: copy the change, its root tree, and — for every tree
/// entry whose path begins with `prefix` — the blob plus all of its chunks.
/// The result is a partial tree in `to`: only prefix paths are hydrated.
pub fn transfer(from: anytype, to: *Store, branch: []const u8, prefix: []const u8) !Oid {
    const change_oid = try from.readRef(branch);

    // change object
    const change = try copyAndDecode(object.Change, from, to, change_oid);
    defer object.freeChange(from.alloc, change);

    var copier = TreeCopier.init(to.alloc);
    defer copier.deinit();
    try copier.copy(from, to, change.tree, prefix);
    try to.updateRef(branch, change_oid);
    return change_oid;
}

pub fn copyHistory(from: anytype, to: *Store, branch: []const u8) !Oid {
    const tip = try from.readRef(branch);
    const Pending = struct { id: Oid, raw: ?[]u8 = null };
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |entry| if (entry.raw) |raw| from.alloc.free(raw);
        pending.deinit(from.alloc);
    }
    var seen: std.AutoHashMap(Oid, void) = .init(from.alloc);
    defer seen.deinit();
    var copier = TreeCopier.init(to.alloc);
    defer copier.deinit();
    try pending.append(from.alloc, .{ .id = tip });
    while (pending.pop()) |entry| {
        const id = entry.id;
        if (entry.raw) |raw| {
            defer from.alloc.free(raw);
            if (!id.eql(try to.writeRaw(raw))) return Store.Error.ObjectIdMismatch;
            continue;
        }
        if (id.isZero() or (try seen.getOrPut(id)).found_existing) continue;
        const present = to.has(id);
        const raw_alloc = if (present) to.alloc else from.alloc;
        const raw = if (present) try to.readRawLocal(id) else try from.readRaw(id);
        var owns_raw = true;
        defer if (owns_raw) raw_alloc.free(raw);
        const change = try object.Change.decode(from.alloc, raw);
        defer object.freeChange(from.alloc, change);
        try copier.copy(from, to, change.tree, "");
        if (!present) {
            try pending.append(from.alloc, .{ .id = id, .raw = raw });
            owns_raw = false;
        }
        for (change.parents) |parent| try pending.append(from.alloc, .{ .id = parent });
    }
    return tip;
}

const TreeNode = struct { id: Oid, directory: bool = false };
const TreeKind = enum { flat, directory };
const SeenTrees = std.AutoHashMap([Oid.len]u8, TreeKind);

fn treeKind(raw: []const u8, node: TreeNode) !TreeKind {
    if (object.Directory.isEncoding(raw)) {
        if (!Oid.ofBytes(raw).eql(node.id)) return Store.Error.ObjectIdMismatch;
        return .directory;
    }
    if (node.directory) return Store.Error.CorruptObject;
    return .flat;
}

const TreeCopier = struct {
    trees: SeenTrees,
    blobs: SeenObjectIds,

    fn init(alloc: std.mem.Allocator) TreeCopier {
        return .{ .trees = .init(alloc), .blobs = .init(alloc) };
    }

    fn deinit(self: *TreeCopier) void {
        self.trees.deinit();
        self.blobs.deinit();
    }

    fn copy(self: *TreeCopier, from: anytype, to: *Store, root: Oid, prefix: []const u8) !void {
        var stack: std.ArrayList(TreeNode) = .empty;
        defer stack.deinit(to.alloc);
        try stack.append(to.alloc, .{ .id = root });
        while (stack.pop()) |node| {
            if (self.trees.get(node.id.bytes)) |kind| {
                if (node.directory and kind != .directory) return Store.Error.CorruptObject;
                continue;
            }
            // root tree object
            const present = to.has(node.id);
            const alloc = if (present) to.alloc else from.alloc;
            const raw = if (present) try to.readRawLocal(node.id) else try from.readRaw(node.id);
            defer alloc.free(raw);
            const kind = try treeKind(raw, node);
            if (!present) try to.writeRawMatching(node.id, raw);
            try self.trees.put(node.id.bytes, kind);
            if (kind == .directory) {
                var entries = try object.Directory.Iterator.init(raw);
                while (try entries.next()) |entry| {
                    if (entry.mode == null) {
                        try stack.append(to.alloc, .{ .id = entry.id, .directory = true });
                    } else if (prefix.len == 0) {
                        try self.copyBlob(from, to, entry.id);
                    }
                }
            } else {
                const tree = try object.Tree.decode(alloc, raw);
                defer object.freeTree(alloc, tree);
                try self.copyEntries(from, to, tree.entries, prefix);
            }
        }
        if (prefix.len == 0 or self.trees.get(root.bytes) != .directory) return;
        const tree = try to.readTree(root);
        defer object.freeTree(to.alloc, tree);
        try self.copyEntries(from, to, tree.entries, prefix);
    }

    fn copyEntries(self: *TreeCopier, from: anytype, to: *Store, entries: []const object.TreeEntry, prefix: []const u8) !void {
        // blobs + chunks under the prefix
        for (entries) |entry| {
            if (std.mem.startsWith(u8, entry.path, prefix)) try self.copyBlob(from, to, entry.blob);
        }
    }

    fn copyBlob(self: *TreeCopier, from: anytype, to: *Store, id: Oid) !void {
        if ((try self.blobs.getOrPut(id.bytes)).found_existing) return;
        const present = to.has(id);
        const alloc = if (present) to.alloc else from.alloc;
        const raw = if (present) try to.readRawLocal(id) else try from.readRaw(id);
        defer alloc.free(raw);
        const blob = try object.Blob.decode(alloc, raw);
        defer alloc.free(blob.chunks);
        if (!present) try to.writeRawMatching(id, raw);
        for (blob.chunks) |chunk| try copyObject(from, to, chunk);
    }
};

/// Pull the change + trees + the blobs/chunks under `path_prefix` for `branch`
/// from the source repo at `src_gr_dir` into `dst`. Empty prefix = everything.
/// `dst` ends up with a genuinely partial tree. Returns the change Oid.
pub fn fetchSparse(dst: *Store, src_gr_dir: []const u8, branch: []const u8, path_prefix: []const u8) !Oid {
    var src = try openFetchSource(dst.io, dst.alloc, src_gr_dir);
    defer src.deinit();
    return transfer(&src, dst, branch, path_prefix);
}

/// Reverse of `fetchSparse`: push local objects under `path_prefix` up to the
/// store at `dst_gr_dir`. Symmetric. Returns the change Oid.
pub fn pushSparse(src: *Store, dst_gr_dir: []const u8, branch: []const u8, path_prefix: []const u8) !Oid {
    var dst = try openGrDir(src.io, src.alloc, dst_gr_dir);
    defer dst.deinit();
    return transfer(src, &dst, branch, path_prefix);
}

/// Lazy-hydration primitive: copy exactly one object by Oid from the source
/// repo at `src_gr_dir` into `dst`. Call this when a partial checkout needs a
/// missing object. (store.zig / main.zig should call this on ObjectNotFound.)
pub fn fetchObject(dst: *Store, src_gr_dir: []const u8, o: Oid) !void {
    var src = try openGrDir(dst.io, dst.alloc, src_gr_dir);
    defer src.deinit();
    try copyObject(&src, dst, o);
}

// --- TCP transport (best-effort) ---
//
// Line/length-prefixed protocol over one stream:
//   client -> "REF <branch>\n"   server -> 64 hex chars + '\n', or "MISSING\n"
//   client -> "WANT <hex>\n"     server -> u32 big-endian length, then that many
//                                          raw bytes; length == missing_marker
//                                          means the object is absent.
// A single connection is reused for a whole sparse fetch.

const missing_marker: u32 = 0xFFFF_FFFF;
const line_buf_len = 256;
const want_batch_size = 8;

fn writeAllFlush(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeAll(bytes);
    try w.flush();
}

/// Read one '\n'-terminated line, consuming the delimiter; returns the line
/// without it (a view into the reader buffer, valid until the next read).
fn readLine(r: *std.Io.Reader) ![]const u8 {
    const line = try r.takeDelimiterInclusive('\n');
    return line[0 .. line.len - 1];
}

const LegacyHistory = struct {
    const max_cached = 64 * 1024;

    proofs: std.AutoHashMap([Oid.len]u8, bool),

    fn init(alloc: std.mem.Allocator) LegacyHistory {
        return .{ .proofs = .init(alloc) };
    }

    fn deinit(self: *LegacyHistory) void {
        self.proofs.deinit();
    }

    fn allows(self: *LegacyHistory, st: *Store, tip: Oid) !bool {
        if (self.proofs.get(tip.bytes)) |proof| return proof;
        const alloc = st.alloc;
        var pending: std.ArrayList(Oid) = .empty;
        defer pending.deinit(alloc);
        var changes = SeenObjectIds.init(alloc);
        defer changes.deinit();
        var trees = SeenObjectIds.init(alloc);
        defer trees.deinit();
        try pending.append(alloc, tip);
        while (pending.pop()) |id| {
            if (id.isZero()) continue;
            if (self.proofs.get(id.bytes)) |proof| {
                if (proof) continue;
                return self.remember(tip, false);
            }
            if ((try changes.getOrPut(id.bytes)).found_existing) continue;
            const raw = try st.readVerifiedRawLocal(id);
            defer alloc.free(raw);
            const change = try object.Change.decode(alloc, raw);
            defer object.freeChange(alloc, change);
            if (!(try trees.getOrPut(change.tree.bytes)).found_existing) {
                const tree = try st.readVerifiedRawLocal(change.tree);
                defer alloc.free(tree);
                if (tree.len == 0 or tree[0] != @backingInt(object.Kind.tree)) {
                    _ = try self.remember(id, false);
                    return self.remember(tip, false);
                }
            }
            try pending.appendSlice(alloc, change.parents);
        }
        if (changes.count() > max_cached - self.proofs.count()) self.proofs.clearRetainingCapacity();
        var keys = changes.keyIterator();
        while (self.proofs.count() < max_cached - 1) {
            const id = keys.next() orelse break;
            try self.proofs.put(id.*, true);
        }
        return self.remember(tip, true);
    }

    fn remember(self: *LegacyHistory, tip: Oid, allowed: bool) !bool {
        if (self.proofs.count() == max_cached) self.proofs.clearRetainingCapacity();
        try self.proofs.put(tip.bytes, allowed);
        return allowed;
    }
};

fn serveConn(st: *Store, stream: net.Stream, legacy: *LegacyHistory) void {
    var rbuf: [line_buf_len]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sr = stream.reader(st.io, &rbuf);
    var sw = stream.writer(st.io, &wbuf);
    const r = &sr.interface;
    const w = &sw.interface;

    while (true) {
        const line = readLine(r) catch return;
        const modern_refs = std.mem.eql(u8, line, "REFS2");
        const modern_ref = std.mem.startsWith(u8, line, "REF2 ");
        if (modern_refs or std.mem.eql(u8, line, "REFS")) {
            const refs = sync.localRefs(st, st.alloc) catch {
                writeAllFlush(w, "\n") catch return;
                continue;
            };
            defer sync.freeRefs(st.alloc, refs);
            for (refs) |advert| {
                if (!modern_refs and !(legacy.allows(st, advert.tip) catch false)) continue;
                var hex: [Oid.len * 2]u8 = undefined;
                w.print("{s} {s}\n", .{ advert.name, advert.tip.toHex(&hex) }) catch return;
            }
            writeAllFlush(w, "\n") catch return;
        } else if (std.mem.eql(u8, line, "HEAD")) {
            const branch = st.headBranch() catch {
                writeAllFlush(w, "MISSING\n") catch return;
                continue;
            };
            defer st.alloc.free(branch);
            w.writeAll(branch) catch return;
            writeAllFlush(w, "\n") catch return;
        } else if (std.mem.startsWith(u8, line, "HAVE ")) {
            const o = Oid.fromHex(line[5..]) catch {
                writeAllFlush(w, "NO\n") catch return;
                continue;
            };
            writeAllFlush(w, if (st.has(o)) "YES\n" else "NO\n") catch return;
        } else if (modern_ref or std.mem.startsWith(u8, line, "REF ")) {
            const branch_start: usize = if (modern_ref) 5 else 4;
            const branch = line[branch_start..];
            const o = st.readRef(branch) catch {
                writeAllFlush(w, "MISSING\n") catch return;
                continue;
            };
            if (!modern_ref and !(legacy.allows(st, o) catch false)) {
                writeAllFlush(w, "MISSING\n") catch return;
                continue;
            }
            var hex: [Oid.len * 2 + 1]u8 = undefined;
            _ = o.toHex(hex[0 .. Oid.len * 2]);
            hex[Oid.len * 2] = '\n';
            writeAllFlush(w, &hex) catch return;
        } else if (std.mem.startsWith(u8, line, "WANT ")) {
            const o = Oid.fromHex(line[5..]) catch {
                sendMissing(w) catch return;
                continue;
            };
            const raw = st.readRawLocal(o) catch {
                sendMissing(w) catch return;
                continue;
            };
            defer st.alloc.free(raw);
            var lenbuf: [4]u8 = undefined;
            std.mem.writeInt(u32, &lenbuf, @intCast(raw.len), .big);
            w.writeAll(&lenbuf) catch return;
            w.writeAll(raw) catch return;
            w.flush() catch return;
        } else {
            return;
        }
    }
}

fn sendMissing(w: *std.Io.Writer) !void {
    var lenbuf: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenbuf, missing_marker, .big);
    try writeAllFlush(w, &lenbuf);
}

/// Tiny TCP object server. Serves objects/refs from `store` forever.
pub fn serve(st: *Store, port: u16) !void {
    var address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };
    var server = try address.listen(st.io, .{ .reuse_address = true });
    defer server.deinit(st.io);
    var legacy = LegacyHistory.init(st.alloc);
    defer legacy.deinit();
    while (true) {
        const stream = try server.accept(st.io);
        serveConn(st, stream, &legacy);
        stream.close(st.io);
    }
}

const Conn = struct {
    stream: net.Stream,
    io: std.Io,
    sr: net.Stream.Reader,
    sw: net.Stream.Writer,
    rbuf: [4096]u8 = undefined,
    wbuf: [want_batch_size * ("WANT ".len + Oid.len * 2 + 1)]u8 = undefined,

    alloc: std.mem.Allocator,

    /// Connects to `host:port`. Heap-allocated so the stream reader/writer can
    /// reference the Conn's own buffers at a stable address. Caller `destroy`s.
    fn openHost(io: std.Io, alloc: std.mem.Allocator, host: []const u8, port: u16) !*Conn {
        var address = net.IpAddress.parse(host, port) catch
            try net.IpAddress.resolve(io, host, port);
        const stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        errdefer stream.close(io);
        const c = try alloc.create(Conn);
        c.* = .{ .stream = stream, .io = io, .alloc = alloc, .sr = undefined, .sw = undefined };
        c.sr = stream.reader(io, &c.rbuf);
        c.sw = stream.writer(io, &c.wbuf);
        return c;
    }

    fn destroy(c: *Conn) void {
        c.stream.close(c.io);
        c.alloc.destroy(c);
    }

    fn reader(c: *Conn) *std.Io.Reader {
        return &c.sr.interface;
    }
    fn writer(c: *Conn) *std.Io.Writer {
        return &c.sw.interface;
    }

    /// Request one object; returns raw bytes owned by `alloc`, or ObjectMissing.
    fn want(c: *Conn, alloc: std.mem.Allocator, o: Oid) ![]u8 {
        try c.requestWant(o);
        try c.writer().flush();
        return c.readWant(alloc);
    }

    fn requestWant(c: *Conn, o: Oid) !void {
        var hex: [Oid.len * 2]u8 = undefined;
        try c.writer().print("WANT {s}\n", .{o.toHex(&hex)});
    }

    fn readWant(c: *Conn, alloc: std.mem.Allocator) ![]u8 {
        const len = try c.reader().takeInt(u32, .big);
        if (len == missing_marker) return Error.ObjectMissing;
        return c.reader().readAlloc(alloc, len);
    }

    fn readRef(c: *Conn) !Oid {
        const line = try readLine(c.reader());
        if (std.mem.eql(u8, line, "MISSING")) return Error.ObjectMissing;
        return Oid.fromHex(line) catch Error.ProtocolError;
    }

    fn requestHistory(c: *Conn, branch: []const u8, mode: HistoryMode, modern: bool) !Oid {
        const command = if (modern) "REF2" else "REF";
        try c.writer().print("{s} {s}\n", .{ command, branch });
        if (mode == .thin) try c.writer().writeAll(if (modern) "REFS2\n" else "REFS\n");
        try c.writer().flush();
        return c.readRef();
    }

    fn head(c: *Conn, alloc: std.mem.Allocator) ![]u8 {
        try c.writer().writeAll("HEAD\n");
        try c.writer().flush();
        const line = try readLine(c.reader());
        if (std.mem.eql(u8, line, "MISSING") or line.len == 0) return Error.ObjectMissing;
        return alloc.dupe(u8, line);
    }

    fn readRefs(c: *Conn, alloc: std.mem.Allocator) ![]RefTip {
        var out: std.ArrayList(RefTip) = .empty;
        errdefer freeRefTips(alloc, out.items);
        errdefer out.deinit(alloc);
        while (true) {
            const line = try readLine(c.reader());
            if (line.len == 0) break;
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return Error.ProtocolError;
            const tip = Oid.fromHex(line[sp + 1 ..]) catch return Error.ProtocolError;
            const name = try alloc.dupe(u8, line[0..sp]);
            errdefer alloc.free(name);
            try out.append(alloc, .{ .name = name, .tip = tip });
        }
        return out.toOwnedSlice(alloc);
    }

    fn have(c: *Conn, o: Oid) !bool {
        var hex: [Oid.len * 2]u8 = undefined;
        try c.writer().print("HAVE {s}\n", .{o.toHex(&hex)});
        try c.writer().flush();
        const line = try readLine(c.reader());
        return std.mem.eql(u8, line, "YES");
    }
};

pub const Filled = struct {
    objects: usize = 0,
    bytes: u64 = 0,
};

pub const RefTip = struct {
    name: []u8,
    tip: Oid,
};

pub fn freeRefTips(alloc: std.mem.Allocator, refs: []const RefTip) void {
    for (refs) |r| alloc.free(r.name);
}

fn fetchChange(c: *Conn, dst: *Store, o: Oid, filled: *Filled) !object.Change {
    if (!dst.has(o)) {
        try c.requestWant(o);
        try c.writer().flush();
        const raw = (try receiveWant(c, dst, o, filled)) orelse return Error.ObjectMissing;
        defer dst.alloc.free(raw);
        return object.Change.decode(dst.alloc, raw);
    }
    return dst.readChange(o);
}

fn receiveWant(c: *Conn, dst: *Store, o: Oid, filled: *Filled) !?[]u8 {
    const raw = c.readWant(dst.alloc) catch |e| switch (e) {
        Error.ObjectMissing => return null,
        else => return e,
    };
    errdefer dst.alloc.free(raw);
    dst.writeRawMatching(o, raw) catch |err| switch (err) {
        Store.Error.ObjectIdMismatch => return Error.ProtocolError,
        else => return err,
    };
    filled.objects += 1;
    filled.bytes += raw.len;
    return raw;
}

const WantBatch = struct {
    conn: *Conn,
    dst: *Store,
    filled: *Filled,
    ids: [want_batch_size]Oid = undefined,
    len: usize = 0,
    required: bool = false,

    fn add(self: *WantBatch, o: Oid) !void {
        if (self.dst.has(o)) return;
        for (self.ids[0..self.len]) |queued| {
            if (o.eql(queued)) return;
        }
        self.ids[self.len] = o;
        self.len += 1;
        if (self.len == self.ids.len) try self.flush();
    }

    fn flush(self: *WantBatch) !void {
        const ids = self.ids[0..self.len];
        for (ids) |o| try self.conn.requestWant(o);
        if (ids.len != 0) try self.conn.writer().flush();
        var missing = false;
        for (ids) |o| {
            if (try receiveWant(self.conn, self.dst, o, self.filled)) |raw| {
                self.dst.alloc.free(raw);
            } else {
                missing = true;
            }
        }
        self.len = 0;
        if (self.required and missing) return Error.ObjectMissing;
    }
};

pub fn fetchObjectsTcp(dst: *Store, host: []const u8, port: u16, ids: []const Oid) !Filled {
    const c = try Conn.openHost(dst.io, dst.alloc, host, port);
    defer c.destroy();
    var filled: Filled = .{};
    var batch: WantBatch = .{ .conn = c, .dst = dst, .filled = &filled };
    for (ids) |o| try batch.add(o);
    try batch.flush();
    return filled;
}

pub fn haveTcp(io: std.Io, alloc: std.mem.Allocator, host: []const u8, port: u16, ids: []const Oid) ![]bool {
    const out = try alloc.alloc(bool, ids.len);
    errdefer alloc.free(out);
    @memset(out, false);
    const c = try Conn.openHost(io, alloc, host, port);
    defer c.destroy();
    for (ids, out) |o, *h| h.* = c.have(o) catch return out;
    return out;
}

pub fn headTcp(io: std.Io, alloc: std.mem.Allocator, host: []const u8, port: u16) !?[]u8 {
    const c = try Conn.openHost(io, alloc, host, port);
    defer c.destroy();
    return c.head(alloc) catch null;
}

const HistoryMode = enum { thin, sparse };

fn startHistory(dst: *Store, host: []const u8, port: u16, branch: []const u8, mode: HistoryMode, reused: ?*Conn) !struct { conn: *Conn, tip: Oid } {
    const conn = reused orelse try Conn.openHost(dst.io, dst.alloc, host, port);
    const tip = conn.requestHistory(branch, mode, true) catch |err| {
        conn.destroy();
        switch (err) {
            error.EndOfStream, error.ReadFailed, error.WriteFailed => {},
            else => return err,
        }
        const legacy = try Conn.openHost(dst.io, dst.alloc, host, port);
        errdefer legacy.destroy();
        return .{ .conn = legacy, .tip = try legacy.requestHistory(branch, mode, false) };
    };
    return .{ .conn = conn, .tip = tip };
}

pub const ThinCloneSource = struct {
    alloc: std.mem.Allocator,
    host: []const u8,
    port: u16,
    connection: ?*Conn = null,
    head: ?[]u8 = null,

    pub fn connect(io: std.Io, alloc: std.mem.Allocator, host: []const u8, port: u16) !ThinCloneSource {
        const c = try Conn.openHost(io, alloc, host, port);
        var source: ThinCloneSource = .{ .alloc = alloc, .host = host, .port = port };
        source.head = c.head(alloc) catch {
            c.destroy();
            return source;
        };
        source.connection = c;
        return source;
    }

    pub fn deinit(self: *ThinCloneSource) void {
        if (self.connection) |c| c.destroy();
        if (self.head) |branch_name| self.alloc.free(branch_name);
    }

    pub fn branch(self: *const ThinCloneSource) []const u8 {
        return self.head orelse "main";
    }

    pub fn fetch(self: *ThinCloneSource, dst: *Store) !Oid {
        const selected = self.branch();
        const reused = self.connection;
        self.connection = null;
        const started = try startHistory(dst, self.host, self.port, selected, .thin, reused);
        defer started.conn.destroy();
        return fetchThinConnected(dst, started.conn, selected, started.tip);
    }
};

pub fn fetchThinTcp(dst: *Store, host: []const u8, port: u16, branch: []const u8) !Oid {
    const started = try startHistory(dst, host, port, branch, .thin, null);
    defer started.conn.destroy();
    return fetchThinConnected(dst, started.conn, branch, started.tip);
}

const SeenObjectIds = std.AutoHashMap([Oid.len]u8, void);

fn queueManifest(batch: *WantBatch, seen: ?*SeenObjectIds, id: Oid) !void {
    const ids = seen orelse return;
    if ((try ids.getOrPut(id.bytes)).found_existing) return;
    try batch.add(id);
}

fn fetchThinTrees(batch: *WantBatch, seen: *SeenTrees, manifests: ?*SeenObjectIds, trees: []const Oid) !void {
    const dst = batch.dst;
    const alloc = dst.alloc;
    var pending: std.ArrayList(TreeNode) = .empty;
    defer pending.deinit(alloc);
    for (trees) |id| try pending.append(alloc, .{ .id = id });
    var offset: usize = 0;
    while (offset < pending.items.len) {
        const end = offset + @min(want_batch_size, pending.items.len - offset);
        for (pending.items[offset..end]) |node| {
            if (!seen.contains(node.id.bytes)) try batch.add(node.id);
        }
        try batch.flush();
        while (offset < end) : (offset += 1) {
            const node = pending.items[offset];
            if (seen.get(node.id.bytes)) |kind| {
                if (node.directory and kind != .directory) return Store.Error.CorruptObject;
                continue;
            }
            const raw = try dst.readRawLocal(node.id);
            defer alloc.free(raw);
            const kind = try treeKind(raw, node);
            try seen.put(node.id.bytes, kind);
            if (kind == .directory) {
                var entries = try object.Directory.Iterator.init(raw);
                while (try entries.next()) |entry| {
                    if (entry.mode == null) {
                        try pending.append(alloc, .{ .id = entry.id, .directory = true });
                    } else {
                        try queueManifest(batch, manifests, entry.id);
                    }
                }
            } else {
                const tree = try object.Tree.decode(alloc, raw);
                defer object.freeTree(alloc, tree);
                for (tree.entries) |entry| try queueManifest(batch, manifests, entry.blob);
            }
        }
    }
    try batch.flush();
}

fn fetchThinConnected(dst: *Store, c: *Conn, branch: []const u8, tip: Oid) !Oid {
    const alloc = dst.alloc;
    var filled: Filled = .{};
    var batch: WantBatch = .{ .conn = c, .dst = dst, .filled = &filled, .required = true };

    var seen = SeenObjectIds.init(alloc);
    defer seen.deinit();
    var seen_trees = SeenTrees.init(alloc);
    defer seen_trees.deinit();
    var manifests = SeenObjectIds.init(alloc);
    defer manifests.deinit();
    var stack: std.ArrayList(Oid) = .empty;
    defer stack.deinit(alloc);
    try stack.append(alloc, tip);

    const others = c.readRefs(alloc) catch try alloc.alloc(RefTip, 0);
    defer {
        freeRefTips(alloc, others);
        alloc.free(others);
    }
    for (others) |r| {
        if (std.mem.eql(u8, r.name, branch)) continue;
        try stack.append(alloc, r.tip);
    }

    var head_tree: ?Oid = null;
    var trees: [want_batch_size]Oid = undefined;
    var tree_count: usize = 0;
    while (stack.pop()) |o| {
        if (o.isZero()) continue;
        if ((try seen.getOrPut(o.bytes)).found_existing) continue;
        const change = try fetchChange(c, dst, o, &filled);
        defer object.freeChange(alloc, change);
        for (change.parents) |p| try stack.append(alloc, p);
        if (head_tree == null and o.eql(tip)) head_tree = change.tree;
        if (seen_trees.contains(change.tree.bytes)) continue;
        trees[tree_count] = change.tree;
        tree_count += 1;
        if (tree_count == trees.len) {
            try fetchThinTrees(&batch, &seen_trees, &manifests, &trees);
            tree_count = 0;
        }
    }
    try fetchThinTrees(&batch, &seen_trees, &manifests, trees[0..tree_count]);

    {
        const t = head_tree orelse return Error.ObjectMissing;
        seen.clearRetainingCapacity();
        const tree = try dst.readTree(t);
        defer object.freeTree(alloc, tree);
        for (tree.entries) |e| {
            if ((try seen.getOrPut(e.blob.bytes)).found_existing) continue;
            const raw = try dst.readRawLocal(e.blob);
            defer alloc.free(raw);
            const blob = try object.Blob.decode(alloc, raw);
            defer alloc.free(blob.chunks);
            for (blob.chunks) |ch| try batch.add(ch);
        }
        try batch.flush();
    }

    for (others) |r| {
        if (dst.has(r.tip)) try dst.updateRef(r.name, r.tip);
    }
    try dst.updateRef(branch, tip);
    return tip;
}

fn storeWant(c: *Conn, dst: *Store, o: Oid) !void {
    if (dst.has(o)) return;
    const raw = try c.want(dst.alloc, o);
    defer dst.alloc.free(raw);
    try dst.writeRawMatching(o, raw);
}

/// TCP counterpart of `fetchObject`: pull a single object over the socket.
pub fn fetchObjectTcp(dst: *Store, host: []const u8, port: u16, o: Oid) !void {
    const c = try Conn.openHost(dst.io, dst.alloc, host, port);
    defer c.destroy();
    try storeWant(c, dst, o);
}

/// TCP counterpart of `fetchSparse`: sparse pull over the socket. Returns the
/// change Oid; leaves `dst` with a partial (prefix-only) tree.
pub fn fetchSparseTcp(dst: *Store, host: []const u8, port: u16, branch: []const u8, path_prefix: []const u8) !Oid {
    const started = try startHistory(dst, host, port, branch, .sparse, null);
    const c = started.conn;
    defer c.destroy();

    const change_oid = started.tip;
    try storeWant(c, dst, change_oid);

    const change_raw = try dst.readRaw(change_oid);
    defer dst.alloc.free(change_raw);
    const change = try object.Change.decode(dst.alloc, change_raw);
    defer object.freeChange(dst.alloc, change);

    var filled: Filled = .{};
    var batch: WantBatch = .{ .conn = c, .dst = dst, .filled = &filled, .required = true };
    var seen_trees = SeenTrees.init(dst.alloc);
    defer seen_trees.deinit();
    try fetchThinTrees(&batch, &seen_trees, null, &.{change.tree});
    const tree = try dst.readTree(change.tree);
    defer object.freeTree(dst.alloc, tree);

    for (tree.entries) |e| {
        if (!std.mem.startsWith(u8, e.path, path_prefix)) continue;
        try storeWant(c, dst, e.blob);
        const blob_raw = try dst.readRaw(e.blob);
        defer dst.alloc.free(blob_raw);
        const blob = try object.Blob.decode(dst.alloc, blob_raw);
        defer dst.alloc.free(blob.chunks);
        for (blob.chunks) |ch| try storeWant(c, dst, ch);
    }

    try dst.updateRef(branch, change_oid);
    return change_oid;
}

// --- tests ---

const testing = std.testing;

const Fixture = struct {
    docs_blob: Oid,
    src_chunk: Oid,
    docs_chunk: Oid,
    change_oid: Oid,
};

/// Build a source repo with files under docs/ and src/, a tree, a change, and
/// a "main" ref. Returns Oids useful for sparse assertions.
fn buildSource(st: *Store) !Fixture {
    const alloc = st.alloc;

    const src_a = repeat("fn main() void {}\n", 64);
    const src_b = repeat("pub const x = 42;\n", 64);
    const docs_a = repeat("# superdetermine docs\n", 64);

    const src_a_blob = try st.writeFileContent(src_a);
    const src_b_blob = try st.writeFileContent(src_b);
    const docs_blob = try st.writeFileContent(docs_a);

    var entries = [_]object.TreeEntry{
        .{ .mode = .regular, .path = "docs/intro.md", .blob = docs_blob },
        .{ .mode = .regular, .path = "src/lib.zig", .blob = src_b_blob },
        .{ .mode = .regular, .path = "src/main.zig", .blob = src_a_blob },
    };
    std.mem.sort(object.TreeEntry, &entries, {}, object.Tree.lessThan);
    const tree_oid = try st.writeTree(.{ .entries = &entries });

    const change = object.Change{
        .tree = tree_oid,
        .parents = &[_]Oid{},
        .change_id = @as([16]u8, @splat(1)),
        .timestamp = 1_700_000_000,
        .tz_offset_min = 0,
        .author = "Tester <t@example.com>",
        .message = "seed",
    };
    const change_oid = try st.writeChange(change);
    try st.updateRef("main", change_oid);

    // grab a representative chunk oid from a src blob and a docs blob
    const src_raw = try st.readRaw(src_a_blob);
    defer alloc.free(src_raw);
    const src_blob = try object.Blob.decode(alloc, src_raw);
    defer alloc.free(src_blob.chunks);

    const docs_raw = try st.readRaw(docs_blob);
    defer alloc.free(docs_raw);
    const docs_blob_dec = try object.Blob.decode(alloc, docs_raw);
    defer alloc.free(docs_blob_dec.chunks);

    return .{
        .docs_blob = docs_blob,
        .src_chunk = src_blob.chunks[0],
        .docs_chunk = docs_blob_dec.chunks[0],
        .change_oid = change_oid,
    };
}

fn grDirPath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) ![:0]u8 {
    return tmp.dir.realPathFileAlloc(std.testing.io, store.dir_name, alloc);
}

fn directoryChange(st: *Store, tree: Oid, parents: []const Oid, seed: u8) !Oid {
    return st.writeChange(.{
        .tree = tree,
        .parents = parents,
        .change_id = @splat(seed),
        .timestamp = seed,
        .tz_offset_min = 0,
        .author = "Tester <test@example.com>",
        .message = "directory transfer",
    });
}

test "native sparse transfer keeps directory metadata and repairs preexisting history" {
    const io = testing.io;
    const alloc = testing.allocator;
    var source = testing.tmpDir(.{});
    defer source.cleanup();
    var target = testing.tmpDir(.{});
    defer target.cleanup();
    var src = try Store.init(io, alloc, source.dir);
    defer src.deinit();
    var dst = try Store.init(io, alloc, target.dir);
    defer dst.deinit();

    try src.beginImportPack();
    const doc_blob = try src.writeFileContent("documentation");
    const file_blob = try src.writeFileContent("selected file");
    const history_blob = try src.writeFileContent("history only");
    const docs = try src.writeDirectory(&.{.{ .name = "notes", .mode = .regular, .id = doc_blob }});
    const leaf = try src.writeDirectory(&.{.{ .name = "file", .mode = .regular, .id = file_blob }});
    const old_leaf = try src.writeDirectory(&.{.{ .name = "state", .mode = .regular, .id = history_blob }});
    const old_root = try src.writeDirectory(&.{.{ .name = "history", .mode = null, .id = old_leaf }});
    const old = try directoryChange(&src, old_root, &.{}, 1);
    const head_root = try src.writeDirectory(&.{
        .{ .name = "alias", .mode = null, .id = leaf },
        .{ .name = "manual", .mode = null, .id = docs },
        .{ .name = "src", .mode = null, .id = leaf },
    });
    const head = try directoryChange(&src, head_root, &.{old}, 2);
    try src.finishImportPack();
    try src.updateRef("main", head);

    _ = try transfer(&src, &dst, "main", "src/fi");
    try testing.expect(dst.has(head_root) and dst.has(leaf) and dst.has(docs));
    try testing.expect(dst.has(file_blob) and dst.has(Oid.ofBytes("selected file")));
    try testing.expect(!dst.has(doc_blob) and !dst.has(Oid.ofBytes("documentation")));
    const flat = try dst.readTree(head_root);
    defer object.freeTree(alloc, flat);
    try testing.expectEqual(@as(usize, 3), flat.entries.len);

    try copyObject(&src, &dst, old);
    try copyObject(&src, &dst, old_root);
    try testing.expect(!dst.has(old_leaf));
    _ = try copyHistory(&src, &dst, "main");
    try testing.expect(dst.has(old_leaf) and dst.has(Oid.ofBytes("history only")));
}

test "TCP thin transfer does not publish a ref with a missing historical directory" {
    const io = testing.io;
    const alloc = testing.allocator;
    var source = testing.tmpDir(.{});
    defer source.cleanup();
    var target = testing.tmpDir(.{});
    defer target.cleanup();
    var src = try Store.init(io, alloc, source.dir);
    defer src.deinit();
    var dst = try Store.init(io, alloc, target.dir);
    defer dst.deinit();
    const broken_root = try src.writeDirectory(&.{.{ .name = "missing", .mode = null, .id = Oid.ofBytes("missing directory") }});
    const old = try directoryChange(&src, broken_root, &.{}, 1);
    const flat = try src.writeTree(.{ .entries = &.{} });
    const head = try directoryChange(&src, flat, &.{old}, 2);
    try src.updateRef("main", head);
    const regular = try directoryChange(&src, flat, &.{}, 3);
    try src.updateRef("regular", regular);
    try copyObject(&src, &dst, broken_root);

    const addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const conn = try Conn.openHost(io, alloc, "127.0.0.1", listener.socket.address.getPort());
    const stream = listener.accept(io) catch |err| {
        conn.destroy();
        return err;
    };
    defer stream.close(io);
    var legacy = LegacyHistory.init(alloc);
    defer legacy.deinit();
    var thread: ?std.Thread = null;
    defer {
        conn.destroy();
        if (thread) |worker| worker.join();
    }
    thread = try std.Thread.spawn(.{}, serveConn, .{ &src, stream, &legacy });
    try testing.expectError(Error.ObjectMissing, conn.requestHistory("main", .sparse, false));
    try testing.expect(regular.eql(try conn.requestHistory("regular", .thin, false)));
    const advertised = try conn.readRefs(alloc);
    defer {
        freeRefTips(alloc, advertised);
        alloc.free(advertised);
    }
    try testing.expectEqual(@as(usize, 1), advertised.len);
    try testing.expectEqualStrings("regular", advertised[0].name);
    try testing.expectError(Error.ObjectMissing, fetchThinConnected(&dst, conn, "main", try conn.requestHistory("main", .thin, true)));
    try testing.expect(!dst.refExists("main"));
    try testing.expect(!dst.refExists("regular"));
}

test "fetchSparse pulls only the prefix subtree" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();

    var src = try Store.init(io, alloc, tmp_a.dir);
    defer src.deinit();
    const fx = try buildSource(&src);

    var dst = try Store.init(io, alloc, tmp_b.dir);
    defer dst.deinit();

    const src_gr = try grDirPath(alloc, &tmp_a);
    defer alloc.free(src_gr);

    const got = try fetchSparse(&dst, src_gr, "main", "src/");
    try testing.expect(got.eql(fx.change_oid));

    // change + root tree copied
    try testing.expect(dst.has(fx.change_oid));
    const dst_change = try dst.readChange(fx.change_oid);
    defer object.freeChange(alloc, dst_change);
    try testing.expect(dst.has(dst_change.tree));

    // ref updated in dst
    const dst_ref = try dst.readRef("main");
    try testing.expect(dst_ref.eql(fx.change_oid));

    // src/ files are fully hydrated: readFileContent works
    const tree = try dst.readTree(dst_change.tree);
    defer object.freeTree(alloc, tree);
    for (tree.entries) |e| {
        if (!std.mem.startsWith(u8, e.path, "src/")) continue;
        const content = try dst.readFileContent(e.blob);
        alloc.free(content);
    }

    // a src chunk is present; a docs chunk is genuinely MISSING → sparse
    try testing.expect(dst.has(fx.src_chunk));
    try testing.expect(!dst.has(fx.docs_chunk));
    try testing.expect(!dst.has(fx.docs_blob));
}

test "fetchObject copies a single object" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();

    var src = try Store.init(io, alloc, tmp_a.dir);
    defer src.deinit();
    const fx = try buildSource(&src);

    var dst = try Store.init(io, alloc, tmp_b.dir);
    defer dst.deinit();

    const src_gr = try grDirPath(alloc, &tmp_a);
    defer alloc.free(src_gr);

    try testing.expect(!dst.has(fx.docs_blob));
    try fetchObject(&dst, src_gr, fx.docs_blob);
    try testing.expect(dst.has(fx.docs_blob));

    // idempotent
    try fetchObject(&dst, src_gr, fx.docs_blob);
    try testing.expect(dst.has(fx.docs_blob));
}

test "pushSparse is the symmetric reverse" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();

    var src = try Store.init(io, alloc, tmp_a.dir);
    defer src.deinit();
    const fx = try buildSource(&src);

    var dst = try Store.init(io, alloc, tmp_b.dir);
    defer dst.deinit();

    const dst_gr = try grDirPath(alloc, &tmp_b);
    defer alloc.free(dst_gr);

    const got = try pushSparse(&src, dst_gr, "main", "docs/");
    try testing.expect(got.eql(fx.change_oid));
    try testing.expect(dst.has(fx.change_oid));
    try testing.expect(dst.has(fx.docs_chunk));
    try testing.expect(!dst.has(fx.src_chunk));
}

test "reference tcp transport symbols" {
    // Type-check the TCP transport without opening sockets.
    _ = &serve;
    _ = &fetchObjectTcp;
    _ = &fetchSparseTcp;
}

fn tcpServerThread(st: *Store, port: u16) void {
    serve(st, port) catch {};
}

fn legacyPeer(st: *Store, listener: *net.Server, tried_modern: *bool, used_legacy: *bool) void {
    {
        const rejected = listener.accept(st.io) catch return;
        defer rejected.close(st.io);
        var buffer: [line_buf_len]u8 = undefined;
        var reader = rejected.reader(st.io, &buffer);
        const line = readLine(&reader.interface) catch return;
        tried_modern.* = std.mem.eql(u8, line, "REF2 main");
    }

    const stream = listener.accept(st.io) catch return;
    defer stream.close(st.io);
    var legacy = LegacyHistory.init(st.alloc);
    defer legacy.deinit();
    serveConn(st, stream, &legacy);
    used_legacy.* = legacy.proofs.count() != 0;
}

test "TCP sparse clients reconnect to a legacy server without a capability exchange" {
    const io = testing.io;
    const alloc = testing.allocator;
    var source = testing.tmpDir(.{});
    defer source.cleanup();
    var target = testing.tmpDir(.{});
    defer target.cleanup();
    var src = try Store.init(io, alloc, source.dir);
    defer src.deinit();
    var dst = try Store.init(io, alloc, target.dir);
    defer dst.deinit();
    const fixture = try buildSource(&src);

    const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var tried_modern = false;
    var used_legacy = false;
    try group.concurrent(io, legacyPeer, .{ &src, &listener, &tried_modern, &used_legacy });
    const tip = try fetchSparseTcp(&dst, "127.0.0.1", listener.socket.address.getPort(), "main", "src/");
    try group.await(io);
    try testing.expect(tried_modern);
    try testing.expect(used_legacy);
    try testing.expect(tip.eql(fixture.change_oid));
    try testing.expect(dst.has(fixture.src_chunk) and !dst.has(fixture.docs_chunk));
}

test "TCP object batches handle missing and duplicate replies across batches" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp_a = testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = testing.tmpDir(.{});
    defer tmp_b.cleanup();
    var src = try Store.init(io, alloc, tmp_a.dir);
    defer src.deinit();
    var dst = try Store.init(io, alloc, tmp_b.dir);
    defer dst.deinit();

    const large = try alloc.alloc(u8, 512 * 1024);
    defer alloc.free(large);
    @memset(large, 'x');
    var ids: [want_batch_size + 1]Oid = undefined;
    ids[0] = try src.writeRaw(large);
    for (ids[1..], 1..) |*id, i| id.* = try src.writeRaw(&.{@intCast(i)});
    const addr: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const c = try Conn.openHost(io, alloc, "127.0.0.1", listener.socket.address.getPort());
    const stream = listener.accept(io) catch |err| {
        c.destroy();
        return err;
    };
    defer stream.close(io);
    var legacy = LegacyHistory.init(alloc);
    defer legacy.deinit();
    const thread = std.Thread.spawn(.{}, serveConn, .{ &src, stream, &legacy }) catch |err| {
        c.destroy();
        return err;
    };
    defer {
        c.destroy();
        thread.join();
    }

    var filled: Filled = .{};
    var batch: WantBatch = .{ .conn = c, .dst = &dst, .filled = &filled };
    try batch.add(Oid.zero());
    try batch.add(ids[0]);
    for (ids) |id| try batch.add(id);
    try batch.flush();
    try testing.expectEqual(@as(usize, ids.len), filled.objects);
    try testing.expectEqual(@as(u64, large.len + ids.len - 1), filled.bytes);
    for (ids, 0..) |id, i| {
        const raw = try dst.readRawLocal(id);
        defer alloc.free(raw);
        const expected: []const u8 = if (i == 0) large else &.{@intCast(i)};
        try testing.expectEqualSlices(u8, expected, raw);
    }
}

test "TCP sparse roundtrip (live socket)" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();

    var src = try Store.init(io, alloc, tmp_a.dir);
    defer src.deinit();
    const fx = try buildSource(&src);

    var dst = try Store.init(io, alloc, tmp_b.dir);
    defer dst.deinit();

    const port: u16 = 47821;
    const th = try std.Thread.spawn(.{}, tcpServerThread, .{ &src, port });
    th.detach();

    var attempt: usize = 0;
    const got = while (attempt < 100) : (attempt += 1) {
        if (fetchSparseTcp(&dst, "127.0.0.1", port, "main", "src/")) |g| break g else |e| {
            if (attempt == 99) return e;
            io.sleep(std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
    } else return error.CouldNotConnect;

    try testing.expect(got.eql(fx.change_oid));
    try testing.expect(dst.has(fx.change_oid));
    try testing.expect(dst.has(fx.src_chunk));
    try testing.expect(!dst.has(fx.docs_chunk));
}
