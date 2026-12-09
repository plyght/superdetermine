const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const apricot = @import("apricot");
const apricot_git = @import("apricot_git.zig");
const config = @import("config.zig");
const proc = @import("proc.zig");
const net = @import("net.zig");
const native_pack = @import("native_pack.zig");
const object = @import("object.zig");
const oid = @import("oid.zig");
const store = @import("store.zig");
const keyring = @import("keyring.zig");

pub const Published = apricot.git_forge.Published;
pub const Fetched = apricot.git_forge.Fetched;
pub const CloneCarrier = struct {
    branch: []u8,
    source: union(enum) {
        legacy: Fetched,
        native: apricot_git.Snapshot,
    },

    pub fn deinit(self: CloneCarrier, allocator: std.mem.Allocator) void {
        allocator.free(self.branch);
        switch (self.source) {
            .legacy => |fetched| fetched.deinit(allocator),
            .native => |native| native.deinit(allocator),
        }
    }
};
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

pub const lastGitError = apricot_git.lastError;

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
    source: *Store,
    commit_signature: apricot.git_forge.Signature,
    timestamp: i64,
) !Published {
    var session = Session.init(allocator, io, remote, .configured);
    defer session.deinit();
    var git_remote = try openCachedRemote(allocator, io, source.root, remote, session.client.credentials);
    defer git_remote.deinit();
    const worktree = try lockWorktree(source);
    var locked = true;
    defer if (locked) worktree.close(io);
    const local_branch = try source.headBranch();
    defer source.alloc.free(local_branch);
    const change = try source.readChange(try source.readRef(local_branch));
    defer object.freeChange(source.alloc, change);
    migrateCarrierCache(source.root, io) catch {};
    const archive_bytes = try apricot.sdt_adapter.captureRepository(allocator, io, repository_path);
    defer allocator.free(archive_bytes);
    const archive = try apricot.sdt_adapter.decodeBorrowedArchive(allocator, archive_bytes);
    defer archive.deinit(allocator);
    const tree = try source.readTree(change.tree);
    defer object.freeTree(source.alloc, tree);
    var saved_contents: std.ArrayList([]u8) = .empty;
    defer {
        for (saved_contents.items) |contents| source.alloc.free(contents);
        saved_contents.deinit(allocator);
    }
    const paths = try projectionFromArchive(allocator, archive);
    defer allocator.free(paths);
    const saved = try savedProjection(allocator, source, tree.entries, paths, &saved_contents);
    defer allocator.free(saved);
    const projection = try projectionWithoutSealed(allocator, io, repository_path, saved);
    defer allocator.free(projection);
    worktree.close(io);
    locked = false;
    return git_remote.publish(branch, archive_bytes, projection, change.message, commit_signature, timestamp);
}

fn projectionFromArchive(allocator: std.mem.Allocator, archive: apricot.sdt_adapter.Archive) ![]apricot.git_forge.ProjectionEntry {
    var projection: std.ArrayList(apricot.git_forge.ProjectionEntry) = .empty;
    errdefer projection.deinit(allocator);
    for (archive.entries) |entry| {
        if (entry.kind == .directory or std.mem.eql(u8, entry.path, store.dir_name) or
            std.mem.startsWith(u8, entry.path, store.dir_name ++ "/") or std.mem.eql(u8, entry.path, ".git") or
            std.mem.startsWith(u8, entry.path, ".git/")) continue;
        try projection.append(allocator, .{
            .path = entry.path,
            .kind = if (entry.kind == .symlink) .symlink else .file,
            .executable = entry.mode & 0o111 != 0,
            .data = entry.data,
        });
    }
    return projection.toOwnedSlice(allocator);
}

fn savedProjection(
    allocator: std.mem.Allocator,
    source: *Store,
    saved: []const object.TreeEntry,
    captured: []const apricot.git_forge.ProjectionEntry,
    saved_contents: *std.ArrayList([]u8),
) ![]apricot.git_forge.ProjectionEntry {
    var entries: std.ArrayList(apricot.git_forge.ProjectionEntry) = try .initCapacity(allocator, saved.len);
    errdefer entries.deinit(allocator);
    var next: usize = 0;
    for (saved) |entry| {
        if (entry.mode == .sealed or entry.mode == .gitlink) continue;
        while (next < captured.len and std.mem.lessThan(u8, captured[next].path, entry.path)) next += 1;
        const content = if (next < captured.len and
            std.mem.eql(u8, captured[next].path, entry.path) and
            (try source.hashFileContent(captured[next].data)).eql(entry.blob))
            captured[next].data
        else blk: {
            const contents = try source.readFileContent(entry.blob);
            errdefer source.alloc.free(contents);
            try saved_contents.append(allocator, contents);
            break :blk contents;
        };
        entries.appendAssumeCapacity(.{
            .path = entry.path,
            .kind = if (entry.mode == .symlink) .symlink else .file,
            .executable = entry.mode == .executable,
            .data = content,
        });
    }
    return entries.toOwnedSlice(allocator);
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
        bytes: []u8,
        url: []const u8,
        response: Transport.HttpResponse,
    };

    allocator: std.mem.Allocator,
    upstream: Transport.Http,
    advertisement: ?Advertisement = null,

    fn clear(self: *CloneDiscovery) void {
        if (self.advertisement) |available| self.allocator.free(available.bytes);
        self.advertisement = null;
    }

    fn request(context: *anyopaque, value: Transport.HttpRequest) !Transport.HttpResponse {
        const self: *CloneDiscovery = @ptrCast(@alignCast(context));
        if (value.method == .get) if (self.advertisement) |available| {
            if (std.mem.eql(u8, available.url, value.url) and
                available.response.body.len <= value.max_response_bytes) return available.response;
            self.clear();
        };

        const response = try self.upstream.request(value);
        if (value.method == .get and response.status == 200) {
            const content_end = value.url.len + response.content_type.len;
            if (self.allocator.alloc(u8, content_end + response.body.len)) |bytes| {
                @memcpy(bytes[0..value.url.len], value.url);
                @memcpy(bytes[value.url.len..content_end], response.content_type);
                @memcpy(bytes[content_end..], response.body);
                self.advertisement = .{
                    .bytes = bytes,
                    .url = bytes[0..value.url.len],
                    .response = .{
                        .status = response.status,
                        .content_type = bytes[value.url.len..content_end],
                        .body = bytes[content_end..],
                    },
                };
            } else |_| {}
        }
        return response;
    }
};

