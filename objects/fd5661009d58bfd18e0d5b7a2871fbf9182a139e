const std = @import("std");
const c = @import("git2");
const adapter = @import("apricot").sdt_adapter;

const archive_prefix = "APCTSDT1";
const snapshot_prefix = "APCTSDT2";
const manifest_name = "snapshot-v2";
const objects_name = "objects";
const archive_header_size = 20;
const entry_header_size = 17;
const chunk_size = 4 * 1024 * 1024;
const id_size = 20;

fn check(result: c_int) !void {
    if (result < 0) return error.GitError;
}

fn objectName(id: *const c.git_oid) [id_size * 2:0]u8 {
    var name: [id_size * 2:0]u8 = undefined;
    name[id_size * 2] = 0;
    _ = c.git_oid_fmt(&name, id);
    return name;
}

pub fn write(allocator: std.mem.Allocator, repo: *c.git_repository, archive_bytes: []const u8) !c.git_oid {
    const archive = try adapter.decodeBorrowedArchive(allocator, @constCast(archive_bytes));
    defer archive.deinit(allocator);

    var database: ?*c.git_odb = null;
    try check(c.git_repository_odb(&database, repo));
    defer c.git_odb_free(database);
    var objects: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&objects, repo, null));
    defer c.git_treebuilder_free(objects);

    var manifest: std.ArrayList(u8) = .empty;
    defer manifest.deinit(allocator);
    try manifest.appendSlice(allocator, snapshot_prefix);
    try manifest.appendSlice(allocator, archive_bytes[archive_prefix.len..archive_header_size]);
    var cursor: usize = archive_header_size;
    for (archive.entries) |entry| {
        const data_offset = cursor + entry_header_size + entry.path.len;
        try manifest.appendSlice(allocator, archive_bytes[cursor..data_offset]);
        cursor = data_offset + entry.data.len;
        var chunks = std.mem.window(u8, entry.data, chunk_size, chunk_size);
        while (chunks.next()) |chunk| {
            var id: c.git_oid = undefined;
            try check(c.git_odb_hash(&id, chunk.ptr, chunk.len, c.GIT_OBJECT_BLOB));
            if (c.git_odb_exists(database, &id) == 0) {
                try check(c.git_odb_write(&id, database, chunk.ptr, chunk.len, c.GIT_OBJECT_BLOB));
            }
            const name = objectName(&id);
            try check(c.git_treebuilder_insert(null, objects, &name, &id, c.GIT_FILEMODE_BLOB));
            try manifest.appendSlice(allocator, id.id[0..id_size]);
        }
    }

    var manifest_id: c.git_oid = undefined;
    try check(c.git_odb_write(&manifest_id, database, manifest.items.ptr, manifest.items.len, c.GIT_OBJECT_BLOB));
    var objects_id: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&objects_id, objects));
    var root: ?*c.git_treebuilder = null;
    try check(c.git_treebuilder_new(&root, repo, null));
    defer c.git_treebuilder_free(root);
    try check(c.git_treebuilder_insert(null, root, manifest_name, &manifest_id, c.GIT_FILEMODE_BLOB));
    try check(c.git_treebuilder_insert(null, root, objects_name, &objects_id, c.GIT_FILEMODE_TREE));
    var root_id: c.git_oid = undefined;
    try check(c.git_treebuilder_write(&root_id, root));
    return root_id;
}

fn take(bytes: []const u8, cursor: *usize, length: usize) ![]const u8 {
    if (length > bytes.len - cursor.*) return error.InvalidSnapshotManifest;
    const start = cursor.*;
    cursor.* += length;
    return bytes[start..cursor.*];
}

fn blobBytes(blob: *const c.git_blob) []const u8 {
    const size = c.git_blob_rawsize(blob);
    if (size == 0) return &.{};
    const data: [*]const u8 = @ptrCast(c.git_blob_rawcontent(blob));
    return data[0..@intCast(size)];
}

