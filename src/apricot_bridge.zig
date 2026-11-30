const std = @import("std");
const apricot = @import("apricot");
const proc = @import("proc.zig");
const net = @import("net.zig");
const oid = @import("oid.zig");
const store = @import("store.zig");
const keyring = @import("keyring.zig");

pub const Published = apricot.git_forge.Published;
pub const Fetched = apricot.git_forge.Fetched;
pub const Collaboration = apricot.collaboration;
pub const ForgeDrivers = apricot.forge_drivers;
pub const Oid = oid.Oid;
pub const Store = store.Store;

pub fn signature(author: []const u8) apricot.git_forge.Signature {
    const value = std.mem.trim(u8, author, " \t");
    if (std.mem.lastIndexOfScalar(u8, value, '<')) |left| {
        if (std.mem.lastIndexOfScalar(u8, value, '>')) |right| {
            if (right == value.len - 1 and right > left + 1) {
                const name = std.mem.trim(u8, value[0..left], " \t");
                return .{
                    .name = if (name.len == 0) "superdetermine" else name,
                    .email = value[left + 1 .. right],
                };
            }
        }
    }
    return .{
        .name = if (value.len == 0) "superdetermine" else value,
        .email = "none@superdetermine",
    };
}

/// What the server said about the last failed request, for the message the user
/// actually reads. Same shape as `git.lastError()`: the CLI is one request at a
/// time, so the detail belongs beside the error rather than threaded through
/// every signature.
var last_failure: apricot.git_transport.Failure = .{};

pub fn lastStatus() u16 {
    return last_failure.status;
}

pub fn lastDetail() []const u8 {
    return last_failure.detail();
}

/// Credentials never travel over cleartext.
///
/// A token in a `Basic` header on `http://` is a token handed to anybody on the
/// path. git refuses this by default too; a plain-HTTP remote is still usable,
/// it just goes unauthenticated and gets an honest 401 rather than a leak.
fn allowsCredentials(remote: []const u8) bool {
    return !std.ascii.startsWithIgnoreCase(remote, "http://");
}

const Authentication = enum { anonymous, configured };

const Session = struct {
    allocator: std.mem.Allocator,
    client: apricot.git_http.Client,
    owned_token: ?[]u8,
    helper: ?proc.Cred,

    fn init(allocator: std.mem.Allocator, io: std.Io, remote: []const u8, authentication: Authentication) Session {
        var owned_token: ?[]u8 = null;
        var helper: ?proc.Cred = null;
        const credentials: ?apricot.http_client.Credentials = if (authentication == .anonymous or !allowsCredentials(remote))
            null
        else if (proc.envToken()) |token| .{
            .username = "apricot",
            .password = std.mem.span(token),
        } else if (proc.githubAuthToken(allocator, remote)) |token| blk: {
            owned_token = token;
            break :blk .{ .username = "x-access-token", .password = token };
        } else if (proc.credentialFill(remote)) |cred| blk: {
            // Whatever git already knows: the keychain, a helper, a .netrc. Not
            // reaching for this is why every forge that is not GitHub answered
            // a perfectly good push with 401.
            helper = cred;
            break :blk .{ .username = cred.user, .password = cred.pass };
        } else null;
        last_failure = .{};
        return .{
            .allocator = allocator,
            .client = .{ .allocator = allocator, .io = io, .credentials = credentials },
            .owned_token = owned_token,
            .helper = helper,
        };
    }

    fn deinit(self: *Session) void {
        self.client.deinit();
        if (self.owned_token) |token| {
            @memset(token, 0);
            self.allocator.free(token);
        }
        if (self.helper) |cred| {
            @memset(cred.pass, 0);
            cred.free();
        }
    }

    fn smart(self: *Session, allocator: std.mem.Allocator, remote: []const u8) apricot.git_transport.SmartHttp {
        return .{
            .allocator = allocator,
            .http = self.client.http(),
            .base_url = remote,
            .failure = &last_failure,
        };
    }
};

