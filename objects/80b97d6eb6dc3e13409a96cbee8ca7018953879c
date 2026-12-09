const std = @import("std");
const apricot = @import("apricot");
const c = @import("git2");
const snapshot_tree = @import("apricot_snapshot.zig");

const Allocator = std.mem.Allocator;
const GitOid = apricot.git_transport.Oid;
const Root = apricot.carrier.ContentId;
const Credentials = apricot.http_client.Credentials;
const ProjectionEntry = apricot.git_forge.ProjectionEntry;
const Signature = apricot.git_forge.Signature;
const projection_cache_ref = "refs/sdt/cache/projection";
const carrier_cache_ref = "refs/sdt/cache/carrier";
const legacy_carrier_ref = "refs/apricot/native";
const root_prefix = "Carrier-Root: ";

var last_error: []const u8 = "";

pub fn lastError() []const u8 {
    return last_error;
}

pub const Snapshot = struct {
    commit: GitOid,
    carrier_commit: GitOid,
    carrier_root: Root,
    archive_bytes: []u8,

    pub fn deinit(self: Snapshot, allocator: Allocator) void {
        allocator.free(self.archive_bytes);
    }
};

pub const FetchResult = union(enum) {
    unchanged,
    fetched: Snapshot,
};

const Tips = struct {
    projection: ?GitOid = null,
    carrier: ?GitOid = null,
    legacy: ?GitOid = null,
};

const RefNames = struct {
    projection: []const u8,
    carrier: []const u8,

    fn init(allocator: Allocator, branch: []const u8) !RefNames {
        const carrier = try apricot.git_forge.branchCarrierRef(allocator, branch);
        errdefer allocator.free(carrier);
        return .{
            .carrier = carrier,
            .projection = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch}),
        };
    }

    fn deinit(self: RefNames, allocator: Allocator) void {
        allocator.free(self.projection);
        allocator.free(self.carrier);
    }
};