fn cloneProjectionRoot(allocator: std.mem.Allocator, upstream: apricot.git_transport.SmartHttp, branch: []const u8) !apricot.carrier.ContentId {
    const git = apricot.git_transport;
    const advertisement = try upstream.discover(.upload_pack);
    defer advertisement.deinit();
    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch});
    defer allocator.free(ref);
    const head = advertisement.findRef(ref) orelse return error.MissingBranch;
    const carrier_ref = try apricot.git_forge.branchCarrierRef(allocator, branch);
    defer allocator.free(carrier_ref);
    if (advertisement.findRef(carrier_ref) == null and advertisement.findRef("refs/apricot/native") == null) return error.MissingCarrierRef;

    var smart = upstream;
    smart.limits.max_pack = @min(smart.limits.max_pack, 16 * 1024 * 1024);
    smart.limits.max_object = @min(smart.limits.max_object, smart.limits.max_pack);
    const side_band = advertisement.hasCapability("side-band-64k");
    const no_progress = advertisement.hasCapability("no-progress");
    const shallow = advertisement.hasCapability("shallow");
    const filter = advertisement.hasCapability("filter");
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);
    var hex: [40]u8 = undefined;
    var line: [128]u8 = undefined;
    try git.appendPkt(&request, allocator, try std.fmt.bufPrint(&line, "want {s}{s}{s}{s}{s}\n", .{
        head.format(&hex),
        if (side_band) " side-band-64k" else "",
        if (no_progress) " no-progress" else "",
        if (shallow) " shallow" else "",
        if (filter) " filter" else "",
    }), smart.limits);
    if (shallow) try git.appendPkt(&request, allocator, "deepen 1\n", smart.limits);
    if (filter) try git.appendPkt(&request, allocator, "filter tree:0\n", smart.limits);
    try git.appendFlush(&request, allocator);
    try git.appendPkt(&request, allocator, "done\n", smart.limits);

    const response = smart.rpc(.upload_pack, request.items) catch |err| switch (err) {
        error.ResponseTooLarge => return error.UnverifiedCarrier,
        else => return err,
    };
    var offset: usize = 0;
    if (shallow and !std.mem.startsWith(u8, response.body, "PACK")) {
        var iter = git.PktIterator{ .input = response.body, .limits = smart.limits };
        while (try iter.next()) |packet| {
            if (packet.kind == .flush) {
                offset = iter.offset;
                break;
            }
            if (!std.mem.startsWith(u8, packet.data, "shallow ") and !std.mem.startsWith(u8, packet.data, "unshallow ")) break;
            offset = iter.offset;
        }
    }
    const pack = try git.parseUploadPack(allocator, response.body[offset..], side_band, smart.limits);
    defer allocator.free(pack.pack);
    const decoded = try git.decodePack(allocator, pack.pack, smart.limits);
    defer decoded.deinit();
    for (decoded.objects) |git_object| {
        if (git_object.kind != .commit or !git_object.oid().eql(head)) continue;
        const data = std.mem.trimEnd(u8, git_object.data, "\r\n");
        const trailer = if (std.mem.lastIndexOfScalar(u8, data, '\n')) |end| data[end + 1 ..] else data;
        const prefix = "Carrier-Root: ";
        if (!std.mem.startsWith(u8, trailer, prefix) or trailer.len != prefix.len + 64) return error.StaleCarrier;
        var root: apricot.carrier.ContentId = undefined;
        _ = std.fmt.hexToBytes(&root.bytes, trailer[prefix.len..]) catch return error.StaleCarrier;
        return root;
    }
    return error.UnverifiedCarrier;
}