pub fn publish(
    allocator: std.mem.Allocator,
    io: std.Io,
    remote: []const u8,
    branch: []const u8,
    repository_path: []const u8,
    projection_message: []const u8,
    commit_signature: apricot.git_forge.Signature,
    timestamp: i64,
) !Published {
    var captured = try apricot.sdt_codec.capture(allocator, io, repository_path, remote);
    defer captured.deinit(allocator);
    const projection = try projectionWithoutSealed(allocator, io, repository_path, captured.projection);
    defer allocator.free(projection);
    var session = Session.init(allocator, io, remote, .configured);
    defer session.deinit();
    const published = try apricot.git_forge.publish(
        allocator,
        session.smart(allocator, remote),
        branch,
        captured.encoded.bytes,
        captured.encoded.root,
        projection,
        projection_message,
        commit_signature,
        timestamp,
    );
    holdCarrierAt(io, repository_path, allocator, remote, branch, captured.encoded.bytes) catch {};
    return published;
}

fn projectionWithoutSealed(
    allocator: std.mem.Allocator,
    io: std.Io,
    repository_path: []const u8,
    entries: []const apricot.git_forge.ProjectionEntry,
) ![]apricot.git_forge.ProjectionEntry {
    const sealed = try keyring.sealedPathsAt(io, allocator, repository_path);
    defer keyring.freePaths(allocator, sealed);
    var kept: std.ArrayList(apricot.git_forge.ProjectionEntry) = .empty;
    errdefer kept.deinit(allocator);
    for (entries) |entry| {
        var omit = false;
        for (sealed) |path| {
            if (std.mem.eql(u8, path, entry.path)) omit = true;
        }
        if (!omit) try kept.append(allocator, entry);
    }
    return kept.toOwnedSlice(allocator);
}

pub fn fetch(allocator: std.mem.Allocator, io: std.Io, remote: []const u8, branch: []const u8) !Fetched {
    var session = Session.init(allocator, io, remote, .configured);
    defer session.deinit();
    return apricot.git_forge.fetch(allocator, session.smart(allocator, remote), branch);
}

const CloneDiscovery = struct {
    const Transport = apricot.git_transport;
    const Advertisement = struct {
        url: []u8,
        response: Transport.HttpResponse,
    };

    allocator: std.mem.Allocator,
    upstream: Transport.Http,
    advertisement: ?Advertisement = null,

    fn clear(self: *CloneDiscovery) void {
        if (self.advertisement) |available| self.allocator.free(available.url);
        self.advertisement = null;
    }

    fn request(context: *anyopaque, value: Transport.HttpRequest) !Transport.HttpResponse {
        const self: *CloneDiscovery = @ptrCast(@alignCast(context));
        if (self.advertisement) |available| {
            const reuse = value.method == .get and
                std.mem.eql(u8, available.url, value.url) and
                available.response.body.len <= value.max_response_bytes;
            self.clear();
            if (reuse) return available.response;
        }

        const response = try self.upstream.request(value);
        if (value.method == .get and response.status == 200) {
            if (self.allocator.dupe(u8, value.url)) |url| {
                self.advertisement = .{ .url = url, .response = response };
            } else |_| {}
        }
        return response;
    }
};

fn fetchDefaultWithTransport(allocator: std.mem.Allocator, upstream: apricot.git_transport.SmartHttp) !Fetched {
    var discovery = CloneDiscovery{ .allocator = allocator, .upstream = upstream.http };
    defer discovery.clear();
    var smart = upstream;
    smart.http = .{ .context = &discovery, .request_fn = CloneDiscovery.request };
    const branch = try apricot.git_forge.defaultBranch(allocator, smart);
    defer allocator.free(branch);
    return apricot.git_forge.fetch(allocator, smart, branch);
}

pub fn fetchDefault(allocator: std.mem.Allocator, io: std.Io, remote: []const u8) !Fetched {
    // A clone of a public repository must not consult a credential helper or
    // attach stale credentials. GitHub rejects an otherwise public request
    // when it carries invalid Basic authentication. Probe anonymously first;
    // private repositories get one configured-credential retry after an auth
    // challenge or the concealed 404 that GitHub uses for private repositories.
    var anonymous = Session.init(allocator, io, remote, .anonymous);
    defer anonymous.deinit();
    return fetchDefaultWithTransport(allocator, anonymous.smart(allocator, remote)) catch |err| {
        // GitHub conceals private repositories as 404, so a configured retry is
        // also required for RepositoryNotFound. A real missing repository costs
        // one credential lookup because those cases are indistinguishable.
        if (err != error.AuthenticationRequired and err != error.RepositoryNotFound) return err;
        var authenticated = Session.init(allocator, io, remote, .configured);
        defer authenticated.deinit();
        return fetchDefaultWithTransport(allocator, authenticated.smart(allocator, remote));
    };
}