pub const Remote = struct {
    allocator: Allocator,
    io: std.Io,
    path: [:0]u8,
    url: []const u8,
    repo: *c.git_repository,
    lock: std.Io.File,
    env: std.process.Environ.Map,

    pub fn open(allocator: Allocator, io: std.Io, path: []const u8, remote: []const u8, credentials: ?Credentials) !Remote {
        if (std.ascii.startsWithIgnoreCase(remote, "https://") or std.ascii.startsWithIgnoreCase(remote, "http://")) {
            const uri = try std.Uri.parse(remote);
            if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null)
                return error.CredentialsInRemoteUrl;
        }
        try std.Io.Dir.cwd().createDirPath(io, path);
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        const lock = try dir.createFile(io, "apricot.lock", .{ .truncate = false, .lock = .exclusive });
        errdefer lock.close(io);

        try checkLibgit(c.git_libgit2_init(), true);
        errdefer _ = c.git_libgit2_shutdown();
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(path_z);
        var repo: ?*c.git_repository = null;
        const opened = c.git_repository_open_bare(&repo, path_z.ptr);
        if (opened == c.GIT_ENOTFOUND) {
            try checkLibgit(c.git_repository_init(&repo, path_z.ptr, 1), false);
        } else {
            try checkLibgit(opened, false);
        }
        errdefer c.git_repository_free(repo);

        const env = try gitEnvironment(allocator, remote, credentials);
        return .{
            .allocator = allocator,
            .io = io,
            .path = path_z,
            .url = remote,
            .repo = repo.?,
            .lock = lock,
            .env = env,
        };
    }

    pub fn deinit(self: *Remote) void {
        deinitEnvironment(&self.env);
        c.git_repository_free(self.repo);
        _ = c.git_libgit2_shutdown();
        self.lock.close(self.io);
        self.allocator.free(self.path);
    }

    pub fn publish(
        self: *Remote,
        branch: []const u8,
        archive_bytes: []const u8,
        projection: []const ProjectionEntry,
        message: []const u8,
        signature: Signature,
        timestamp: i64,
    ) !apricot.git_forge.Published {
        const names = try RefNames.init(self.allocator, branch);
        defer names.deinit(self.allocator);
        const tips = try self.discover(names);
        try self.fetchTips(names, tips, true);

        const projected_tree = try self.writeProjection(projection);
        const carrier_tree = try snapshot_tree.write(self.allocator, self.repo, archive_bytes);
        const root = snapshotRoot(archive_bytes);
        const projection_commit = try self.writeCommit(projected_tree, tips.projection, root, message, signature, timestamp);
        const carrier_commit = try self.writeCommit(carrier_tree, tips.carrier orelse tips.legacy, root, "Apricot native carrier", signature, timestamp);

        const projection_lease = try self.lease(names.projection, tips.projection);
        defer self.allocator.free(projection_lease);
        const carrier_lease = try self.lease(names.carrier, tips.carrier);
        defer self.allocator.free(carrier_lease);
        const projection_update = try self.update(names.projection, projection_commit);
        defer self.allocator.free(projection_update);
        const carrier_update = try self.update(names.carrier, carrier_commit);
        defer self.allocator.free(carrier_update);
        const response = try self.run(&.{
            "push", "--atomic", "--no-verify", projection_lease, carrier_lease, "--", self.url, projection_update, carrier_update,
        });
        self.allocator.free(response);

        self.cacheTip(projection_cache_ref, projection_commit);
        self.cacheTip(carrier_cache_ref, carrier_commit);
        return .{
            .commit = fromLibgit(projection_commit),
            .carrier_commit = fromLibgit(carrier_commit),
            .carrier_root = root,
        };
    }

    pub fn fetch(self: *Remote, branch: []const u8, verify_projection: bool, known_carrier: ?GitOid) !?FetchResult {
        const names = try RefNames.init(self.allocator, branch);
        defer names.deinit(self.allocator);
        const tips = try self.discover(names);
        const projected_commit = tips.projection orelse return null;
        const carrier_commit = tips.carrier orelse tips.legacy orelse return null;
        if (!verify_projection) if (known_carrier) |known| {
            if (known.eql(carrier_commit)) return .unchanged;
        };
        try self.fetchTips(names, tips, verify_projection);

        const native = try self.lookupCommit(carrier_commit);
        defer c.git_commit_free(native);
        var tree: ?*c.git_tree = null;
        try checkLibgit(c.git_commit_tree(&tree, native), false);
        defer c.git_tree_free(tree);
        const archive = try snapshot_tree.read(self.allocator, self.repo, tree.?) orelse return null;
        errdefer self.allocator.free(archive);
        const root = snapshotRoot(archive);
        if (!(try commitRoot(native)).eql(root)) return error.RootMismatch;
        if (verify_projection) {
            const projected = try self.lookupCommit(projected_commit);
            defer c.git_commit_free(projected);
            if (!(try commitRoot(projected)).eql(root)) return error.StaleCarrier;
        }
        return .{ .fetched = .{
            .commit = projected_commit,
            .carrier_commit = carrier_commit,
            .carrier_root = root,
            .archive_bytes = archive,
        } };
    }

    fn run(self: *Remote, args: []const []const u8) ![]u8 {
        const prefix = [_][]const u8{ "git", "-C", self.path };
        const argv = try self.allocator.alloc([]const u8, prefix.len + args.len);
        defer self.allocator.free(argv);
        @memcpy(argv[0..prefix.len], &prefix);
        @memcpy(argv[prefix.len..], args);
        last_error = "";
        const result = std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .environ_map = &self.env,
            .stdout_limit = .limited(8 * 1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        }) catch |err| switch (err) {
            error.FileNotFound => return error.GitExecutableNotFound,
            else => return err,
        };
        defer self.allocator.free(result.stderr);
        errdefer self.allocator.free(result.stdout);
        if (result.term != .exited or result.term.exited != 0) return gitFailure(result.stderr);
        return result.stdout;
    }

    fn discover(self: *Remote, names: RefNames) !Tips {
        const refs = try self.run(&.{ "ls-remote", "--refs", "--", self.url, names.projection, names.carrier, legacy_carrier_ref });
        defer self.allocator.free(refs);
        return parseTips(refs, names);
    }

    fn fetchTips(self: *Remote, names: RefNames, tips: Tips, need_projection: bool) !void {
        var refspecs: [2][]u8 = undefined;
        var count: usize = 0;
        defer for (refspecs[0..count]) |spec| self.allocator.free(spec);
        if (need_projection) if (tips.projection) |id| {
            if (!self.cached(projection_cache_ref, id)) {
                refspecs[count] = try self.refspec(names.projection, projection_cache_ref);
                count += 1;
            }
        };
        if (tips.carrier orelse tips.legacy) |id| {
            if (!self.cached(carrier_cache_ref, id)) {
                refspecs[count] = try self.refspec(if (tips.carrier != null) names.carrier else legacy_carrier_ref, carrier_cache_ref);
                count += 1;
            }
        }
        if (count == 0) return;

        const prefix = [_][]const u8{
            "fetch", "--atomic", "--depth=1", "--no-tags", "--no-auto-maintenance", "--no-write-fetch-head", "--", self.url,
        };
        var args: [prefix.len + refspecs.len][]const u8 = undefined;
        @memcpy(args[0..prefix.len], &prefix);
        for (refspecs[0..count], 0..) |entry, i| args[prefix.len + i] = entry;
        const response = try self.run(args[0 .. prefix.len + count]);
        self.allocator.free(response);

        var odb: ?*c.git_odb = null;
        try checkLibgit(c.git_repository_odb(&odb, self.repo), false);
        defer c.git_odb_free(odb);
        try checkLibgit(c.git_odb_refresh(odb), false);
        if (need_projection) if (tips.projection) |id| {
            if (!self.cached(projection_cache_ref, id)) return error.RemoteChanged;
        };
        if (tips.carrier orelse tips.legacy) |id| {
            if (!self.cached(carrier_cache_ref, id)) return error.RemoteChanged;
        }
    }

    fn cached(self: *Remote, ref: [:0]const u8, oid: GitOid) bool {
        var id: c.git_oid = undefined;
        if (c.git_reference_name_to_id(&id, self.repo, ref.ptr) != 0) return false;
        if (!fromLibgit(id).eql(oid)) return false;
        var commit: ?*c.git_commit = null;
        if (c.git_commit_lookup(&commit, self.repo, &id) != 0) return false;
        c.git_commit_free(commit);
        return true;
    }

    fn cacheTip(self: *Remote, ref: [:0]const u8, id: c.git_oid) void {
        var target: ?*c.git_reference = null;
        if (c.git_reference_create(&target, self.repo, ref.ptr, &id, 1, null) == 0) c.git_reference_free(target);
    }

    fn lookupCommit(self: *Remote, oid: GitOid) !*c.git_commit {
        const id = toLibgit(oid);
        var commit: ?*c.git_commit = null;
        try checkLibgit(c.git_commit_lookup(&commit, self.repo, &id), false);
        return commit.?;
    }

    fn writeProjection(self: *Remote, projection: []const ProjectionEntry) !c.git_oid {
        var index: ?*c.git_index = null;
        try checkLibgit(c.git_index_new(&index), false);
        defer c.git_index_free(index);
        for (projection) |entry| {
            if (entry.path.len == 0 or std.mem.indexOfScalar(u8, entry.path, 0) != null) return error.InvalidProjectionPath;
            const path = try self.allocator.dupeSentinel(u8, entry.path, 0);
            defer self.allocator.free(path);
            var node = std.mem.zeroes(c.git_index_entry);
            node.path = path.ptr;
            node.mode = switch (entry.kind) {
                .symlink => c.GIT_FILEMODE_LINK,
                .file => if (entry.executable) c.GIT_FILEMODE_BLOB_EXECUTABLE else c.GIT_FILEMODE_BLOB,
            };
            try checkLibgit(c.git_blob_create_from_buffer(&node.id, self.repo, entry.data.ptr, entry.data.len), false);
            try checkLibgit(c.git_index_add(index, &node), false);
        }
        if (c.git_index_entrycount(index) != projection.len) return error.InvalidProjectionPath;
        var id: c.git_oid = undefined;
        try checkLibgit(c.git_index_write_tree_to(&id, index, self.repo), false);
        return id;
    }

    fn writeCommit(
        self: *Remote,
        tree_id: c.git_oid,
        parent: ?GitOid,
        root: Root,
        message: []const u8,
        signature: Signature,
        timestamp: i64,
    ) !c.git_oid {
        if (signature.name.len == 0 or signature.email.len == 0 or
            std.mem.indexOfAny(u8, signature.name, "\x00\r\n<>") != null or
            std.mem.indexOfAny(u8, signature.email, "\x00\r\n<> ") != null) return error.InvalidSignature;
        if (std.mem.indexOfScalar(u8, message, 0) != null) return error.InvalidProjectionMessage;
        const author = try self.allocator.dupeSentinel(u8, signature.name, 0);
        defer self.allocator.free(author);
        const email = try self.allocator.dupeSentinel(u8, signature.email, 0);
        defer self.allocator.free(email);
        const body = try std.fmt.allocPrintSentinel(self.allocator, "{s}\n\n" ++ root_prefix ++ "{x}\n", .{ std.mem.trimEnd(u8, message, "\r\n"), root.bytes }, 0);
        defer self.allocator.free(body);
        var sig: ?*c.git_signature = null;
        try checkLibgit(c.git_signature_new(&sig, author.ptr, email.ptr, timestamp, 0), false);
        defer c.git_signature_free(sig);
        var tree: ?*c.git_tree = null;
        try checkLibgit(c.git_tree_lookup(&tree, self.repo, &tree_id), false);
        defer c.git_tree_free(tree);
        var parents: [1]?*const c.git_commit = undefined;
        if (parent) |id| parents[0] = try self.lookupCommit(id);
        defer if (parent != null) c.git_commit_free(@constCast(parents[0]));
        var id: c.git_oid = undefined;
        try checkLibgit(c.git_commit_create(
            &id,
            self.repo,
            null,
            sig,
            sig,
            null,
            body.ptr,
            tree,
            if (parent == null) 0 else 1,
            if (parent == null) null else &parents,
        ), false);
        return id;
    }

    fn lease(self: *Remote, ref: []const u8, tip: ?GitOid) ![]u8 {
        var hex: [40]u8 = undefined;
        return std.fmt.allocPrint(self.allocator, "--force-with-lease={s}:{s}", .{ ref, if (tip) |id| id.format(&hex) else "" });
    }

    fn update(self: *Remote, ref: []const u8, tip: c.git_oid) ![]u8 {
        var hex: [40]u8 = undefined;
        return std.fmt.allocPrint(self.allocator, "{s}:{s}", .{ fromLibgit(tip).format(&hex), ref });
    }

    fn refspec(self: *Remote, remote: []const u8, local: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "+{s}:{s}", .{ remote, local });
    }
};