fn fetchDefaultWithTransport(allocator: std.mem.Allocator, upstream: apricot.git_transport.SmartHttp, verify_projection: bool, session: ?*Session) !CloneCarrier {
    var discovery = CloneDiscovery{ .allocator = allocator, .upstream = upstream.http };
    defer discovery.clear();
    var smart = upstream;
    smart.http = .{ .context = &discovery, .request_fn = CloneDiscovery.request };
    const branch = try apricot.git_forge.defaultBranch(allocator, smart);
    errdefer allocator.free(branch);
    if (session) |active| {
        const advertisement = try smart.discover(.upload_pack);
        defer advertisement.deinit();
        const ref = try apricot.git_forge.branchCarrierRef(allocator, branch);
        defer allocator.free(ref);
        if (advertisement.findRef(ref) != null) {
            const snapshot = fetchInScratch(allocator, active, smart.base_url, branch, verify_projection) catch |err| switch (err) {
                error.GitExecutableNotFound => null,
                else => return err,
            };
            if (snapshot) |native| {
                return .{ .branch = branch, .source = .{ .native = native } };
            }
        }
    }
    const expected = if (verify_projection) cloneProjectionRoot(allocator, smart, branch) catch |err| switch (err) {
        error.ProtocolError, error.BadPack, error.BadPktLine, error.LimitExceeded => return error.UnverifiedCarrier,
        else => return err,
    } else null;
    const fetched = try apricot.git_forge.fetch(allocator, smart, branch);
    errdefer fetched.deinit(allocator);
    if (expected) |root| if (!root.eql(fetched.carrier_root)) return error.StaleCarrier;
    return .{ .branch = branch, .source = .{ .legacy = fetched } };
}

fn fetchRemoteDefault(allocator: std.mem.Allocator, io: std.Io, remote: []const u8, verify_projection: bool) !CloneCarrier {
    // A clone of a public repository must not consult a credential helper or
    // attach stale credentials. GitHub rejects an otherwise public request
    // when it carries invalid Basic authentication. Probe anonymously first;
    // private repositories get one configured-credential retry after an auth
    // challenge or the concealed 404 that GitHub uses for private repositories.
    var anonymous = Session.init(allocator, io, remote, .anonymous);
    defer anonymous.deinit();
    return fetchDefaultWithTransport(allocator, anonymous.smart(allocator, remote), verify_projection, &anonymous) catch |err| {
        // GitHub conceals private repositories as 404, so a configured retry is
        // also required for RepositoryNotFound. A real missing repository costs
        // one credential lookup because those cases are indistinguishable.
        if (err != error.AuthenticationRequired and err != error.RepositoryNotFound) return err;
        var authenticated = Session.init(allocator, io, remote, .configured);
        defer authenticated.deinit();
        return fetchDefaultWithTransport(allocator, authenticated.smart(allocator, remote), verify_projection, &authenticated);
    };
}

pub fn fetchClone(allocator: std.mem.Allocator, io: std.Io, remote: []const u8) !CloneCarrier {
    return fetchRemoteDefault(allocator, io, remote, true);
}

pub fn restore(
    allocator: std.mem.Allocator,
    io: std.Io,
    destination: []const u8,
    carrier: CloneCarrier,
    remote: []const u8,
) !void {
    switch (carrier.source) {
        .legacy => |fetched| {
            var decoded = try decodeSdtCarrier(allocator, fetched);
            defer decoded.deinit(allocator);
            try apricot.sdt_adapter.restoreRepository(allocator, io, destination, decoded.manifest.objects[0].bytes);
        },
        .native => |native| try apricot.sdt_adapter.restoreRepository(allocator, io, destination, native.archive_bytes),
    }
    var directory = try std.Io.Dir.openDirAbsolute(io, destination, .{});
    defer directory.close(io);
    var repo = try Store.open(io, allocator, directory);
    defer repo.deinit();
    const source_branch = try repo.headBranch();
    defer allocator.free(source_branch);
    const tip = try repo.readRef(source_branch);
    try restoreMissingLinks(&repo, directory, tip);
    if (!std.mem.eql(u8, source_branch, carrier.branch)) {
        try repo.updateRef(carrier.branch, tip);
        try repo.setHeadBranch(carrier.branch);
    }
    const uri = try std.Uri.parse(remote);
    if (uri.user == null and uri.password == null and uri.query == null) try config.set(&repo, "remote.origin.url", remote);
}

fn restoreMissingLinks(repo: *Store, directory: std.Io.Dir, tip: Oid) !void {
    const allocator = repo.alloc;
    const io = repo.io;
    const change = try repo.readChange(tip);
    defer object.freeChange(allocator, change);
    const tree = try repo.readTree(change.tree);
    defer object.freeTree(allocator, tree);
    for (tree.entries) |entry| {
        if (entry.mode != .symlink and entry.mode != .gitlink) continue;
        var path = std.mem.splitScalar(u8, entry.path, '/');
        const first = path.peek() orelse return error.InvalidPath;
        if (std.mem.eql(u8, first, ".sdt") or std.mem.eql(u8, first, ".git")) return error.InvalidPath;
        var parent = directory;
        var opened = false;
        defer if (opened) parent.close(io);
        while (path.next()) |component| {
            if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidPath;
            if (path.peek() == null) {
                if (parent.statFile(io, component, .{ .follow_symlinks = false })) |_| break else |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                }
                if (entry.mode == .gitlink) {
                    try parent.createDir(io, component, .default_dir);
                    break;
                }
                const target = try repo.readFileContent(entry.blob);
                defer allocator.free(target);
                try parent.symLink(io, target, component, .{});
                break;
            }
            const child = parent.openDir(io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    try parent.createDir(io, component, .default_dir);
                    break :blk try parent.openDir(io, component, .{ .follow_symlinks = false });
                },
                else => return err,
            };
            if (opened) parent.close(io);
            parent = child;
            opened = true;
        }
    }
}