pub fn restore(
    allocator: std.mem.Allocator,
    io: std.Io,
    destination: []const u8,
    fetched: Fetched,
) !void {
    var decoded = try decodeSdtCarrier(allocator, fetched);
    defer decoded.deinit(allocator);
    try apricot.sdt_adapter.restoreRepository(allocator, io, destination, decoded.manifest.objects[0].bytes);
}

const fetched_file = "apricot-fetched";
const carrier_prefix = "apricot-carrier-";

const GitOid = apricot.git_transport.Oid;

const Remembered = struct {
    carrier: GitOid,
    tip: Oid,
};

fn fetchedKey(remote: []const u8, branch: []const u8) [64]u8 {
    var h = std.crypto.hash.Blake3.init(.{});
    h.update(remote);
    h.update(&[_]u8{0});
    h.update(branch);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn carrierFileName(buf: *[carrier_prefix.len + 64]u8, key: *const [64]u8) []const u8 {
    @memcpy(buf[0..carrier_prefix.len], carrier_prefix);
    @memcpy(buf[carrier_prefix.len..], key);
    return buf;
}

fn remembered(destination: *Store, allocator: std.mem.Allocator, key: *const [64]u8) ?Remembered {
    const data = destination.root.readFileAlloc(destination.io, fetched_file, allocator, .unlimited) catch return null;
    defer allocator.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        const k = it.next() orelse continue;
        const carrier = it.next() orelse continue;
        const tip = it.next() orelse continue;
        if (!std.mem.eql(u8, k, key)) continue;
        return .{
            .carrier = GitOid.fromHex(carrier) catch return null,
            .tip = Oid.fromHex(tip) catch return null,
        };
    }
    return null;
}

fn remember(destination: *Store, allocator: std.mem.Allocator, key: *const [64]u8, carrier: GitOid, tip: Oid) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (destination.root.readFileAlloc(destination.io, fetched_file, allocator, .unlimited)) |data| {
        defer allocator.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0 or std.mem.startsWith(u8, t, key)) continue;
            try out.appendSlice(allocator, t);
            try out.append(allocator, '\n');
        }
    } else |_| {}
    var carrier_hex: [40]u8 = undefined;
    var hex: [Oid.len * 2]u8 = undefined;
    try out.print(allocator, "{s} {s} {s}\n", .{ key, carrier.format(&carrier_hex), tip.toHex(&hex) });
    try destination.writeFileAtomic(fetched_file, out.items);
}

fn heldCarrier(root: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, key: *const [64]u8) ?[]u8 {
    var buf: [carrier_prefix.len + 64]u8 = undefined;
    return root.readFileAlloc(io, carrierFileName(&buf, key), allocator, .unlimited) catch null;
}

fn holdCarrier(root: std.Io.Dir, io: std.Io, key: *const [64]u8, bytes: []const u8) !void {
    var buf: [carrier_prefix.len + 64]u8 = undefined;
    try root.writeFile(io, .{ .sub_path = carrierFileName(&buf, key), .data = bytes });
}

fn holdCarrierAt(io: std.Io, repository_path: []const u8, allocator: std.mem.Allocator, remote: []const u8, branch: []const u8, bytes: []const u8) !void {
    const store_path = try std.fs.path.join(allocator, &.{ repository_path, store.dir_name });
    defer allocator.free(store_path);
    var root = try std.Io.Dir.openDirAbsolute(io, store_path, .{});
    defer root.close(io);
    try holdCarrier(root, io, &fetchedKey(remote, branch), bytes);
}

pub fn fetchInto(
    allocator: std.mem.Allocator,
    io: std.Io,
    remote: []const u8,
    branch: []const u8,
    destination: *Store,
    destination_ref: []const u8,
) !Oid {
    var session = Session.init(allocator, io, remote, .configured);
    defer session.deinit();
    const smart = session.smart(allocator, remote);

    const key = fetchedKey(remote, branch);
    const known = remembered(destination, allocator, &key);
    const held = heldCarrier(destination.root, io, allocator, &key);
    defer if (held) |h| allocator.free(h);
    const known_commit: ?GitOid = if (known) |k| (if (destination.has(k.tip)) k.carrier else null) else null;

    const outcome = try apricot.git_forge.fetchWith(allocator, smart, branch, .{
        .known_carrier_commit = known_commit,
        .known_carrier_bytes = held,
    });
    defer outcome.deinit(allocator);
    const fetched = switch (outcome) {
        .unchanged => {
            const tip = known.?.tip;
            try destination.updateRef(destination_ref, tip);
            return tip;
        },
        .fetched => |f| f,
    };

    const tip = try importCarrierSnapshot(allocator, fetched, branch, destination);
    try destination.updateRef(destination_ref, tip);
    remember(destination, allocator, &key, fetched.carrier_commit, tip) catch {};
    holdCarrier(destination.root, io, &key, fetched.carrier_bytes) catch {};
    return tip;
}