fn checkLibgit(result: c_int, positive_ok: bool) !void {
    if (result != 0 and (!positive_ok or result < 0)) return error.GitObjectError;
}

fn fromLibgit(id: c.git_oid) GitOid {
    var result: GitOid = undefined;
    @memcpy(&result.bytes, id.id[0..result.bytes.len]);
    return result;
}

fn toLibgit(id: GitOid) c.git_oid {
    var result = std.mem.zeroes(c.git_oid);
    @memcpy(result.id[0..id.bytes.len], &id.bytes);
    return result;
}

fn parseTips(bytes: []const u8, names: RefNames) !Tips {
    var tips: Tips = .{};
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidAdvertisement;
        const name = line[tab + 1 ..];
        const target = if (std.mem.eql(u8, name, names.projection))
            &tips.projection
        else if (std.mem.eql(u8, name, names.carrier))
            &tips.carrier
        else if (std.mem.eql(u8, name, legacy_carrier_ref))
            &tips.legacy
        else
            continue;
        target.* = try GitOid.fromHex(line[0..tab]);
    }
    return tips;
}

fn snapshotRoot(archive: []const u8) Root {
    return Root.of("superdetermine-snapshot-v2", archive);
}

fn commitRoot(commit: *c.git_commit) !Root {
    const body = c.git_commit_message(commit) orelse return error.StaleCarrier;
    const message = std.mem.trimEnd(u8, std.mem.span(body), "\r\n");
    const line = if (std.mem.lastIndexOfScalar(u8, message, '\n')) |i| message[i + 1 ..] else message;
    if (!std.mem.startsWith(u8, line, root_prefix) or line.len != root_prefix.len + 64) return error.StaleCarrier;
    var root: Root = undefined;
    _ = std.fmt.hexToBytes(&root.bytes, line[root_prefix.len..]) catch return error.StaleCarrier;
    return root;
}