const cache_dir = "apricot-fetch-cache";
const fetched_prefix = "fetched-";
const carrier_prefix = "apricot-carrier-";
const fetched_record_size = 40 + 1 + Oid.len * 2 + 1;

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

fn openCarrierCache(root: std.Io.Dir, io: std.Io) !std.Io.Dir {
    try root.createDirPath(io, cache_dir);
    return root.openDir(io, cache_dir, .{});
}

fn openCachedRemote(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, remote: []const u8, credentials: ?apricot.http_client.Credentials) !apricot_git.Remote {
    const cache = try openCarrierCache(root, io);
    defer cache.close(io);
    const base = try cache.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const key = fetchedKey(remote, "");
    const path = try std.fs.path.join(allocator, &.{ base, &key });
    defer allocator.free(path);
    return apricot_git.Remote.open(allocator, io, path, remote, credentials);
}

fn fetchInScratch(allocator: std.mem.Allocator, session: *Session, remote: []const u8, branch: []const u8, verify_projection: bool) !?apricot_git.Snapshot {
    const io = session.client.io;
    const base = if (std.c.getenv("TMPDIR")) |env| std.mem.span(env) else "/tmp";
    const parent = try std.Io.Dir.openDirAbsolute(io, base, .{});
    defer parent.close(io);
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const name = std.fmt.bytesToHex(nonce, .lower);
    try parent.createDir(io, &name, .fromMode(0o700));
    defer parent.deleteTree(io, &name) catch {};
    const path = try std.fs.path.join(allocator, &.{ base, &name, "repo" });
    defer allocator.free(path);
    var git_remote = try apricot_git.Remote.open(allocator, io, path, remote, session.client.credentials);
    defer git_remote.deinit();
    const outcome = try git_remote.fetch(branch, verify_projection, null) orelse return null;
    return switch (outcome) {
        .unchanged => unreachable,
        .fetched => |snapshot| snapshot,
    };
}

pub fn lockWorktree(source: *Store) !std.Io.File {
    const cache = try openCarrierCache(source.root, source.io);
    defer cache.close(source.io);
    return cache.createFile(source.io, "worktree.lock", .{ .truncate = false, .lock = .exclusive });
}

fn migrateCarrierCache(root: std.Io.Dir, io: std.Io) !void {
    const cache = try openCarrierCache(root, io);
    defer cache.close(io);
    const listed = try root.openDir(io, ".", .{ .iterate = true });
    defer listed.close(io);
    var entries = listed.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, "apricot-fetched")) {
            try root.rename(entry.name, cache, "legacy-fetched", io);
            continue;
        }
        if (entry.name.len != carrier_prefix.len + 64 or !std.mem.startsWith(u8, entry.name, carrier_prefix)) continue;
        for (entry.name[carrier_prefix.len..]) |c| {
            if (!std.ascii.isHex(c)) break;
        } else {
            root.renamePreserve(entry.name, cache, entry.name, io) catch |err| switch (err) {
                error.PathAlreadyExists => try root.deleteFile(io, entry.name),
                else => return err,
            };
        }
    }
}

fn fetchedPath(buf: *[fetched_prefix.len + 64]u8, key: *const [64]u8) []const u8 {
    @memcpy(buf[0..fetched_prefix.len], fetched_prefix);
    @memcpy(buf[fetched_prefix.len..], key);
    return buf;
}