pub const Filled = struct {
    objects: usize = 0,
    bytes: u64 = 0,
};

pub fn fetchObjects(
    allocator: std.mem.Allocator,
    io: std.Io,
    remote: []const u8,
    into: ?*Store,
    ids: []const Oid,
    held: ?[]bool,
) !Filled {
    const fetched = try fetchDefault(allocator, io, remote);
    defer fetched.deinit(allocator);
    return selectObjects(allocator, fetched, into, ids, held);
}

fn archivePathOrder(path: []const u8, entry: apricot.sdt_adapter.Entry) std.math.Order {
    return std.mem.order(u8, path, entry.path);
}

fn archiveEntry(archive: apricot.sdt_adapter.Archive, path: []const u8) ?apricot.sdt_adapter.Entry {
    const index = std.sort.binarySearch(apricot.sdt_adapter.Entry, archive.entries, path, archivePathOrder) orelse return null;
    return archive.entries[index];
}

fn archiveFile(archive: apricot.sdt_adapter.Archive, path: []const u8) ?[]const u8 {
    const entry = archiveEntry(archive, path) orelse return null;
    return if (entry.kind == .file) entry.data else null;
}

fn archiveObject(archive: apricot.sdt_adapter.Archive, o: Oid) ?[]const u8 {
    var hex_buf: [Oid.len * 2]u8 = undefined;
    const hex = o.toHex(&hex_buf);
    var path_buf: [store.dir_name.len + "/objects//".len + Oid.len * 2]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, store.dir_name ++ "/objects/{s}/{s}", .{ hex[0..2], hex[2..] }) catch unreachable;
    return archiveFile(archive, path);
}

const ArchiveSource = struct {
    alloc: std.mem.Allocator,
    archive: apricot.sdt_adapter.Archive,
    destination: *Store,

    fn refData(self: ArchiveSource, branch: []const u8) !?[]const u8 {
        var path_buf: [store.dir_name.len + 1 + 256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, store.dir_name ++ "/refs/heads/{s}", .{branch});
        return archiveFile(self.archive, path);
    }

    pub fn readRef(self: ArchiveSource, branch: []const u8) !Oid {
        return Store.parseRef((try self.refData(branch)) orelse return Store.Error.RefNotFound);
    }

    pub fn readRaw(self: ArchiveSource, o: Oid) ![]u8 {
        return self.destination.decodeStoredRaw(archiveObject(self.archive, o) orelse return Store.Error.ObjectNotFound);
    }
};

fn importCarrierSnapshot(allocator: std.mem.Allocator, fetched: Fetched, branch: []const u8, destination: *Store) !Oid {
    const archive = try decodeSdtArchive(allocator, fetched);
    defer archive.deinit(allocator);
    const source = ArchiveSource{ .alloc = destination.alloc, .archive = archive, .destination = destination };
    const head = archiveFile(archive, store.dir_name ++ "/HEAD") orelse return Store.Error.RefNotFound;
    const head_branch = try Store.parseHeadBranch(head);
    const native_branch = if ((source.refData(branch) catch null) != null) branch else head_branch;
    return net.transfer(source, destination, native_branch, "");
}

fn decodeSdtCarrier(allocator: std.mem.Allocator, fetched: Fetched) !apricot.carrier.OwnedManifest {
    if (!fetched.carrier_root.eql(apricot.carrier.computeRoot(fetched.carrier_bytes))) return error.RootMismatch;
    var decoded = try apricot.carrier.decode(allocator, fetched.carrier_bytes, .{});
    errdefer decoded.deinit(allocator);
    if (!std.mem.eql(u8, decoded.manifest.vcs, "superdetermine")) return error.WrongVcs;
    if (decoded.manifest.objects.len != 1) return error.InvalidSuperdetermineCarrier;
    if (!std.mem.eql(u8, decoded.manifest.objects[0].object_type, "application/vnd.apricot.superdetermine-archive-v1")) return error.InvalidSuperdetermineCarrier;
    return decoded;
}