fn gitFailure(stderr: []const u8) anyerror {
    if (std.ascii.findIgnoreCase(stderr, "authentication failed") != null or
        std.ascii.findIgnoreCase(stderr, "could not read Username") != null or
        std.ascii.findIgnoreCase(stderr, "error: 401") != null) return error.AuthenticationRequired;
    if (std.ascii.findIgnoreCase(stderr, "repository not found") != null or
        std.ascii.findIgnoreCase(stderr, "error: 404") != null) return error.RepositoryNotFound;
    if (std.ascii.findIgnoreCase(stderr, "permission denied") != null or
        std.ascii.findIgnoreCase(stderr, "error: 403") != null) return error.PermissionDenied;
    if (std.ascii.findIgnoreCase(stderr, "does not support --atomic") != null) return error.AtomicPushUnsupported;
    if (std.ascii.findIgnoreCase(stderr, "stale info") != null or
        std.ascii.findIgnoreCase(stderr, "couldn't find remote ref") != null or
        std.ascii.findIgnoreCase(stderr, "failed to update ref") != null) return error.RemoteChanged;
    last_error = if (std.ascii.findIgnoreCase(stderr, "certificate") != null)
        "Git could not validate the remote TLS certificate"
    else if (std.ascii.findIgnoreCase(stderr, "could not resolve host") != null)
        "Git could not resolve the remote host"
    else if (std.ascii.findIgnoreCase(stderr, "failed to connect") != null)
        "Git could not connect to the remote"
    else if (std.ascii.findIgnoreCase(stderr, "pre-receive hook declined") != null)
        "The remote rejected the update in its pre-receive hook"
    else
        "Git exited without completing the requested operation";
    return error.GitCommandFailed;
}