fn replaceCacheFile(cache: std.Io.Dir, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var staged = try cache.createFileAtomic(io, path, .{ .replace = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, bytes);
    try staged.replace(io);
}

fn remembered(destination: *Store, allocator: std.mem.Allocator, key: *const [64]u8) ?Remembered {
    const cache = destination.root.openDir(destination.io, cache_dir, .{}) catch return null;
    defer cache.close(destination.io);
    var path_buf: [fetched_prefix.len + 64]u8 = undefined;
    const data = cache.readFileAlloc(destination.io, fetchedPath(&path_buf, key), allocator, .limited(fetched_record_size + 1)) catch return null;
    defer allocator.free(data);
    if (data.len != fetched_record_size) return null;
    var fields = std.mem.tokenizeAny(u8, data, " \t\r\n");
    return .{
        .carrier = GitOid.fromHex(fields.next() orelse return null) catch return null,
        .tip = Oid.fromHex(fields.next() orelse return null) catch return null,
    };
}

fn remember(destination: *Store, key: *const [64]u8, carrier: GitOid, tip: Oid) !void {
    const cache = try openCarrierCache(destination.root, destination.io);
    defer cache.close(destination.io);
    var path_buf: [fetched_prefix.len + 64]u8 = undefined;
    var carrier_hex: [40]u8 = undefined;
    var hex: [Oid.len * 2]u8 = undefined;
    var out: [fetched_record_size]u8 = undefined;
    const contents = try std.fmt.bufPrint(&out, "{s} {s}\n", .{ carrier.format(&carrier_hex), tip.toHex(&hex) });
    try replaceCacheFile(cache, destination.io, fetchedPath(&path_buf, key), contents);
}

fn heldCarrier(root: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator, key: *const [64]u8) ?[]u8 {
    var buf: [carrier_prefix.len + 64]u8 = undefined;
    const path = carrierFileName(&buf, key);
    if (root.openDir(io, cache_dir, .{})) |cache| {
        defer cache.close(io);
        if (cache.readFileAlloc(io, path, allocator, .unlimited)) |contents| return contents else |_| {}
    } else |_| {}
    return root.readFileAlloc(io, path, allocator, .unlimited) catch null;
}

fn holdCarrier(root: std.Io.Dir, io: std.Io, key: *const [64]u8, bytes: []const u8) !void {
    const cache = try openCarrierCache(root, io);
    defer cache.close(io);
    var buf: [carrier_prefix.len + 64]u8 = undefined;
    try replaceCacheFile(cache, io, carrierFileName(&buf, key), bytes);
}

pub fn fetchInto(
    allocator: std.mem.Allocator,
    io: std.Io,
    remote: []const u8,
    branch: []const u8,
    destination: *Store,
) !Oid {
    var session = Session.init(allocator, io, remote, .configured);
    defer session.deinit();
    const smart = session.smart(allocator, remote);

    const key = fetchedKey(remote, branch);
    const known = remembered(destination, allocator, &key);
    const known_commit: ?GitOid = if (known) |k| (if (destination.has(k.tip)) k.carrier else null) else null;
    const carrier_ref = try apricot.git_forge.branchCarrierRef(allocator, branch);
    defer allocator.free(carrier_ref);
    const advertisement = try smart.discover(.upload_pack);
    defer advertisement.deinit();
    if (advertisement.findRef(carrier_ref) != null) {
        var git_remote = try openCachedRemote(allocator, io, destination.root, remote, session.client.credentials);
        defer git_remote.deinit();
        const snapshot_result = git_remote.fetch(branch, false, known_commit) catch |err| switch (err) {
            error.GitExecutableNotFound => null,
            else => return err,
        };
        if (snapshot_result) |result| switch (result) {
            .unchanged => return known.?.tip,
            .fetched => |snapshot| {
                defer snapshot.deinit(allocator);
                const archive = try apricot.sdt_adapter.decodeBorrowedArchive(allocator, snapshot.archive_bytes);
                defer archive.deinit(allocator);
                const lock = try lockWorktree(destination);
                defer lock.close(io);
                const tip = try importArchiveSnapshot(allocator, archive, branch, destination);
                remember(destination, &key, snapshot.carrier_commit, tip) catch {};
                return tip;
            },
        };
    }
    const held = heldCarrier(destination.root, io, allocator, &key);
    defer if (held) |h| allocator.free(h);

    const outcome = try apricot.git_forge.fetchWith(allocator, smart, branch, .{
        .known_carrier_commit = known_commit,
        .known_carrier_bytes = held,
    });
    defer outcome.deinit(allocator);
    const fetched = switch (outcome) {
        .unchanged => return known.?.tip,
        .fetched => |f| f,
    };

    const tip = blk: {
        const lock = try lockWorktree(destination);
        defer lock.close(io);
        break :blk try importCarrierSnapshot(allocator, fetched, branch, destination);
    };
    holdCarrier(destination.root, io, &key, fetched.carrier_bytes) catch {};
    remember(destination, &key, fetched.carrier_commit, tip) catch {};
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
    const native = try fetchRemoteDefault(allocator, io, remote, false);
    defer native.deinit(allocator);
    return switch (native.source) {
        .legacy => |fetched| selectObjects(allocator, fetched, into, ids, held),
        .native => |snapshot| blk: {
            const archive = try apricot.sdt_adapter.decodeBorrowedArchive(allocator, snapshot.archive_bytes);
            defer archive.deinit(allocator);
            break :blk selectArchiveObjects(allocator, archive, into, ids, held);
        },
    };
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

fn archivePacks(allocator: std.mem.Allocator, archive: apricot.sdt_adapter.Archive) ![]native_pack.BytesIndex {
    const prefix = store.dir_name ++ "/" ++ native_pack.dir_name ++ "/";
    var packs: std.ArrayList(native_pack.BytesIndex) = .empty;
    errdefer packs.deinit(allocator);
    for (archive.entries) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.path, prefix)) continue;
        if (!native_pack.isPackName(entry.path[prefix.len..])) continue;
        try packs.append(allocator, try native_pack.BytesIndex.init(entry.data));
    }
    return packs.toOwnedSlice(allocator);
}

fn archiveObject(archive: apricot.sdt_adapter.Archive, packs: []const native_pack.BytesIndex, o: Oid) ?[]const u8 {
    var hex_buf: [Oid.len * 2]u8 = undefined;
    const hex = o.toHex(&hex_buf);
    var path_buf: [store.dir_name.len + "/objects//".len + Oid.len * 2]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, store.dir_name ++ "/objects/{s}/{s}", .{ hex[0..2], hex[2..] }) catch unreachable;
    if (archiveFile(archive, path)) |loose| return loose;
    for (packs) |pack| {
        if (pack.lookup(o)) |stored| return stored;
    }
    return null;
}