fn decodeSdtArchive(allocator: std.mem.Allocator, fetched: Fetched) !apricot.sdt_adapter.Archive {
    var decoded = try decodeSdtCarrier(allocator, fetched);
    defer decoded.deinit(allocator);
    const archive = try apricot.sdt_adapter.decodeArchive(allocator, decoded.manifest.objects[0].bytes);
    errdefer archive.deinit(allocator);
    const metadata = archiveEntry(archive, store.dir_name) orelse return Store.Error.NotARepo;
    if (metadata.kind != .directory) return Store.Error.NotARepo;
    return archive;
}

fn selectObjects(allocator: std.mem.Allocator, fetched: Fetched, into: ?*Store, ids: []const Oid, held: ?[]bool) !Filled {
    const archive = try decodeSdtArchive(allocator, fetched);
    defer archive.deinit(allocator);

    var out: Filled = .{};
    for (ids, 0..) |o, i| {
        const object_data = archiveObject(archive, o);
        if (held) |h| h[i] = object_data != null;
        const stored = object_data orelse continue;
        const dst = into orelse continue;
        if (dst.has(o)) continue;
        out.bytes += try dst.importStoredRaw(stored);
        out.objects += 1;
    }
    return out;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "carrier object selection reports held ids and imports packed bytes" {
    const workspace = @import("workspace.zig");
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var src_dir = std.testing.tmpDir(.{});
    defer src_dir.cleanup();
    var dst_dir = std.testing.tmpDir(.{});
    defer dst_dir.cleanup();
    var src = try Store.init(io, alloc, src_dir.dir);
    defer src.deinit();
    var dst = try Store.init(io, alloc, dst_dir.dir);
    defer dst.deinit();

    const entries = try workspace.captureEntries(&src, src_dir.dir);
    defer workspace.freeTreeEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);

    const data = "compressible object\n" ** 512;
    const id = try src.writeRaw(data);
    try src_dir.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = data });
    const tip = try workspace.snapshot(&src, src_dir.dir, "Author <a@b>", "fixture", 1);
    const path = try src_dir.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(path);
    var captured = try apricot.sdt_codec.capture(alloc, io, path, "fixture");
    defer captured.deinit(alloc);
    const fetched: Fetched = .{
        .commit = .{ .bytes = @splat(0) },
        .carrier_commit = .{ .bytes = @splat(0) },
        .carrier_root = captured.encoded.root,
        .carrier_bytes = captured.encoded.bytes,
    };
    var mismatched = fetched;
    mismatched.carrier_root.bytes[0] ^= 1;
    try std.testing.expectError(error.RootMismatch, restore(alloc, io, path, mismatched));

    const ids = [_]Oid{ id, Oid.zero(), id };
    var held: [ids.len]bool = undefined;
    _ = try selectObjects(alloc, fetched, null, &ids, &held);
    try std.testing.expectEqualSlices(bool, &.{ true, false, true }, &held);
    const filled = try selectObjects(alloc, fetched, &dst, &ids, null);
    try std.testing.expectEqual(@as(usize, 1), filled.objects);
    try std.testing.expectEqual(@as(u64, data.len), filled.bytes);
    const raw = try dst.readRawLocal(id);
    defer alloc.free(raw);
    try std.testing.expectEqualStrings(data, raw);

    try std.testing.expect(tip.eql(try importCarrierSnapshot(alloc, fetched, "missing-branch", &dst)));
    try std.testing.expect(tip.eql(try dst.readRef("main")));
    const native_object = @import("object.zig");
    const change = try dst.readChange(tip);
    defer native_object.freeChange(alloc, change);
    const tree = try dst.readTree(change.tree);
    defer native_object.freeTree(alloc, tree);
    try std.testing.expectEqual(@as(usize, 1), tree.entries.len);
    try std.testing.expectEqualStrings("tracked.txt", tree.entries[0].path);
    const restored = try dst.readFileContent(tree.entries[0].blob);
    defer alloc.free(restored);
    try std.testing.expectEqualStrings(data, restored);
}