const authorization_var = "GIT_CONFIG_VALUE_4";

fn gitEnvironment(allocator: Allocator, remote: []const u8, credentials: ?Credentials) !std.process.Environ.Map {
    const inherited: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    var env = try inherited.createMap(allocator);
    errdefer deinitEnvironment(&env);
    for ([_][]const u8{
        "GIT_DIR",                          "GIT_COMMON_DIR",   "GIT_WORK_TREE", "GIT_INDEX_FILE",        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",    "GIT_CONFIG",    "GIT_CONFIG_PARAMETERS", "GIT_ASKPASS",
        "SSH_ASKPASS",                      "GIT_CURL_VERBOSE",
    }) |key| _ = env.swapRemove(key);
    const config_keys = try allocator.alloc([]const u8, env.count());
    defer allocator.free(config_keys);
    var count: usize = 0;
    for (env.keys()) |key| {
        if (!std.mem.startsWith(u8, key, "GIT_TRACE")) continue;
        config_keys[count] = key;
        count += 1;
    }
    for (config_keys[0..count]) |key| _ = env.swapRemove(key);

    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_CONFIG_COUNT", "4");
    try env.put("GIT_CONFIG_KEY_0", "credential.helper");
    try env.put("GIT_CONFIG_VALUE_0", "");
    try env.put("GIT_CONFIG_KEY_1", "core.askPass");
    try env.put("GIT_CONFIG_VALUE_1", "");
    try env.put("GIT_CONFIG_KEY_2", "http.extraHeader");
    try env.put("GIT_CONFIG_VALUE_2", "");
    try env.put("GIT_CONFIG_KEY_3", "http.followRedirects");
    try env.put("GIT_CONFIG_VALUE_3", "false");

    if (credentials) |auth| if (std.ascii.startsWithIgnoreCase(remote, "https://")) {
        const raw = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ auth.username, auth.password });
        defer {
            @memset(raw, 0);
            allocator.free(raw);
        }
        const encoder = std.base64.standard.Encoder;
        const prefix = "Authorization: Basic ";
        const value = try allocator.alloc(u8, prefix.len + encoder.calcSize(raw.len));
        defer {
            @memset(value, 0);
            allocator.free(value);
        }
        @memcpy(value[0..prefix.len], prefix);
        _ = encoder.encode(value[prefix.len..], raw);
        const key = try std.fmt.allocPrint(allocator, "http.{s}.extraHeader", .{remote});
        defer allocator.free(key);
        try env.put("GIT_CONFIG_KEY_4", key);
        try env.put(authorization_var, value);
        try env.put("GIT_CONFIG_COUNT", "5");
    };
    return env;
}