pub fn read(allocator: std.mem.Allocator, repo: *c.git_repository, tree: *c.git_tree) !?[]u8 {
    const manifest_entry = c.git_tree_entry_byname(tree, manifest_name) orelse return null;
    const objects_entry = c.git_tree_entry_byname(tree, objects_name) orelse return error.InvalidSnapshotManifest;
    if (c.git_tree_entry_filemode(manifest_entry) != c.GIT_FILEMODE_BLOB or
        c.git_tree_entry_filemode(objects_entry) != c.GIT_FILEMODE_TREE) return error.InvalidSnapshotManifest;

    var manifest_blob: ?*c.git_blob = null;
    try check(c.git_blob_lookup(&manifest_blob, repo, c.git_tree_entry_id(manifest_entry)));
    defer c.git_blob_free(manifest_blob);
    var objects: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&objects, repo, c.git_tree_entry_id(objects_entry)));
    defer c.git_tree_free(objects);
    const manifest = blobBytes(manifest_blob.?);
    var cursor: usize = 0;
    const head = try take(manifest, &cursor, archive_header_size);
    if (!std.mem.startsWith(u8, head, snapshot_prefix)) return error.InvalidSnapshotManifest;
    const entries = std.mem.readInt(u64, head[12..20], .little);
    if (entries > 1_000_000) return error.InvalidSnapshotManifest;

    var archive: std.ArrayList(u8) = .empty;
    errdefer archive.deinit(allocator);
    try archive.appendSlice(allocator, archive_prefix);
    try archive.appendSlice(allocator, head[snapshot_prefix.len..]);
    for (0..@intCast(entries)) |_| {
        const header = try take(manifest, &cursor, entry_header_size);
        const path = try take(manifest, &cursor, std.mem.readInt(u32, header[1..5], .little));
        try archive.appendSlice(allocator, header);
        try archive.appendSlice(allocator, path);
        var remaining = std.mem.readInt(u64, header[9..17], .little);
        const chunk_count = remaining / chunk_size + @intFromBool(remaining % chunk_size != 0);
        if (chunk_count > (manifest.len - cursor) / id_size) return error.InvalidSnapshotManifest;
        while (remaining > 0) {
            const id_bytes = try take(manifest, &cursor, id_size);
            const name = std.fmt.bytesToHex(id_bytes[0..id_size].*, .lower);
            var name_z: [id_size * 2:0]u8 = undefined;
            @memcpy(name_z[0 .. id_size * 2], &name);
            name_z[id_size * 2] = 0;
            const entry = c.git_tree_entry_byname(objects, &name_z) orelse return error.InvalidSnapshotManifest;
            if (c.git_tree_entry_filemode(entry) != c.GIT_FILEMODE_BLOB or
                !std.mem.eql(u8, c.git_tree_entry_id(entry).*.id[0..id_size], id_bytes)) return error.InvalidSnapshotManifest;
            var content_blob: ?*c.git_blob = null;
            try check(c.git_blob_lookup(&content_blob, repo, c.git_tree_entry_id(entry)));
            defer c.git_blob_free(content_blob);
            const content = blobBytes(content_blob.?);
            const length = @min(chunk_size, remaining);
            if (content.len != length) return error.InvalidSnapshotManifest;
            try archive.appendSlice(allocator, content);
            remaining -= length;
        }
    }
    if (cursor != manifest.len) return error.InvalidSnapshotManifest;
    const decoded = try adapter.decodeBorrowedArchive(allocator, archive.items);
    defer decoded.deinit(allocator);
    return try archive.toOwnedSlice(allocator);
}

test "snapshot tree splits large files, reuses identical chunks, and restores the exact archive" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = c.git_libgit2_init();
    defer _ = c.git_libgit2_shutdown();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "source/.sdt/objects");
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/index", .data = "" });
    const chunk = try allocator.alloc(u8, chunk_size * 2 + 1);
    defer allocator.free(chunk);
    @memset(chunk, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/objects/file-a", .data = chunk });
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/objects/file-b", .data = chunk });
    const source = try tmp.dir.realPathFileAlloc(io, "source", allocator);
    defer allocator.free(source);
    const archive = try adapter.captureRepository(allocator, io, source);
    defer allocator.free(archive);

    const parent = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(parent);
    const repo_path = try std.fmt.allocPrintSentinel(allocator, "{s}/repo", .{parent}, 0);
    defer allocator.free(repo_path);
    var repo: ?*c.git_repository = null;
    try check(c.git_repository_init(&repo, repo_path, 1));
    defer c.git_repository_free(repo);
    const id = try write(allocator, repo.?, archive);
    const repeated = try write(allocator, repo.?, archive);
    try std.testing.expect(c.git_oid_equal(&id, &repeated) != 0);
    var tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&tree, repo, &id));
    defer c.git_tree_free(tree);
    const restored = (try read(allocator, repo.?, tree.?)).?;
    defer allocator.free(restored);
    try std.testing.expectEqualSlices(u8, archive, restored);
    var objects: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&objects, repo, c.git_tree_entry_id(c.git_tree_entry_byname(tree, objects_name))));
    defer c.git_tree_free(objects);
    try std.testing.expectEqual(2, c.git_tree_entrycount(objects));
    try std.testing.expectEqual(@as(?[]u8, null), try read(allocator, repo.?, objects.?));

    chunk[chunk.len - 1] = 'b';
    try tmp.dir.writeFile(io, .{ .sub_path = "source/.sdt/objects/file-b", .data = chunk });
    const updated_archive = try adapter.captureRepository(allocator, io, source);
    defer allocator.free(updated_archive);
    const updated_id = try write(allocator, repo.?, updated_archive);
    var updated_tree: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&updated_tree, repo, &updated_id));
    defer c.git_tree_free(updated_tree);
    var updated_objects: ?*c.git_tree = null;
    try check(c.git_tree_lookup(&updated_objects, repo, c.git_tree_entry_id(c.git_tree_entry_byname(updated_tree, objects_name))));
    defer c.git_tree_free(updated_objects);
    try std.testing.expectEqual(3, c.git_tree_entrycount(updated_objects));
    for (0..c.git_tree_entrycount(objects)) |index| {
        const old_entry = c.git_tree_entry_byindex(objects, index);
        const new_entry = c.git_tree_entry_byname(updated_objects, c.git_tree_entry_name(old_entry));
        try std.testing.expect(new_entry != null);
        try std.testing.expect(c.git_oid_equal(c.git_tree_entry_id(old_entry), c.git_tree_entry_id(new_entry)) != 0);
    }
}