test "clone resolves the default branch and carrier from one advertisement" {
    const transport = apricot.git_transport;
    const alloc = std.testing.allocator;
    const Forge = struct {
        body: []const u8,
        discoveries: usize = 0,
        downloads: usize = 0,

        fn request(context: *anyopaque, value: transport.HttpRequest) !transport.HttpResponse {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (value.method == .post) {
                self.downloads += 1;
                try std.testing.expectEqualStrings("http://forge.test/example.git/git-upload-pack", value.url);
                try std.testing.expect(std.mem.indexOf(u8, value.body, "want 0123456789abcdef0123456789abcdef01234567") != null);
                return .{ .status = 503, .content_type = "text/plain", .body = "retry later" };
            }
            self.discoveries += 1;
            try std.testing.expectEqualStrings("http://forge.test/example.git/info/refs?service=git-upload-pack", value.url);
            return .{ .status = 200, .content_type = "application/x-git-upload-pack-advertisement", .body = self.body };
        }
    };

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try transport.appendPkt(&body, alloc, "# service=git-upload-pack\n", .{});
    try transport.appendFlush(&body, alloc);
    const sha = "1234567890abcdef1234567890abcdef12345678";
    try transport.appendPkt(&body, alloc, sha ++ " HEAD\x00symref=HEAD:refs/heads/feature/default\n", .{});
    try transport.appendPkt(&body, alloc, sha ++ " refs/heads/feature/default\n", .{});
    try transport.appendFlush(&body, alloc);

    var forge = Forge{ .body = body.items };
    const smart: transport.SmartHttp = .{
        .allocator = alloc,
        .http = .{ .context = &forge, .request_fn = Forge.request },
        .base_url = "http://forge.test/example.git",
    };
    try std.testing.expectError(error.MissingCarrierRef, fetchDefaultWithTransport(alloc, smart));
    try std.testing.expectEqual(@as(usize, 1), forge.discoveries);
    try std.testing.expectEqual(@as(usize, 0), forge.downloads);

    body.shrinkRetainingCapacity(body.items.len - 4);
    try transport.appendPkt(&body, alloc, "0123456789abcdef0123456789abcdef01234567 refs/apricot/carriers/feature/default\n", .{});
    try transport.appendFlush(&body, alloc);
    forge.body = body.items;
    try std.testing.expectError(error.ServerError, fetchDefaultWithTransport(alloc, smart));
    try std.testing.expectEqual(@as(usize, 2), forge.discoveries);
    try std.testing.expectEqual(@as(usize, 1), forge.downloads);
}

test "a sealed entry rides the carrier and never the projection" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const seal = @import("seal.zig");
    const workspace = @import("workspace.zig");
    const object = @import("object.zig");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs);
    const absz = try alloc.dupeZ(u8, abs);
    defer alloc.free(absz);
    _ = setenv("XDG_CONFIG_HOME", absz.ptr, 1);
    defer _ = unsetenv("XDG_CONFIG_HOME");

    try tmp.dir.createDirPath(io, "work");
    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);
    var source = try Store.init(io, alloc, work);
    defer source.deinit();

    const id = try keyring.createIdentity(io, alloc, true);
    var manifest = seal.Manifest.empty(alloc);
    defer manifest.deinit();
    _ = try manifest.addPath(".env");
    try manifest.putMember(io, seal.newRepoKey(io), "nico", id.publicId());
    try keyring.saveManifest(alloc, &source, &manifest);

    try work.writeFile(io, .{ .sub_path = "main.zig", .data = "pub fn main() void {}\n" });
    try work.writeFile(io, .{ .sub_path = ".env", .data = "API_KEY=sk-live-1\n" });
    _ = try workspace.snapshot(&source, work, "Nico <n@x>", "seal", 1_700_000_000);

    const work_path = try tmp.dir.realPathFileAlloc(io, "work", alloc);
    defer alloc.free(work_path);
    var captured = try apricot.sdt_codec.capture(alloc, io, work_path, "fixture");
    defer captured.deinit(alloc);
    for (captured.projection) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.path, ".env"));
        try std.testing.expect(std.mem.indexOf(u8, entry.data, "sk-live-1") == null);
    }

    const forged = [_]apricot.git_forge.ProjectionEntry{
        .{ .path = ".env", .kind = .file, .executable = false, .data = "leak" },
        .{ .path = "main.zig", .kind = .file, .executable = false, .data = "code" },
    };
    const filtered = try projectionWithoutSealed(alloc, io, work_path, &forged);
    defer alloc.free(filtered);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqualStrings("main.zig", filtered[0].path);

    try tmp.dir.createDirPath(io, "clone");
    const clone_path = try tmp.dir.realPathFileAlloc(io, "clone", alloc);
    defer alloc.free(clone_path);
    try restore(alloc, io, clone_path, .{
        .commit = .{ .bytes = @splat(0) },
        .carrier_commit = .{ .bytes = @splat(0) },
        .carrier_root = captured.encoded.root,
        .carrier_bytes = captured.encoded.bytes,
    });

    var clone = try tmp.dir.openDir(io, "clone", .{ .iterate = true });
    defer clone.close(io);
    try std.testing.expectError(error.FileNotFound, clone.access(io, ".env", .{}));
    var restored = try Store.open(io, alloc, clone);
    defer restored.deinit();
    const branch = try restored.headBranch();
    defer alloc.free(branch);
    const change = try restored.readChange(try restored.readRef(branch));
    defer object.freeChange(alloc, change);
    const tree = try restored.readTree(change.tree);
    defer object.freeTree(alloc, tree);
    var saw = false;
    for (tree.entries) |e| {
        if (!std.mem.eql(u8, e.path, ".env")) continue;
        saw = true;
        try std.testing.expectEqual(object.Mode.sealed, e.mode);
    }
    try std.testing.expect(saw);

    const arrived = try keyring.sealedPathsAt(io, alloc, clone_path);
    defer keyring.freePaths(alloc, arrived);
    try std.testing.expectEqual(@as(usize, 1), arrived.len);

    const out = try keyring.unsealAll(io, alloc, &restored, clone);
    try std.testing.expectEqual(@as(usize, 1), out.written);
    const plain = try clone.readFileAlloc(io, ".env", alloc, .unlimited);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("API_KEY=sk-live-1\n", plain);
}