fn deinitEnvironment(env: *std.process.Environ.Map) void {
    if (env.get(authorization_var)) |value| @memset(@constCast(value), 0);
    env.deinit();
}

test "incremental carrier pushes retain previous objects and fetch the exact latest snapshot" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const source = try makeTestPath(allocator, root, "source");
    defer allocator.free(source);
    const publish_cache = try makeTestPath(allocator, root, "publish");
    defer allocator.free(publish_cache);
    const republish_cache = try makeTestPath(allocator, root, "republish");
    defer allocator.free(republish_cache);
    const fetch_cache = try makeTestPath(allocator, root, "fetch");
    defer allocator.free(fetch_cache);
    const remote_path = try makeTestPath(allocator, root, "remote");
    defer allocator.free(remote_path);
    {
        var initializer = try Remote.open(allocator, io, remote_path, "", null);
        initializer.deinit();
    }
    try tmp.dir.createDirPath(io, "source/.sdt/objects");
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/index", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/objects/stable", .data = "unchanged SDT object" });
    const first = try apricot.sdt_adapter.captureRepository(allocator, io, source);
    defer allocator.free(first);
    const signature: Signature = .{ .name = "Tester", .email = "test@example.test" };
    const push_a = first_push: {
        var writer = try Remote.open(allocator, io, publish_cache, remote_path, null);
        defer writer.deinit();
        break :first_push try writer.publish("main", first, &.{.{ .path = "project", .kind = .file, .data = "a" }}, "first", signature, 1);
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/objects/new", .data = "new SDT object" });
    const second = try apricot.sdt_adapter.captureRepository(allocator, io, source);
    defer allocator.free(second);
    const push_b = second_push: {
        var writer = try Remote.open(allocator, io, republish_cache, remote_path, null);
        defer writer.deinit();
        break :second_push try writer.publish("main", second, &.{.{ .path = "project", .kind = .file, .data = "b" }}, "second", signature, 2);
    };
    try testing.expect(!push_a.carrier_commit.eql(push_b.carrier_commit));
    try testing.expect(!push_a.carrier_root.eql(push_b.carrier_root));

    var reader = try Remote.open(allocator, io, fetch_cache, remote_path, null);
    defer reader.deinit();
    const fetched = (try reader.fetch("main", true, null)) orelse return error.TestUnexpectedResult;
    switch (fetched) {
        .fetched => |snapshot| {
            defer snapshot.deinit(allocator);
            try testing.expectEqualSlices(u8, second, snapshot.archive_bytes);
            try testing.expect(push_b.carrier_commit.eql(snapshot.carrier_commit));
            try testing.expect(push_b.commit.eql(snapshot.commit));
        },
        .unchanged => return error.TestUnexpectedResult,
    }
    const unchanged = (try reader.fetch("main", false, push_b.carrier_commit)) orelse return error.TestUnexpectedResult;
    try testing.expect(unchanged == .unchanged);
}

fn makeTestPath(allocator: Allocator, root: [:0]const u8, child: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ root, child });
}