const ArchiveSource = struct {
    alloc: std.mem.Allocator,
    archive: apricot.sdt_adapter.Archive,
    packs: []const native_pack.BytesIndex,
    destination: *Store,

    fn refData(self: ArchiveSource, branch: []const u8) !?[]const u8 {
        var path_buf: [store.dir_name.len + 1 + 256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, store.dir_name ++ "/refs/heads/{s}", .{branch});
        return archiveFile(self.archive, path);
    }

    pub fn readRef(self: ArchiveSource, branch: []const u8) !Oid {
        return Store.parseRef((try self.refData(branch)) orelse return Store.Error.RefNotFound);
    }

    pub fn readStored(self: ArchiveSource, o: Oid) ![]const u8 {
        return archiveObject(self.archive, self.packs, o) orelse Store.Error.ObjectNotFound;
    }

    pub fn readRaw(self: ArchiveSource, o: Oid) ![]u8 {
        const raw = try self.destination.decodeStoredRawWith(try self.readStored(o), self);
        errdefer self.alloc.free(raw);
        if (!Oid.ofBytes(raw).eql(o)) return Store.Error.ObjectIdMismatch;
        return raw;
    }
};

fn importCarrierSnapshot(allocator: std.mem.Allocator, fetched: Fetched, branch: []const u8, destination: *Store) !Oid {
    const archive = try decodeSdtArchive(allocator, fetched);
    defer archive.deinit(allocator);
    return importArchiveSnapshot(allocator, archive, branch, destination);
}

fn importArchiveSnapshot(allocator: std.mem.Allocator, archive: apricot.sdt_adapter.Archive, branch: []const u8, destination: *Store) !Oid {
    const packs = try archivePacks(allocator, archive);
    defer allocator.free(packs);
    const source = ArchiveSource{ .alloc = destination.alloc, .archive = archive, .packs = packs, .destination = destination };
    const head = archiveFile(archive, store.dir_name ++ "/HEAD") orelse return Store.Error.RefNotFound;
    const head_branch = try Store.parseHeadBranch(head);
    const native_branch = if ((source.refData(branch) catch null) != null) branch else head_branch;
    return net.copyHistory(source, destination, native_branch);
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
    return selectArchiveObjects(allocator, archive, into, ids, held);
}

fn selectArchiveObjects(allocator: std.mem.Allocator, archive: apricot.sdt_adapter.Archive, into: ?*Store, ids: []const Oid, held: ?[]bool) !Filled {
    const packs = try archivePacks(allocator, archive);
    defer allocator.free(packs);
    var out: Filled = .{};
    for (ids, 0..) |o, i| {
        const object_data = archiveObject(archive, packs, o);
        if (held) |h| h[i] = object_data != null;
        const stored = object_data orelse continue;
        const dst = into orelse continue;
        if (dst.has(o)) continue;
        const source = ArchiveSource{ .alloc = dst.alloc, .archive = archive, .packs = packs, .destination = dst };
        const raw = try dst.decodeStoredRawWith(stored, source);
        defer dst.alloc.free(raw);
        try dst.writeRawMatching(o, raw);
        out.bytes += raw.len;
        out.objects += 1;
    }
    return out;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "carrier object selection reports held ids and imports packed bytes" {
    const workspace = @import("workspace.zig");
    const native_object = @import("object.zig");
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

    const data = repeat("compressible object\n", 512);
    try src.beginImportPack();
    const id = try src.writeRaw(data);
    const historical_blob = try src.writeFileContent(data);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const historical_entries = try arena.allocator().alloc(native_object.TreeEntry, 6000);
    for (historical_entries, 0..) |*entry, i| entry.* = .{
        .mode = .regular,
        .path = try std.fmt.allocPrint(arena.allocator(), "old-{d:0>4}.txt", .{i}),
        .blob = historical_blob,
    };
    const historical_tree = try src.writeImportedTree(.{ .entries = historical_entries });
    try src.finishImportPack();
    var physical: std.ArrayList(Oid) = .empty;
    defer physical.deinit(alloc);
    const expected_tree = try src.readRawLocalWithStorage(historical_tree, &physical);
    defer alloc.free(expected_tree);
    try std.testing.expect(physical.items.len > 1);
    const historical_change = try src.writeChange(.{
        .tree = historical_tree,
        .parents = &.{},
        .change_id = @splat(1),
        .timestamp = 1,
        .tz_offset_min = 0,
        .author = "Author",
        .message = "historical tree",
    });
    try src.updateRef("main", historical_change);
    try src_dir.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = data });
    const parent = try workspace.snapshot(&src, src_dir.dir, "Author <a@b>", "fixture", 1);
    try src_dir.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "second" });
    const tip = try workspace.snapshot(&src, src_dir.dir, "Author <a@b>", "second", 2);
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
    try std.testing.expectError(error.RootMismatch, decodeSdtCarrier(alloc, mismatched));

    const ids = [_]Oid{ id, Oid.zero(), historical_tree, id };
    var held: [ids.len]bool = undefined;
    _ = try selectObjects(alloc, fetched, null, &ids, &held);
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, true }, &held);
    const filled = try selectObjects(alloc, fetched, &dst, &ids, null);
    try std.testing.expectEqual(@as(usize, 2), filled.objects);
    try std.testing.expectEqual(@as(u64, data.len + expected_tree.len), filled.bytes);
    const raw = try dst.readRawLocal(id);
    defer alloc.free(raw);
    try std.testing.expectEqualStrings(data, raw);

    try std.testing.expect(tip.eql(try importCarrierSnapshot(alloc, fetched, "missing-branch", &dst)));
    try std.testing.expect(!dst.refExists("main"));
    try std.testing.expect(dst.has(parent));
    try std.testing.expect(dst.has(historical_change));
    const imported_tree = try dst.readRawLocal(historical_tree);
    defer alloc.free(imported_tree);
    try std.testing.expectEqualSlices(u8, expected_tree, imported_tree);
    const change = try dst.readChange(tip);
    defer native_object.freeChange(alloc, change);
    const tree = try dst.readTree(change.tree);
    defer native_object.freeTree(alloc, tree);
    try std.testing.expectEqual(@as(usize, 2), tree.entries.len);
    try std.testing.expectEqualStrings("tracked.txt", tree.entries[1].path);
    const restored = try dst.readFileContent(tree.entries[1].blob);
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
    try std.testing.expectError(error.MissingCarrierRef, fetchDefaultWithTransport(alloc, smart, true, null));
    try std.testing.expectEqual(@as(usize, 1), forge.discoveries);
    try std.testing.expectEqual(@as(usize, 0), forge.downloads);

    body.shrinkRetainingCapacity(body.items.len - 4);
    try transport.appendPkt(&body, alloc, "0123456789abcdef0123456789abcdef01234567 refs/apricot/carriers/feature/default\n", .{});
    try transport.appendFlush(&body, alloc);
    forge.body = body.items;
    try std.testing.expectError(error.ServerError, fetchDefaultWithTransport(alloc, smart, false, null));
    try std.testing.expectEqual(@as(usize, 2), forge.discoveries);
    try std.testing.expectEqual(@as(usize, 1), forge.downloads);
}