test "a remembered carrier and its held bytes round-trip per remote and branch" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var st = try Store.init(io, alloc, tmp.dir);
    defer st.deinit();

    const remote = "https://example.com/plyght/superdetermine.git";
    const carrier_a = try GitOid.fromHex("0123456789abcdef0123456789abcdef01234567");
    const carrier_b = try GitOid.fromHex("89abcdef0123456789abcdef0123456789abcdef");
    const tip_a = Oid.ofBytes("a");
    const tip_b = Oid.ofBytes("b");
    const main_key = fetchedKey(remote, "main");
    const dev_key = fetchedKey(remote, "dev");
    const other_key = fetchedKey("https://example.com/other.git", "main");

    try std.testing.expect(remembered(&st, alloc, &main_key) == null);
    try remember(&st, alloc, &main_key, carrier_a, tip_a);
    try remember(&st, alloc, &dev_key, carrier_b, tip_b);
    try std.testing.expect(remembered(&st, alloc, &main_key).?.carrier.eql(carrier_a));
    try std.testing.expect(remembered(&st, alloc, &main_key).?.tip.eql(tip_a));
    try std.testing.expect(remembered(&st, alloc, &dev_key).?.tip.eql(tip_b));
    try std.testing.expect(remembered(&st, alloc, &other_key) == null);

    try remember(&st, alloc, &main_key, carrier_b, tip_b);
    try std.testing.expect(remembered(&st, alloc, &main_key).?.carrier.eql(carrier_b));
    try std.testing.expect(remembered(&st, alloc, &main_key).?.tip.eql(tip_b));
    try std.testing.expect(remembered(&st, alloc, &dev_key).?.tip.eql(tip_b));

    try std.testing.expect(heldCarrier(st.root, io, alloc, &main_key) == null);
    try holdCarrier(st.root, io, &main_key, "carrier one");
    try holdCarrier(st.root, io, &dev_key, "carrier two");
    const held_main = heldCarrier(st.root, io, alloc, &main_key).?;
    defer alloc.free(held_main);
    try std.testing.expectEqualStrings("carrier one", held_main);
    const held_dev = heldCarrier(st.root, io, alloc, &dev_key).?;
    defer alloc.free(held_dev);
    try std.testing.expectEqualStrings("carrier two", held_dev);
    try std.testing.expect(heldCarrier(st.root, io, alloc, &other_key) == null);

    const abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs);
    try holdCarrierAt(io, abs, alloc, remote, "main", "carrier three");
    const replaced = heldCarrier(st.root, io, alloc, &main_key).?;
    defer alloc.free(replaced);
    try std.testing.expectEqualStrings("carrier three", replaced);
}