test "clone rejects a native carrier when the Git head has advanced" {
    const git = apricot.git_transport;
    const alloc = std.testing.allocator;
    const Forge = struct {
        advertisement: []const u8,
        pack: []const u8,
        downloads: usize = 0,

        fn request(context: *anyopaque, value: git.HttpRequest) !git.HttpResponse {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (value.method == .post) {
                self.downloads += 1;
                try std.testing.expect(std.mem.indexOf(u8, value.body, "filter tree:0\n") != null);
                try std.testing.expect(std.mem.indexOf(u8, value.body, "deepen 1\n") != null);
                return .{ .status = 200, .content_type = "application/x-git-upload-pack-result", .body = self.pack };
            }
            return .{ .status = 200, .content_type = "application/x-git-upload-pack-advertisement", .body = self.advertisement };
        }
    };
    const head: git.Object = .{
        .kind = .commit,
        .data = "tree 0123456789abcdef0123456789abcdef01234567\n\nA newer Git-only commit\n",
    };
    var hex_buf: [40]u8 = undefined;
    const hex = head.oid().format(&hex_buf);
    var advertisement: std.ArrayList(u8) = .empty;
    defer advertisement.deinit(alloc);
    var line: [256]u8 = undefined;
    try git.appendPkt(&advertisement, alloc, "# service=git-upload-pack\n", .{});
    try git.appendFlush(&advertisement, alloc);
    try git.appendPkt(&advertisement, alloc, try std.fmt.bufPrint(&line, "{s} HEAD\x00symref=HEAD:refs/heads/master shallow filter\n", .{hex}), .{});
    try git.appendPkt(&advertisement, alloc, try std.fmt.bufPrint(&line, "{s} refs/heads/master\n", .{hex}), .{});
    try git.appendPkt(&advertisement, alloc, "1123456789abcdef0123456789abcdef01234567 refs/apricot/carriers/master\n", .{});
    try git.appendFlush(&advertisement, alloc);
    const pack = try git.encodePack(alloc, &.{head}, .{});
    defer alloc.free(pack);
    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(alloc);
    try git.appendPkt(&response, alloc, try std.fmt.bufPrint(&line, "shallow {s}\n", .{hex}), .{});
    try git.appendFlush(&response, alloc);
    try git.appendPkt(&response, alloc, "NAK\n", .{});
    try response.appendSlice(alloc, pack);
    var forge = Forge{ .advertisement = advertisement.items, .pack = response.items };
    const smart: git.SmartHttp = .{
        .allocator = alloc,
        .http = .{ .context = &forge, .request_fn = Forge.request },
        .base_url = "http://forge.test/example.git",
    };
    try std.testing.expectError(error.StaleCarrier, fetchDefaultWithTransport(alloc, smart, true, null));
    try std.testing.expectEqual(@as(usize, 1), forge.downloads);
}

test "native clone restores the saved symlink and uses the advertised branch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var source = std.testing.tmpDir(.{});
    defer source.cleanup();
    var repo = try Store.init(io, alloc, source.dir);
    defer repo.deinit();
    try repo.setHeadBranch("main");
    try source.dir.createDirPath(io, "rules/nested");
    try source.dir.symLink(io, "../../notes", "rules/nested/current", .{});
    const workspace = @import("workspace.zig");
    const tip = try workspace.snapshot(&repo, source.dir, "Author <a@b>", "fixture", 1);
    const source_path = try source.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(source_path);
    var captured = try apricot.sdt_codec.capture(alloc, io, source_path, "fixture");
    defer captured.deinit(alloc);
    var destination = std.testing.tmpDir(.{});
    defer destination.cleanup();
    const destination_path = try destination.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(destination_path);
    const branch = try alloc.dupe(u8, "master");
    defer alloc.free(branch);
    const remote = "https://forge.test/example.git";
    try restore(alloc, io, destination_path, .{
        .branch = branch,
        .source = .{ .legacy = .{
            .commit = .zero,
            .carrier_commit = .zero,
            .carrier_root = captured.encoded.root,
            .carrier_bytes = captured.encoded.bytes,
        } },
    }, remote);
    var link: [64]u8 = undefined;
    const len = try destination.dir.readLink(io, "rules/nested/current", &link);
    try std.testing.expectEqualStrings("../../notes", link[0..len]);
    var cloned = try Store.open(io, alloc, destination.dir);
    defer cloned.deinit();
    const head = try cloned.headBranch();
    defer alloc.free(head);
    try std.testing.expectEqualStrings(branch, head);
    try std.testing.expect(tip.eql(try cloned.readRef(head)));
    try std.testing.expect(tip.eql(try cloned.readRef("main")));
    const origin = (try config.get(&cloned, alloc, "remote.origin.url")).?;
    defer alloc.free(origin);
    try std.testing.expectEqualStrings(remote, origin);
}

test "saved projection keeps tracked symlinks absent from the stat index" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const workspace = @import("workspace.zig");
    const path = ".cursor/rules/use-bun.mdc";
    const target = "../../CLAUDE.md";

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var source = try Store.init(io, alloc, tmp.dir);
    defer source.deinit();
    try tmp.dir.createDirPath(io, ".cursor/rules");
    try tmp.dir.writeFile(io, .{ .sub_path = "CLAUDE.md", .data = "saved instructions" });
    try tmp.dir.symLink(io, target, path, .{});
    _ = try workspace.snapshot(&source, tmp.dir, "Nico <n@x>", "projection", 1_700_000_000);
    try tmp.dir.writeFile(io, .{ .sub_path = "CLAUDE.md", .data = "unpublished instructions" });

    const work_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(work_path);
    var captured = try apricot.sdt_codec.capture(alloc, io, work_path, "fixture");
    defer captured.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), captured.projection.len);
    const branch = try source.headBranch();
    defer alloc.free(branch);
    const change = try source.readChange(try source.readRef(branch));
    defer object.freeChange(alloc, change);
    const tree = try source.readTree(change.tree);
    defer object.freeTree(alloc, tree);

    var saved_contents: std.ArrayList([]u8) = .empty;
    defer {
        for (saved_contents.items) |contents| alloc.free(contents);
        saved_contents.deinit(alloc);
    }
    const projection = try savedProjection(alloc, &source, tree.entries, captured.projection, &saved_contents);
    defer alloc.free(projection);
    try std.testing.expectEqual(@as(usize, 2), projection.len);
    try std.testing.expectEqualStrings(path, projection[0].path);
    try std.testing.expectEqual(.symlink, projection[0].kind);
    try std.testing.expectEqualStrings(target, projection[0].data);
    try std.testing.expectEqualStrings("CLAUDE.md", projection[1].path);
    try std.testing.expectEqualStrings("saved instructions", projection[1].data);
}

test "a sealed entry rides the carrier and never the projection" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const seal = @import("seal.zig");
    const workspace = @import("workspace.zig");

    var tmp = std.testing.tmpDir(.{ .iterate = true });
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
    var clone_branch = "main".*;
    try restore(alloc, io, clone_path, .{
        .branch = &clone_branch,
        .source = .{ .legacy = .{
            .commit = .{ .bytes = @splat(0) },
            .carrier_commit = .{ .bytes = @splat(0) },
            .carrier_root = captured.encoded.root,
            .carrier_bytes = captured.encoded.bytes,
        } },
    }, "https://example.invalid/repo.git");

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
    try remember(&st, &main_key, carrier_a, tip_a);
    try remember(&st, &dev_key, carrier_b, tip_b);
    try std.testing.expect(remembered(&st, alloc, &main_key).?.carrier.eql(carrier_a));
    try std.testing.expect(remembered(&st, alloc, &main_key).?.tip.eql(tip_a));
    try std.testing.expect(remembered(&st, alloc, &dev_key).?.tip.eql(tip_b));
    try std.testing.expect(remembered(&st, alloc, &other_key) == null);

    try remember(&st, &main_key, carrier_b, tip_b);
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

    try holdCarrier(st.root, io, &main_key, "carrier three");
    const replaced = heldCarrier(st.root, io, alloc, &main_key).?;
    defer alloc.free(replaced);
    try std.testing.expectEqualStrings("carrier three", replaced);

    var legacy_name: [carrier_prefix.len + 64]u8 = undefined;
    const legacy_path = carrierFileName(&legacy_name, &other_key);
    try st.root.writeFile(io, .{ .sub_path = legacy_path, .data = "legacy carrier" });
    try st.root.writeFile(io, .{ .sub_path = "apricot-fetched", .data = "legacy table" });
    try migrateCarrierCache(st.root, io);
    try std.testing.expectError(error.FileNotFound, st.root.access(io, legacy_path, .{}));
    try std.testing.expectError(error.FileNotFound, st.root.access(io, "apricot-fetched", .{}));
    const migrated = heldCarrier(st.root, io, alloc, &other_key).?;
    defer alloc.free(migrated);
    try std.testing.expectEqualStrings("legacy carrier", migrated);
}
