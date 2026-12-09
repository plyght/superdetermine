const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const builtin = @import("builtin");
const oid = @import("oid.zig");
const object = @import("object.zig");
const cdc = @import("cdc.zig");
const config = @import("config.zig");
const lazy = @import("lazy.zig");
const Oid = oid.Oid;

/// The on-disk content-addressed store, rooted at `.sdt/`.
///
/// Layout:
///   .sdt/objects/aa/bbbb..   loose objects & chunks, sharded by first hex byte.
///                            The file name is the full hex Oid; contents are the
///                            raw object encoding (chunks are stored verbatim).
///   .sdt/refs/heads/<name>   branch pointers (hex change Oid + '\n').
///   .sdt/HEAD                current branch: "ref: refs/heads/<name>\n".
///
/// Objects and chunks share one namespace keyed by BLAKE3(content). Writes are
/// idempotent: storing content that already exists is a no-op, which is the
/// whole point of content addressing (dedup across versions/branches/workspaces).
/// The repository directory name.
pub const dir_name = ".sdt";

pub const chunk_key_file = "chunkkey";

const tmp_prefix = "tmp-";
var tmp_seq: std.atomic.Value(u64) = .init(0);

fn tempName(io: std.Io, buf: []u8) ![]const u8 {
    var rand: [8]u8 = undefined;
    try io.randomSecure(&rand);
    const n = tmp_seq.fetchAdd(1, .monotonic);
    return std.fmt.bufPrint(buf, tmp_prefix ++ "{d}-{d}-{x:0>16}", .{
        std.c.getpid(),
        n,
        std.mem.readInt(u64, &rand, .little),
    }) catch unreachable;
}

/// How hard a write works to still be there after the power goes out.
///
/// A rename is atomic, so a reader never sees half an object — but atomic is
/// not durable. Until the file's bytes and the directory entry naming them have
/// both reached the disk, a crash can take either one, and the object is gone
/// or, worse, present and empty. `strict` pays for the barriers; `fast` trades
/// them for throughput on a machine where losing the last few seconds of
/// captures is acceptable.
pub const Durability = enum { strict, fast };

/// How far down a flush has to push before it returns.
///
/// Darwin's `fsync` only hands the write to the drive and returns; the drive is
/// free to keep it in its own volatile cache, so a power loss can still take it.
/// `F_FULLFSYNC` is the call that asks the drive to empty that cache, and is the
/// only barrier a power loss respects there — at roughly sixty times the cost,
/// measured, because it drains the whole device queue and not just this file.
///
/// That price is also the reason the two levels are worth separating. Draining
/// the device queue drains everything already in it, so an `ordered` flush per
/// object followed by one `full` flush at the moment a name is published makes
/// every object that name reaches durable too, for one barrier instead of one
/// per object. Elsewhere `fsync` is already the full barrier and the two levels
/// are the same call.
pub const Barrier = enum { ordered, full };

/// Push a file's bytes out of the caches `barrier` covers.
pub fn syncFile(io: std.Io, file: std.Io.File, barrier: Barrier) !void {
    if (barrier == .full and builtin.os.tag == .macos) {
        // Refused on some filesystems (network mounts, some VM shares), where
        // the plain fsync below is the best available.
        if (std.c.fcntl(file.handle, std.c.F.FULLFSYNC, @as(c_int, 0)) != -1) return;
    }
    try file.sync(io);
}

pub const packed_magic = "\x00sdtobj\x01";
const packed_header_len = packed_magic.len + 1 + 8;
const native_pack = @import("native_pack.zig");
const compress_threshold = 256;
const tree_blocks_method = 2;
const tree_block_tag = "\x00sdt-tree-block\x01";
const tree_block_config: cdc.Config = .{ .min_size = 4 * 1024, .avg_size = 8 * 1024, .max_size = 32 * 1024 };
const tree_block_threshold = 256 * 1024;
const snapshot_pack_start = 16;
const snapshot_pack_entries = 16 * 1024;
const snapshot_pack_bytes = 128 * 1024 * 1024;
pub const object_publication_lock = "object-publication.lock";

const DeflateCompressor = opaque {};
const DeflateDecompressor = opaque {};
extern "c" fn libdeflate_alloc_compressor(level: c_int) ?*DeflateCompressor;
extern "c" fn libdeflate_free_compressor(compressor: *DeflateCompressor) void;
extern "c" fn libdeflate_zlib_compress(compressor: *DeflateCompressor, source: [*]const u8, source_len: usize, destination: [*]u8, destination_len: usize) usize;
extern "c" fn libdeflate_alloc_decompressor() ?*DeflateDecompressor;
extern "c" fn libdeflate_free_decompressor(decompressor: *DeflateDecompressor) void;
extern "c" fn libdeflate_zlib_decompress_ex(decompressor: *DeflateDecompressor, source: [*]const u8, source_len: usize, destination: [*]u8, destination_len: usize, actual_source_len: *usize, actual_destination_len: *usize) c_int;

pub const PackCompressor = struct {
    handle: *DeflateCompressor,
    level: c_int,

    pub fn init(level: c_int) !PackCompressor {
        return .{ .handle = libdeflate_alloc_compressor(level) orelse return error.OutOfMemory, .level = level };
    }

    pub fn deinit(self: PackCompressor) void {
        libdeflate_free_compressor(self.handle);
    }

    pub fn worthRecompressing(self: PackCompressor, bytes: []const u8) bool {
        if (bytes.len < 64 * 1024) return true;
        const samples = 4;
        const sample_len = 2048;
        var output: [sample_len - packed_header_len]u8 = undefined;
        for (0..samples) |i| {
            const start = (bytes.len - sample_len) * i / (samples - 1);
            const sample = bytes[start..][0..sample_len];
            if (libdeflate_zlib_compress(self.handle, sample.ptr, sample.len, &output, output.len) != 0) return true;
        }
        return false;
    }
};

pub const Store = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    root: std.Io.Dir, // handle to the `.sdt` directory
    gear: ?cdc.GearTable = null,
    durability: Durability = .strict,
    compress: ?bool = null,
    thin: bool = false,
    pack_reader: ?native_pack.Reader = null,
    pack_read_view: ?native_pack.ReadView = null,
    pack_writer: ?native_pack.Writer = null,
    snapshot_loose_remaining: ?usize = null,
    compressor: ?PackCompressor = null,
    decompressor: ?*DeflateDecompressor = null,

    pub const Error = error{
        NotARepo,
        RepoExists,
        ObjectNotFound,
        ContentUnavailable,
        CorruptObject,
        ObjectIdMismatch,
        RefNotFound,
        InvalidRef,
    };

    /// Create `.sdt/...` under `dir`. Errors `RepoExists` if a repo is already
    /// present.
    pub fn init(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Store {
        if (dir.access(io, dir_name, .{})) |_| return Error.RepoExists else |_| {}
        try dir.createDirPath(io, dir_name ++ "/objects");
        try dir.createDirPath(io, dir_name ++ "/refs/heads");
        try dir.writeFile(io, .{ .sub_path = dir_name ++ "/HEAD", .data = "ref: refs/heads/main\n" });

        const hex = std.fmt.bytesToHex(try cdc.randomKey(io), .lower);
        var line: [cdc.key_len * 2 + 1]u8 = undefined;
        @memcpy(line[0 .. cdc.key_len * 2], &hex);
        line[cdc.key_len * 2] = '\n';
        try dir.writeFile(io, .{ .sub_path = dir_name ++ "/" ++ chunk_key_file, .data = &line });

        return open(io, alloc, dir);
    }

    /// Open an existing `.sdt` repo.
    pub fn open(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Store {
        const root = dir.openDir(io, dir_name, .{}) catch return Error.NotARepo;
        var s: Store = .{ .io = io, .alloc = alloc, .root = root };
        s.gear = loadGear(io, root);
        s.durability = loadDurability(&s, alloc);
        s.thin = loadThin(&s, alloc);
        return s;
    }

    fn loadThin(self: *Store, alloc: std.mem.Allocator) bool {
        var out = false;
        if (config.get(self, alloc, lazy.thin_key)) |maybe| {
            if (maybe) |v| {
                defer alloc.free(v);
                out = lazy.boolOf(v);
            }
        } else |_| {}
        return out;
    }

    fn loadDurability(self: *Store, alloc: std.mem.Allocator) Durability {
        var out: Durability = .strict;
        if (config.get(self, alloc, "store.durability")) |maybe| {
            if (maybe) |v| {
                defer alloc.free(v);
                out = std.meta.stringToEnum(Durability, v) orelse out;
            }
        } else |_| {}
        return out;
    }

    /// Flush the directory entry itself, so a crash cannot lose a name that a
    /// just-completed rename put there.
    fn syncDir(self: *Store, sub_path: []const u8, barrier: Barrier) !void {
        if (self.durability == .fast) return;
        // Zig opens a non-iterable directory with O_PATH on Linux. Such a
        // descriptor is valid for *at operations but fsync rejects it with EBADF.
        // Request iteration so this is a real read-only directory descriptor.
        var dir = try self.root.openDir(self.io, sub_path, .{ .iterate = true });
        defer dir.close(self.io);
        try self.syncDirHandle(dir, barrier);
    }

    fn syncDirHandle(self: *Store, dir: std.Io.Dir, barrier: Barrier) !void {
        try syncFile(self.io, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } }, barrier);
    }

    /// Write the staging copy of an atomic write. Under `strict` the bytes are
    /// on the disk before the rename that publishes them, so the name and the
    /// content can never land out of order.
    fn writeStaged(self: *Store, dir: std.Io.Dir, sub_path: []const u8, content: []const u8, barrier: Barrier) !void {
        if (self.durability == .fast) {
            return dir.writeFile(self.io, .{ .sub_path = sub_path, .data = content });
        }
        var file = try dir.createFile(self.io, sub_path, .{});
        defer file.close(self.io);
        try file.writePositionalAll(self.io, content, 0);
        try syncFile(self.io, file, barrier);
    }

    pub fn compressesObjects(self: *Store) bool {
        if (self.compress) |c| return c;
        var on = true;
        if (config.get(self, self.alloc, "store.compress")) |maybe| {
            if (maybe) |v| {
                defer self.alloc.free(v);
                const t = std.mem.trim(u8, v, " \t\r\n");
                if (std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "false") or
                    std.ascii.eqlIgnoreCase(t, "no") or std.mem.eql(u8, t, "0")) on = false;
            }
        } else |_| {}
        self.compress = on;
        return on;
    }

    fn packForDisk(self: *Store, content: []const u8) !?[]u8 {
        const level: c_int = if (self.pack_writer == null) 6 else 3;
        const enabled = content.len >= compress_threshold and self.compressesObjects();
        if (enabled) {
            if (self.compressor) |old| {
                if (old.level != level) {
                    old.deinit();
                    self.compressor = null;
                }
            }
            if (self.compressor == null) self.compressor = try PackCompressor.init(level);
        }
        return packForDiskWith(self.alloc, content, if (enabled) self.compressor else null);
    }

    pub fn packForDiskWith(alloc: std.mem.Allocator, content: []const u8, compressor: ?PackCompressor) !?[]u8 {
        if (content.len >= compress_threshold) if (compressor) |codec| {
            const out = try alloc.alloc(u8, content.len - 1);
            errdefer alloc.free(out);
            const payload = out[packed_header_len..];
            const compressed_len = libdeflate_zlib_compress(codec.handle, content.ptr, content.len, payload.ptr, payload.len);
            if (compressed_len != 0) {
                @memcpy(out[0..packed_magic.len], packed_magic);
                out[packed_magic.len] = 1;
                std.mem.writeInt(u64, out[packed_magic.len + 1 ..][0..8], content.len, .little);
                return try alloc.realloc(out, packed_header_len + compressed_len);
            }
            alloc.free(out);
        };
        if (!std.mem.startsWith(u8, content, packed_magic)) return null;
        const buf = try alloc.alloc(u8, packed_header_len + content.len);
        @memcpy(buf[0..packed_magic.len], packed_magic);
        buf[packed_magic.len] = 0;
        std.mem.writeInt(u64, buf[packed_magic.len + 1 ..][0..8], content.len, .little);
        @memcpy(buf[packed_header_len..], content);
        return buf;
    }

    fn unpackFromDisk(self: *Store, raw: []const u8) !?[]u8 {
        if (raw.len < packed_header_len or !std.mem.startsWith(u8, raw, packed_magic)) return null;
        const method = raw[packed_magic.len];
        const raw_len = std.math.cast(usize, std.mem.readInt(u64, raw[packed_magic.len + 1 ..][0..8], .little)) orelse return Error.CorruptObject;
        const payload = raw[packed_header_len..];
        switch (method) {
            0 => {
                if (payload.len != raw_len) return Error.CorruptObject;
                return try self.alloc.dupe(u8, payload);
            },
            1 => {
                if (self.decompressor == null) self.decompressor = libdeflate_alloc_decompressor() orelse return error.OutOfMemory;
                const data = try self.alloc.alloc(u8, raw_len);
                errdefer self.alloc.free(data);
                var source_len: usize = undefined;
                var decoded_len: usize = undefined;
                const result = libdeflate_zlib_decompress_ex(self.decompressor.?, payload.ptr, payload.len, data.ptr, data.len, &source_len, &decoded_len);
                if (result != 0 or decoded_len != raw_len or source_len != payload.len) return Error.CorruptObject;
                return data;
            },
            else => return Error.CorruptObject,
        }
    }

    fn isPackedTree(raw: []const u8) bool {
        return raw.len >= packed_header_len and std.mem.startsWith(u8, raw, packed_magic) and raw[packed_magic.len] == tree_blocks_method;
    }

    pub fn hasPackedTree(self: *Store, id: Oid) bool {
        var path_buf: [80]u8 = undefined;
        var header: [packed_header_len]u8 = undefined;
        const data = self.root.readFile(self.io, objectPath(id, &path_buf), &header) catch {
            return self.packs().hasPrefix(id, packed_magic ++ &[_]u8{tree_blocks_method}) catch false;
        };
        return isPackedTree(data);
    }

    fn unpackObject(self: *Store, raw: []const u8, storage_ids: ?*std.ArrayList(Oid), source: anytype) !?[]u8 {
        if (!isPackedTree(raw)) return self.unpackFromDisk(raw);

        const ids = raw[packed_header_len..];
        const len = std.math.cast(usize, std.mem.readInt(u64, raw[packed_magic.len + 1 ..][0..8], .little)) orelse return Error.CorruptObject;
        if (ids.len == 0 or ids.len % Oid.len != 0 or len < tree_block_threshold) return Error.CorruptObject;
        const count = ids.len / Oid.len;
        if (count < 1 + (len - 1) / tree_block_config.max_size or
            count - 1 > len / tree_block_config.min_size) return Error.CorruptObject;

        const data = try self.alloc.alloc(u8, len);
        errdefer self.alloc.free(data);
        const prior_count = if (storage_ids) |list| list.items.len else 0;
        errdefer if (storage_ids) |list| list.shrinkRetainingCapacity(prior_count);
        var offset: usize = 0;
        for (0..count) |i| {
            const id: Oid = .{ .bytes = ids[i * Oid.len ..][0..Oid.len].* };
            const encoded = (if (@TypeOf(source) == void) self.readStoredObject(id) else source.readStored(id)) catch |e| switch (e) {
                Error.ObjectNotFound => return Error.CorruptObject,
                else => return e,
            };
            defer if (@TypeOf(source) == void) self.alloc.free(encoded);
            if (isPackedTree(encoded)) return Error.CorruptObject;
            if (encoded.len >= packed_header_len and std.mem.startsWith(u8, encoded, packed_magic) and
                std.mem.readInt(u64, encoded[packed_magic.len + 1 ..][0..8], .little) > tree_block_tag.len + tree_block_config.max_size)
                return Error.CorruptObject;
            const unpacked = try self.unpackFromDisk(encoded);
            defer if (unpacked) |bytes| self.alloc.free(bytes);
            const block = unpacked orelse encoded;
            if (!std.mem.startsWith(u8, block, tree_block_tag) or !Oid.ofBytes(block).eql(id)) return Error.CorruptObject;
            const payload = block[tree_block_tag.len..];
            if (payload.len == 0 or payload.len > tree_block_config.max_size or payload.len > data.len - offset) return Error.CorruptObject;
            @memcpy(data[offset..][0..payload.len], payload);
            offset += payload.len;
            if (storage_ids) |list| try list.append(self.alloc, id);
        }
        if (offset != data.len or data[0] != @backingInt(object.Kind.tree)) return Error.CorruptObject;
        return data;
    }

    fn loadGear(io: std.Io, root: std.Io.Dir) cdc.GearTable {
        var buf: [cdc.key_len * 2 + 16]u8 = undefined;
        const raw = root.readFile(io, chunk_key_file, &buf) catch return cdc.legacy_gear;
        const hex = std.mem.trim(u8, raw, " \t\r\n");
        if (hex.len != cdc.key_len * 2) return cdc.legacy_gear;
        var key: cdc.Key = undefined;
        _ = std.fmt.hexToBytes(&key, hex) catch return cdc.legacy_gear;
        return cdc.gearFromKey(key);
    }

    fn gearTable(self: *Store) *const cdc.GearTable {
        if (self.gear == null) self.gear = loadGear(self.io, self.root);
        return &self.gear.?;
    }

    /// Walk up from `dir` to find the nearest repo (like git's discovery).
    pub fn discover(io: std.Io, alloc: std.mem.Allocator, start: std.Io.Dir) !Store {
        var dir = start;
        var owns_dir = false;
        defer if (owns_dir) dir.close(io);
        for (0..64) |depth| {
            if (dir.access(io, dir_name, .{})) |_| return open(io, alloc, dir) else |_| {}
            if (depth == 63 or (owns_dir and depth % 8 == 0 and isFilesystemRoot(io, dir))) break;
            const parent = dir.openDir(io, "..", .{}) catch return Error.NotARepo;
            if (owns_dir) dir.close(io);
            dir = parent;
            owns_dir = true;
        }
        return Error.NotARepo;
    }

    fn isFilesystemRoot(io: std.Io, dir: std.Io.Dir) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.realPath(io, &buf) catch return false;
        const path = buf[0..len];
        return std.fs.path.isAbsolute(path) and std.fs.path.dirname(path) == null;
    }

    pub fn deinit(self: *Store) void {
        if (self.compressor) |compressor| compressor.deinit();
        if (self.decompressor) |decompressor| libdeflate_free_decompressor(decompressor);
        if (self.pack_writer) |*writer| writer.deinit();
        if (self.pack_read_view) |view| view.deinit();
        if (self.pack_reader) |*reader| reader.deinit();
        self.root.close(self.io);
    }

    // --- raw object/chunk storage ---

    fn objectPath(o: Oid, buf: []u8) []const u8 {
        var hex: [Oid.len * 2]u8 = undefined;
        _ = o.toHex(&hex);
        // objects/aa/<rest>
        return std.fmt.bufPrint(buf, "objects/{s}/{s}", .{ hex[0..2], hex[2..] }) catch unreachable;
    }

    pub fn has(self: *Store, o: Oid) bool {
        if (self.hasKnownObject(o)) return true;
        const reader = self.packs();
        if (!(reader.refresh(.changed) catch false)) return false;
        return reader.contains(o) catch false;
    }

    fn hasKnownObject(self: *Store, o: Oid) bool {
        if (self.pack_writer) |*writer| if (writer.contains(o)) return true;
        if (self.pack_read_view) |view| if (view.contains(o)) return true;
        if (self.pack_reader) |*reader| {
            if (reader.contains(o) catch false) return true;
            return self.hasLocalObject(o);
        }
        if (self.hasLocalObject(o)) return true;
        return self.packs().contains(o) catch false;
    }

    fn hasLocalObject(self: *Store, o: Oid) bool {
        var buf: [80]u8 = undefined;
        const p = objectPath(o, &buf);
        self.root.access(self.io, p, .{}) catch return false;
        return true;
    }

    fn packs(self: *Store) *native_pack.Reader {
        if (self.pack_reader == null) self.pack_reader = native_pack.Reader.init(self.alloc, self.io, self.root);
        return &self.pack_reader.?;
    }

    pub fn openCheckoutReader(self: *Store, alloc: std.mem.Allocator) !Store {
        const view = try self.packs().view();
        errdefer view.deinit();
        const root = try self.root.openDir(self.io, ".", .{});
        return .{ .io = self.io, .alloc = alloc, .root = root, .pack_read_view = view };
    }

    pub fn packedIds(self: *Store) ![]Oid {
        var ids: std.ArrayList(Oid) = .empty;
        errdefer ids.deinit(self.alloc);
        const reader = self.packs();
        _ = try reader.refresh(.force);
        try reader.appendIds(&ids);
        return ids.toOwnedSlice(self.alloc);
    }

    pub fn lockObjectPublication(self: *Store) !std.Io.File {
        const lock = try self.root.createFile(self.io, object_publication_lock, .{ .truncate = false, .lock = .exclusive });
        errdefer lock.close(self.io);
        try native_pack.clearSnapshotTemps(self.io, self.root);
        return lock;
    }

    pub fn beginSnapshotWrites(self: *Store) !void {
        if (self.pack_writer != null or self.snapshot_loose_remaining != null) return error.ImportPackInProgress;
        _ = try self.packs().refresh(.force);
        self.snapshot_loose_remaining = snapshot_pack_start;
    }

    pub fn abortSnapshotWrites(self: *Store) void {
        self.abortImportPack();
        self.snapshot_loose_remaining = null;
    }

    pub fn finishSnapshotWrites(self: *Store) !void {
        if (self.pack_writer != null) try self.finishImportPack();
        self.snapshot_loose_remaining = null;
    }

    fn prepareSnapshotWrite(self: *Store) !void {
        if (self.snapshot_loose_remaining == null) return;
        const remaining = &self.snapshot_loose_remaining.?;
        if (self.pack_writer) |*writer| {
            if (writer.objectCount() < snapshot_pack_entries and writer.storedBytes() < snapshot_pack_bytes) return;
            try self.finishImportPack();
        }
        if (remaining.* != 0) {
            remaining.* -= 1;
            return;
        }
        self.pack_writer = try native_pack.Writer.initSnapshot(self.alloc, self.io, self.root);
    }

    pub fn beginImportPack(self: *Store) !void {
        if (self.pack_writer != null) return error.ImportPackInProgress;
        self.pack_writer = try native_pack.Writer.init(self.alloc, self.io, self.root);
    }

    pub fn abortImportPack(self: *Store) void {
        if (self.pack_writer) |*writer| writer.deinit();
        self.pack_writer = null;
    }

    pub fn finishImportPack(self: *Store) !void {
        if (self.pack_writer) |*writer| try writer.finish();
        self.abortImportPack();
        if (self.pack_reader) |*reader| reader.invalidate();
    }

    pub fn compactPacks(self: *Store, retained: anytype, dry_run: bool) !native_pack.Stats {
        if (dry_run) return native_pack.measure(self.alloc, self.io, self.root, retained);
        if (self.pack_reader) |*reader| reader.invalidate();
        return native_pack.compact(self.alloc, self.io, self.root, retained);
    }

    pub fn canWriteImportedDirect(self: *Store) bool {
        if (self.pack_writer == null) return false;
        const objects = self.root.openDir(self.io, "objects", .{ .iterate = true }) catch return false;
        defer objects.close(self.io);
        var object_entries = objects.iterate();
        if ((object_entries.next(self.io) catch return false) != null) return false;

        const packs_dir = self.root.openDir(self.io, native_pack.dir_name, .{ .iterate = true, .follow_symlinks = false }) catch return false;
        defer packs_dir.close(self.io);
        var pack_entries = packs_dir.iterate();
        while (pack_entries.next(self.io) catch return false) |entry| {
            if (native_pack.isPackName(entry.name)) return false;
        }
        return true;
    }

    pub fn writeImportedObject(self: *Store, id: Oid, stored: []const u8, direct: bool) !void {
        if (direct) if (self.pack_writer) |*writer| return writer.put(id, stored);
        if (!self.hasKnownObject(id)) try self.writeObject(id, stored, stored, null);
    }

    /// Store raw content under its BLAKE3 address. Idempotent. Returns the Oid.
    pub fn writeRaw(self: *Store, content: []const u8) !Oid {
        const o = Oid.ofBytes(content);
        try self.writeRawAt(o, content);
        return o;
    }

    pub fn writeRawMatching(self: *Store, expected: Oid, content: []const u8) !void {
        if (!Oid.ofBytes(content).eql(expected)) return Error.ObjectIdMismatch;
        try self.writeRawAt(expected, content);
    }

    fn writeRawAt(self: *Store, o: Oid, content: []const u8) !void {
        if (!self.hasKnownObject(o)) try self.writeObject(o, content, null, null);
    }

    const ObjectShard = struct {
        prefix: u8,
        dir: std.Io.Dir,
    };

    fn writeObject(self: *Store, o: Oid, content: []const u8, encoded: ?[]const u8, cached: ?*?ObjectShard) !void {
        try self.prepareSnapshotWrite();
        if (self.pack_writer) |*writer| {
            const encoded_owned = if (encoded == null) try self.packForDisk(content) else null;
            defer if (encoded_owned) |bytes| self.alloc.free(bytes);
            return writer.put(o, encoded orelse encoded_owned orelse content);
        }
        var buf: [80]u8 = undefined;
        var shardbuf: [32]u8 = undefined;
        var hex: [Oid.len * 2]u8 = undefined;
        _ = o.toHex(&hex);
        const shard = std.fmt.bufPrint(&shardbuf, "objects/{s}", .{hex[0..2]}) catch unreachable;
        const dir = if (cached) |slot| blk: {
            if (slot.*) |current| {
                if (current.prefix == o.bytes[0]) break :blk current.dir;
                current.dir.close(self.io);
                slot.* = null;
            }
            try self.root.createDirPath(self.io, shard);
            const opened = try self.root.openDir(self.io, shard, .{
                .iterate = self.durability == .strict,
                .follow_symlinks = false,
            });
            slot.* = .{ .prefix = o.bytes[0], .dir = opened };
            break :blk opened;
        } else blk: {
            try self.root.createDirPath(self.io, shard);
            break :blk self.root;
        };

        var namebuf: [64]u8 = undefined;
        const name = try tempName(self.io, &namebuf);
        var tbuf: [96]u8 = undefined;
        const tp = if (cached != null) name else std.fmt.bufPrint(&tbuf, "objects/{s}/{s}", .{ hex[0..2], name }) catch unreachable;

        errdefer dir.deleteFile(self.io, tp) catch {};
        const packed_bytes = if (encoded == null) try self.packForDisk(content) else null;
        defer if (packed_bytes) |b| self.alloc.free(b);
        // Stage beside the destination, then rename: a reader in another
        // process sees the object whole or not at all, never truncated.
        // An object is written far more often than a name is published, and an
        // object nothing names yet is not worth a device-cache flush of its
        // own: the `full` barrier taken when a ref or a log record finally
        // names it covers every object written before it.
        try self.writeStaged(dir, tp, encoded orelse packed_bytes orelse content, .ordered);
        const p = if (cached != null) hex[2..] else objectPath(o, &buf);
        try dir.rename(tp, dir, p, self.io);
        if (cached == null) {
            try self.syncDir(shard, .ordered);
        } else if (self.durability == .strict) {
            try self.syncDirHandle(dir, .ordered);
        }
    }

    pub fn copyRawLocal(self: *Store, from: *Store, o: Oid) !?usize {
        return self.copyRawLocalCached(from, o, null);
    }

    pub fn copyRawLocals(self: *Store, from: *Store, ids: []const Oid) !struct { objects: usize, bytes: u64 } {
        var objects: usize = 0;
        var bytes: u64 = 0;
        var shard: ?ObjectShard = null;
        defer if (shard) |cached| cached.dir.close(self.io);
        for (ids) |o| {
            const len = try self.copyRawLocalCached(from, o, &shard) orelse continue;
            bytes += len;
            objects += 1;
        }
        return .{ .objects = objects, .bytes = bytes };
    }

    fn copyRawLocalCached(self: *Store, from: *Store, o: Oid, cached: ?*?ObjectShard) !?usize {
        if (self.has(o)) return null;
        const raw = from.readStoredObject(o) catch |err| switch (err) {
            Error.ObjectNotFound => return null,
            else => return err,
        };
        defer from.alloc.free(raw);
        const unpacked = from.unpackObject(raw, null, {}) catch return null;
        defer if (unpacked) |data| from.alloc.free(data);
        const content = unpacked orelse raw;
        const actual = Oid.ofBytes(content);
        const packed_tree = isPackedTree(raw);
        const reuse_encoded = !packed_tree and unpacked != null and raw.len < content.len and self.compressesObjects();
        if (actual.eql(o) or !self.has(actual)) {
            if (packed_tree and self.compressesObjects()) {
                try self.writeTreeBlocks(actual, content, cached);
            } else {
                try self.writeObject(actual, content, if (reuse_encoded) raw else null, cached);
            }
        }
        return content.len;
    }

    const LocatedObject = struct { bytes: []u8, from_pack: bool = true };

    fn readLocatedObject(self: *Store, o: Oid) !LocatedObject {
        if (self.pack_writer) |*writer| if (try writer.lookup(o)) |bytes| return .{ .bytes = bytes };
        if (self.pack_read_view) |view| {
            if (try view.lookup(self.alloc, o)) |bytes| return .{ .bytes = bytes };
            if (self.pack_reader) |*reader| if (try reader.lookup(o)) |bytes| return .{ .bytes = bytes };
        } else {
            if (try self.packs().lookup(o)) |bytes| return .{ .bytes = bytes };
        }
        const loose = self.readLooseObject(o) catch {
            const reader = self.packs();
            _ = try reader.refresh(.force);
            if (try reader.lookup(o)) |bytes| return .{ .bytes = bytes };
            return Error.ObjectNotFound;
        };
        return .{ .bytes = loose, .from_pack = false };
    }

    fn readStoredObject(self: *Store, o: Oid) ![]u8 {
        return (try self.readLocatedObject(o)).bytes;
    }

    fn readLooseObject(self: *Store, o: Oid) ![]u8 {
        var buf: [80]u8 = undefined;
        const p = objectPath(o, &buf);
        return self.root.readFileAlloc(self.io, p, self.alloc, .unlimited) catch Error.ObjectNotFound;
    }

    pub fn readRawLocal(self: *Store, o: Oid) ![]u8 {
        return self.readLocalObject(o, null, false);
    }

    pub fn readRawLocalWithStorage(self: *Store, o: Oid, storage_ids: *std.ArrayList(Oid)) ![]u8 {
        return self.readLocalObject(o, storage_ids, false);
    }

    pub fn readVerifiedRawLocal(self: *Store, o: Oid) ![]u8 {
        return self.readLocalObject(o, null, true);
    }

    fn readLocalObject(self: *Store, o: Oid, storage_ids: ?*std.ArrayList(Oid), verify_loose: bool) ![]u8 {
        const located = try self.readLocatedObject(o);
        const raw = located.bytes;
        errdefer self.alloc.free(raw);
        const prior_count = if (storage_ids) |list| list.items.len else 0;
        if (try self.unpackObject(raw, storage_ids, {})) |unpacked| {
            if ((verify_loose or located.from_pack or isPackedTree(raw)) and !Oid.ofBytes(unpacked).eql(o)) {
                self.alloc.free(unpacked);
                if (storage_ids) |list| list.shrinkRetainingCapacity(prior_count);
                return Error.CorruptObject;
            }
            self.alloc.free(raw);
            return unpacked;
        }
        if ((verify_loose or located.from_pack) and !Oid.ofBytes(raw).eql(o)) return Error.CorruptObject;
        return raw;
    }

    pub fn importStoredRaw(self: *Store, stored: []const u8) !usize {
        const unpacked = try self.unpackObject(stored, null, {});
        defer if (unpacked) |raw| self.alloc.free(raw);
        const content = unpacked orelse stored;
        _ = try self.writeRaw(content);
        return content.len;
    }

    pub fn decodeStoredRaw(self: *Store, stored: []const u8) ![]u8 {
        return (try self.unpackObject(stored, null, {})) orelse self.alloc.dupe(u8, stored);
    }

    pub fn decodeStoredRawWith(self: *Store, stored: []const u8, source: anytype) ![]u8 {
        return (try self.unpackObject(stored, null, source)) orelse self.alloc.dupe(u8, stored);
    }

    /// Read raw content by Oid. Caller frees. Errors `ObjectNotFound`.
    pub fn readRaw(self: *Store, o: Oid) ![]u8 {
        return self.readRawLocal(o) catch |e| switch (e) {
            Error.ObjectNotFound => {
                if (!self.thin) return e;
                try lazy.fetchIds(self, &.{o}, null, null);
                return self.readRawLocal(o);
            },
            else => return e,
        };
    }

    pub fn sizeOnDisk(self: *Store, o: Oid) ?u64 {
        var buf: [80]u8 = undefined;
        const p = objectPath(o, &buf);
        const st = self.root.statFile(self.io, p, .{}) catch return self.packs().size(o) catch null;
        return st.size;
    }

    pub fn deleteRaw(self: *Store, o: Oid) !void {
        var buf: [80]u8 = undefined;
        const p = objectPath(o, &buf);
        self.root.deleteFile(self.io, p) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
    }

    // --- typed helpers ---

    /// Chunk `data` with FastCDC, store each chunk, and store a Blob manifest.
    /// Returns the Blob Oid. Unchanged regions of a re-stored file dedup for free.
    pub fn writeFileContent(self: *Store, data: []const u8) !Oid {
        return self.fileContentOid(data, true);
    }

    pub fn gitChunkGear(self: *Store) *const cdc.GearTable {
        return self.gearTable();
    }

    pub fn hashFileContent(self: *Store, data: []const u8) !Oid {
        return self.fileContentOid(data, false);
    }

    pub fn fileContentFromPath(self: *Store, dir: std.Io.Dir, path: []const u8, size_hint: u64, comptime persist: bool) !Oid {
        const cfg: cdc.Config = .{};
        const buffer_size = 2 * cfg.max_size;
        if (size_hint <= buffer_size) {
            const bytes = try dir.readFileAlloc(self.io, path, self.alloc, .unlimited);
            defer self.alloc.free(bytes);
            return self.fileContentOid(bytes, persist);
        }

        const file = try dir.openFile(self.io, path, .{ .allow_directory = false });
        defer file.close(self.io);
        const buffer = try self.alloc.alloc(u8, buffer_size);
        defer self.alloc.free(buffer);
        var reader = file.reader(self.io, buffer);
        var chunks: std.ArrayList(Oid) = .empty;
        defer chunks.deinit(self.alloc);
        var total: usize = 0;
        const gear = self.gearTable();

        while (true) {
            const eof = reached_end: {
                reader.interface.fill(cfg.max_size) catch |err| switch (err) {
                    error.EndOfStream => break :reached_end true,
                    error.ReadFailed => return reader.err orelse err,
                };
                break :reached_end false;
            };
            const bytes = reader.interface.buffered();
            var chunker = cdc.Chunker.initWith(bytes, cfg, gear);
            while (eof or bytes.len - chunker.pos >= cfg.max_size) {
                const chunk = chunker.next() orelse break;
                const data = bytes[chunk.offset..][0..chunk.len];
                const id = if (persist) try self.writeRaw(data) else Oid.ofBytes(data);
                try chunks.append(self.alloc, id);
            }
            total += chunker.pos;
            if (eof) break;
            reader.interface.toss(chunker.pos);
        }
        return self.manifestOid(total, chunks.items, persist);
    }

    fn fileContentOid(self: *Store, data: []const u8, comptime persist: bool) !Oid {
        const cfg: cdc.Config = .{};
        if (data.len <= cfg.min_size) {
            var chunk: [1]Oid = undefined;
            if (data.len != 0) chunk[0] = if (persist) try self.writeRaw(data) else Oid.ofBytes(data);
            const blob: object.Blob = .{ .total_size = data.len, .chunks = chunk[0..@intFromBool(data.len != 0)] };
            var buffer: [object.Blob.single_chunk_encoded_len]u8 = undefined;
            const encoded = blob.encodeInto(&buffer);
            return if (persist) self.writeRaw(encoded) else Oid.ofBytes(encoded);
        }

        var chunk_oids: std.ArrayList(Oid) = .empty;
        defer chunk_oids.deinit(self.alloc);
        var chunker = cdc.Chunker.initWith(data, cfg, self.gearTable());
        while (chunker.next()) |ch| {
            const bytes = data[ch.offset..][0..ch.len];
            const co = if (persist) try self.writeRaw(bytes) else Oid.ofBytes(bytes);
            try chunk_oids.append(self.alloc, co);
        }
        return self.manifestOid(data.len, chunk_oids.items, persist);
    }

    fn manifestOid(self: *Store, size: usize, chunks: []const Oid, comptime persist: bool) !Oid {
        const blob = object.Blob{ .total_size = size, .chunks = chunks };
        const enc = try blob.encode(self.alloc);
        defer self.alloc.free(enc);
        return if (persist) self.writeRaw(enc) else Oid.ofBytes(enc);
    }

    /// Reassemble a file's bytes from its Blob Oid. Caller frees.
    pub fn readFileContent(self: *Store, blob_oid: Oid) ![]u8 {
        const enc = try self.readRaw(blob_oid);
        defer self.alloc.free(enc);
        const blob = try object.Blob.decode(self.alloc, enc);
        defer self.alloc.free(blob.chunks);
        if (self.thin) try lazy.ensureChunks(self, blob.chunks, null);
        if (blob.chunks.len == 1) return self.readRaw(blob.chunks[0]);
        const size = std.math.cast(usize, blob.total_size) orelse return Error.CorruptObject;
        const out = try self.alloc.alloc(u8, size);
        errdefer self.alloc.free(out);
        var offset: usize = 0;
        for (blob.chunks) |co| {
            const chunk = try self.readRaw(co);
            defer self.alloc.free(chunk);
            if (chunk.len > out.len - offset) return Error.CorruptObject;
            @memcpy(out[offset..][0..chunk.len], chunk);
            offset += chunk.len;
        }
        if (offset != out.len) return Error.CorruptObject;
        return out;
    }

    pub fn writeTree(self: *Store, tree: object.Tree) !Oid {
        const enc = try tree.encode(self.alloc);
        defer self.alloc.free(enc);
        return self.writeImportedTreeBytes(enc);
    }

    pub fn writeImportedTree(self: *Store, tree: object.Tree) !Oid {
        return self.writeTree(tree);
    }

    pub fn writeImportedTreeBytes(self: *Store, enc: []const u8) !Oid {
        if (enc.len < tree_block_threshold or !self.compressesObjects()) return self.writeRaw(enc);
        const id = Oid.ofBytes(enc);
        if (!self.hasKnownObject(id)) try self.writeTreeBlocks(id, enc, null);
        return id;
    }

    fn writeTreeBlocks(self: *Store, id: Oid, enc: []const u8, cached: ?*?ObjectShard) !void {
        var manifest: std.ArrayList(u8) = .empty;
        defer manifest.deinit(self.alloc);
        try manifest.appendSlice(self.alloc, packed_magic);
        try manifest.append(self.alloc, tree_blocks_method);
        var len_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_bytes, enc.len, .little);
        try manifest.appendSlice(self.alloc, &len_bytes);

        var block: [tree_block_tag.len + tree_block_config.max_size]u8 = undefined;
        @memcpy(block[0..tree_block_tag.len], tree_block_tag);
        var chunks = cdc.Chunker.init(enc, tree_block_config);
        while (chunks.next()) |chunk| {
            const part = block[0 .. tree_block_tag.len + chunk.len];
            @memcpy(part[tree_block_tag.len..], enc[chunk.offset..][0..chunk.len]);
            const block_id = try self.writeRaw(part);
            try manifest.appendSlice(self.alloc, &block_id.bytes);
        }
        try self.writeObject(id, enc, manifest.items, cached);
    }

    pub fn writeDirectory(self: *Store, entries: []const object.Directory.Entry) !Oid {
        const encoded = try object.Directory.encode(self.alloc, entries);
        defer self.alloc.free(encoded);
        return self.writeRaw(encoded);
    }

    pub fn readTree(self: *Store, o: Oid) !object.Tree {
        const enc = try self.readRaw(o);
        defer self.alloc.free(enc);
        return self.decodeTree(o, enc);
    }

    pub fn decodeTree(self: *Store, o: Oid, enc: []const u8) !object.Tree {
        if (object.Directory.isEncoding(enc)) {
            if (!Oid.ofBytes(enc).eql(o)) return Error.CorruptObject;
            return object.Directory.flatten(self.alloc, enc, DirectoryLoader{ .store = self });
        }
        return object.Tree.decode(self.alloc, enc);
    }

    const DirectoryLoader = struct {
        store: *Store,

        pub fn readDirectory(self: DirectoryLoader, id: Oid) ![]u8 {
            return self.store.readRaw(id);
        }
    };

    pub fn writeChange(self: *Store, change: object.Change) !Oid {
        const enc = try change.encode(self.alloc);
        defer self.alloc.free(enc);
        return self.writeRaw(enc);
    }

    pub fn readChange(self: *Store, o: Oid) !object.Change {
        const enc = try self.readRaw(o);
        defer self.alloc.free(enc);
        return object.Change.decode(self.alloc, enc);
    }

    // --- refs & HEAD ---

    pub fn writeFileAtomic(self: *Store, sub_path: []const u8, data: []const u8) !void {
        var namebuf: [64]u8 = undefined;
        const tp = try tempName(self.io, &namebuf);
        errdefer self.root.deleteFile(self.io, tp) catch {};
        try self.writeStaged(self.root, tp, data, .full);
        try self.root.rename(tp, self.root, sub_path, self.io);
        // A ref naming objects that did not survive the crash is the one loss
        // nothing can repair, so publishing a name is where the full barrier is
        // spent: it lands the objects and the name that reaches them together.
        try self.syncDir(std.fs.path.dirname(sub_path) orelse ".", .full);
    }

    /// Read the branch name HEAD points at. Caller frees. Errors InvalidRef if
    /// HEAD is detached (not supported yet) or malformed.
    pub fn headBranch(self: *Store) ![]u8 {
        const data = self.root.readFileAlloc(self.io, "HEAD", self.alloc, .unlimited) catch
            return Error.RefNotFound;
        defer self.alloc.free(data);
        return self.alloc.dupe(u8, try parseHeadBranch(data));
    }

    pub fn parseHeadBranch(data: []const u8) ![]const u8 {
        const trimmed = std.mem.trimEnd(u8, data, "\n");
        const prefix = "ref: refs/heads/";
        if (!std.mem.startsWith(u8, trimmed, prefix)) return Error.InvalidRef;
        return trimmed[prefix.len..];
    }

    pub fn setHeadBranch(self: *Store, name: []const u8) !void {
        var buf: [256]u8 = undefined;
        const data = try std.fmt.bufPrint(&buf, "ref: refs/heads/{s}\n", .{name});
        try self.writeFileAtomic("HEAD", data);
    }

    /// Resolve a branch to its change Oid. Errors RefNotFound if unborn.
    pub fn readRef(self: *Store, name: []const u8) !Oid {
        var buf: [256]u8 = undefined;
        const p = try std.fmt.bufPrint(&buf, "refs/heads/{s}", .{name});
        const data = self.root.readFileAlloc(self.io, p, self.alloc, .unlimited) catch
            return Error.RefNotFound;
        defer self.alloc.free(data);
        return parseRef(data);
    }

    pub fn parseRef(data: []const u8) !Oid {
        const trimmed = std.mem.trimEnd(u8, data, "\n \t");
        return Oid.fromHex(trimmed) catch Error.InvalidRef;
    }

    pub fn updateRef(self: *Store, name: []const u8, o: Oid) !void {
        var pbuf: [256]u8 = undefined;
        const p = try std.fmt.bufPrint(&pbuf, "refs/heads/{s}", .{name});
        var hex: [Oid.len * 2 + 1]u8 = undefined;
        _ = o.toHex(hex[0 .. Oid.len * 2]);
        hex[Oid.len * 2] = '\n';
        try self.writeFileAtomic(p, &hex);
    }

    /// True if the branch exists (has a commit).
    pub fn refExists(self: *Store, name: []const u8) bool {
        var buf: [256]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "refs/heads/{s}", .{name}) catch return false;
        const stat = self.root.statFile(self.io, p, .{}) catch return false;
        return stat.kind == .file;
    }
};

// --- tests ---

const testing = std.testing;

fn tmpStore(io: std.Io, alloc: std.mem.Allocator, td: *std.Io.Dir) !Store {
    return Store.init(io, alloc, td.*);
}

test "native pack readers see newly published refs and keep existing checkout views" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = try tmpStore(io, alloc, &tmp.dir);
    defer writer.deinit();
    var reader = try Store.open(io, alloc, tmp.dir);
    defer reader.deinit();
    var observer = try Store.open(io, alloc, tmp.dir);
    defer observer.deinit();

    const first = Oid.ofBytes("initial packed object");
    try testing.expect(!reader.has(first));
    try testing.expect(!observer.has(first));
    try writer.beginImportPack();
    try testing.expectEqual(first, try writer.writeRaw("initial packed object"));
    try testing.expect(!reader.has(first));
    try writer.finishImportPack();
    try writer.updateRef("main", first);
    try testing.expect(reader.has(try reader.readRef("main")));
    const initial = try observer.readRaw(try observer.readRef("main"));
    defer alloc.free(initial);
    try testing.expectEqualStrings("initial packed object", initial);

    var view = try reader.openCheckoutReader(alloc);
    defer view.deinit();
    try writer.beginImportPack();
    const second = try writer.writeRaw("next packed object");
    try writer.finishImportPack();
    try writer.updateRef("main", second);
    const next = try reader.readRaw(try reader.readRef("main"));
    defer alloc.free(next);
    try testing.expectEqualStrings("next packed object", next);
    reader.packs().invalidate();
    const first_from_view = try view.readRaw(first);
    defer alloc.free(first_from_view);
    try testing.expectEqualStrings("initial packed object", first_from_view);
    const second_from_view = try view.readRaw(second);
    defer alloc.free(second_from_view);
    try testing.expectEqualStrings("next packed object", second_from_view);
}

test "native pack snapshot rotation keeps each packed object once" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try tmpStore(io, alloc, &tmp.dir);
    defer store.deinit();
    try store.root.createDir(io, "packs", .default_dir);
    const abandoned = "packs/snp-" ++ repeat("1", 32).*;
    const other_writer = "packs/tmp-" ++ repeat("2", 32).*;
    try store.root.writeFile(io, .{ .sub_path = abandoned, .data = "partial snapshot" });
    try store.root.writeFile(io, .{ .sub_path = other_writer, .data = "unrelated writer" });
    const lock = try store.lockObjectPublication();
    defer lock.close(io);
    try testing.expectError(error.FileNotFound, store.root.access(io, abandoned, .{}));
    try store.root.access(io, other_writer, .{});
    try store.beginSnapshotWrites();
    errdefer store.abortSnapshotWrites();

    var bytes: [8]u8 = undefined;
    for (0..snapshot_pack_start + snapshot_pack_entries + 1) |i| {
        std.mem.writeInt(u64, &bytes, i, .little);
        _ = try store.writeRaw(&bytes);
    }
    std.mem.writeInt(u64, &bytes, snapshot_pack_start, .little);
    const first_packed = try store.writeRaw(&bytes);
    try store.finishSnapshotWrites();

    const packed_ids = try store.packedIds();
    defer alloc.free(packed_ids);
    try testing.expectEqual(snapshot_pack_entries + 1, packed_ids.len);
    var count: usize = 0;
    for (packed_ids) |id| {
        if (id.eql(first_packed)) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "discover keeps the nearest repo and closes the directories it opens" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var outer = try tmpStore(io, alloc, &tmp.dir);
    defer outer.deinit();

    var inner_dir = try tmp.dir.createDirPathOpen(io, "inner", .{});
    defer inner_dir.close(io);
    var inner = try Store.init(io, alloc, inner_dir);
    defer inner.deinit();
    try inner.setHeadBranch("nearest");

    var nested = try inner_dir.createDirPathOpen(io, "sub/deep", .{});
    defer nested.close(io);
    const first = try inner_dir.openFile(io, ".sdt/HEAD", .{});
    const reusable = first.handle;
    first.close(io);

    for (0..8) |_| {
        var found = try Store.discover(io, alloc, nested);
        defer found.deinit();
        const branch = try found.headBranch();
        defer alloc.free(branch);
        try testing.expectEqualStrings("nearest", branch);
    }

    try nested.access(io, ".", .{});
    const next = try inner_dir.openFile(io, ".sdt/HEAD", .{});
    defer next.close(io);
    if (builtin.os.tag == .macos or builtin.os.tag == .linux) try testing.expectEqual(reusable, next.handle);
}

test "strict durability syncs the directory that publishes an object" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    store.durability = .strict;

    try store.syncDir("objects", .ordered);
}

test "raw write is content-addressed and idempotent" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const a = try store.writeRaw("hello");
    const b = try store.writeRaw("hello");
    try testing.expect(a.eql(b));
    try testing.expect(store.has(a));
    try store.writeRawMatching(a, "hello");
    try testing.expectError(Store.Error.ObjectIdMismatch, store.writeRawMatching(a, "wrong"));
    try testing.expect(!store.has(Oid.ofBytes("wrong")));

    const got = try store.readRaw(a);
    defer alloc.free(got);
    try testing.expectEqualStrings("hello", got);
}

test "small and empty content hash without allocating and keep their manifest ids" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();
    var hash_store = store;
    hash_store.alloc = testing.failing_allocator;
    const boundary = try alloc.alloc(u8, (cdc.Config{}).min_size);
    defer alloc.free(boundary);
    @memset(boundary, 'a');

    for ([_][]const u8{ "", "abc", boundary }) |data| {
        const chunk = Oid.ofBytes(data);
        const blob: object.Blob = .{ .total_size = data.len, .chunks = if (data.len == 0) &.{} else &.{chunk} };
        const expected = try blob.encode(alloc);
        defer alloc.free(expected);
        const mark = try hash_store.hashFileContent(data);
        try testing.expect(mark.eql(Oid.ofBytes(expected)));
        try testing.expect(mark.eql(try store.writeFileContent(data)));
        const back = try store.readFileContent(mark);
        defer alloc.free(back);
        try testing.expectEqualSlices(u8, data, back);
    }
}

test "streamed file content preserves chunk manifests across refills" {
    const io = testing.io;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const data = try alloc.alloc(u8, 9 * 1024 * 1024 + 17);
    defer alloc.free(data);
    var random = std.Random.DefaultPrng.init(52);
    const stride = 1024 * 1024;
    random.random().bytes(data[0..stride]);
    for (1..9) |i| @memcpy(data[i * stride ..][0..stride], data[0..stride]);
    @memset(data[9 * stride ..], 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "asset", .data = data });

    const expected = try store.hashFileContent(data);
    try testing.expect(expected.eql(try store.fileContentFromPath(tmp.dir, "asset", data.len, false)));
    try testing.expect(!store.has(expected));
    try testing.expect(expected.eql(try store.fileContentFromPath(tmp.dir, "asset", data.len, true)));
    const restored = try store.readFileContent(expected);
    defer alloc.free(restored);
    try testing.expectEqualSlices(u8, data, restored);
}

test "file content chunk roundtrip + dedup" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const data = try alloc.alloc(u8, 3 * 1024 * 1024);
    defer alloc.free(data);
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().bytes(data);

    const blob = try store.writeFileContent(data);
    const back = try store.readFileContent(blob);
    defer alloc.free(back);
    try testing.expectEqualSlices(u8, data, back);

    // Re-store with one byte changed: most chunks already exist (dedup).
    const edited = try alloc.dupe(u8, data);
    defer alloc.free(edited);
    edited[data.len / 2] ^= 0xff;
    const blob2 = try store.writeFileContent(edited);
    try testing.expect(!blob2.eql(blob));
}

fn legacyStore(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !Store {
    var s = try Store.init(io, alloc, dir);
    s.deinit();
    try dir.deleteFile(io, dir_name ++ "/" ++ chunk_key_file);
    return Store.open(io, alloc, dir);
}

fn pinnedContent(alloc: std.mem.Allocator, n: usize) ![]u8 {
    const data = try alloc.alloc(u8, n);
    var h = oid.Blake3.init(.{});
    h.update("superdetermine store keyed chunking");
    h.final(data);
    return data;
}

test "a new repo gets a chunk key; a repo without one keeps legacy boundaries" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp_keyed = std.testing.tmpDir(.{});
    defer tmp_keyed.cleanup();
    var tmp_legacy = std.testing.tmpDir(.{});
    defer tmp_legacy.cleanup();

    var keyed = try Store.init(io, alloc, tmp_keyed.dir);
    defer keyed.deinit();
    var legacy = try legacyStore(io, alloc, tmp_legacy.dir);
    defer legacy.deinit();

    try testing.expect(!std.mem.eql(u64, &keyed.gear.?, &cdc.legacy_gear));
    try testing.expectEqualSlices(u64, &cdc.legacy_gear, &legacy.gear.?);

    const data = try pinnedContent(alloc, 4 * 1024 * 1024);
    defer alloc.free(data);

    const keyed_blob = try keyed.writeFileContent(data);
    const legacy_blob = try legacy.writeFileContent(data);
    try testing.expect(!keyed_blob.eql(legacy_blob));

    const back = try keyed.readFileContent(keyed_blob);
    defer alloc.free(back);
    try testing.expectEqualSlices(u8, data, back);

    var reopened = try Store.open(io, alloc, tmp_keyed.dir);
    defer reopened.deinit();
    try testing.expectEqualSlices(u64, &keyed.gear.?, &reopened.gear.?);
    const again = try reopened.writeFileContent(data);
    try testing.expect(again.eql(keyed_blob));
}

test "objects transfer correctly between repos with different chunk keys" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();

    var src = try Store.init(io, alloc, tmp_a.dir);
    defer src.deinit();
    var dst = try Store.init(io, alloc, tmp_b.dir);
    defer dst.deinit();
    try testing.expect(!std.mem.eql(u64, &src.gear.?, &dst.gear.?));

    const data = try pinnedContent(alloc, 5 * 1024 * 1024);
    defer alloc.free(data);
    const blob_oid = try src.writeFileContent(data);

    const raw = try src.readRaw(blob_oid);
    defer alloc.free(raw);
    _ = try dst.writeRaw(raw);
    const blob = try object.Blob.decode(alloc, raw);
    defer alloc.free(blob.chunks);
    for (blob.chunks) |c| {
        const chunk = try src.readRaw(c);
        defer alloc.free(chunk);
        _ = try dst.writeRaw(chunk);
    }

    const back = try dst.readFileContent(blob_oid);
    defer alloc.free(back);
    try testing.expectEqualSlices(u8, data, back);

    const rechunked = try dst.writeFileContent(data);
    try testing.expect(!rechunked.eql(blob_oid));
}

fn shardEntryCount(io: std.Io, root: std.Io.Dir, shard: []const u8, prefix: ?[]const u8) !usize {
    var dir = try root.openDir(io, shard, .{ .iterate = true });
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (prefix) |pre| {
            if (!std.mem.startsWith(u8, entry.name, pre)) continue;
        }
        n += 1;
    }
    return n;
}

test "a large object lands whole and leaves no temp behind" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const data = try alloc.alloc(u8, 6 * 1024 * 1024 + 12345);
    defer alloc.free(data);
    var prng = std.Random.DefaultPrng.init(99);
    prng.random().bytes(data);

    const o = try store.writeRaw(data);
    try testing.expect(store.has(o));

    const got = try store.readRaw(o);
    defer alloc.free(got);
    try testing.expectEqualSlices(u8, data, got);
    try testing.expect(Oid.ofBytes(got).eql(o));

    var hex: [Oid.len * 2]u8 = undefined;
    _ = o.toHex(&hex);
    var sbuf: [32]u8 = undefined;
    const shard = try std.fmt.bufPrint(&sbuf, "objects/{s}", .{hex[0..2]});
    try testing.expectEqual(@as(usize, 0), try shardEntryCount(io, store.root, shard, tmp_prefix));
    try testing.expectEqual(@as(usize, 1), try shardEntryCount(io, store.root, shard, null));
}

test "a temp name is never mistaken for an object and never collides" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        seen.deinit(alloc);
    }

    var i: usize = 0;
    while (i < 512) : (i += 1) {
        var buf: [64]u8 = undefined;
        const name = try tempName(io, &buf);
        try testing.expect(std.mem.startsWith(u8, name, tmp_prefix));
        try testing.expect(name.len != Oid.len * 2 - 2);
        try testing.expect(std.mem.indexOfNone(u8, name, "0123456789abcdef") != null);
        const owned = try alloc.dupe(u8, name);
        errdefer alloc.free(owned);
        const gop = try seen.getOrPut(alloc, owned);
        try testing.expect(!gop.found_existing);
    }
}

test "writing an existing object skips the temp+rename fast path" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const o = try store.writeRaw("the same content");
    const before = tmp_seq.load(.monotonic);
    const again = try store.writeRaw("the same content");
    try testing.expect(again.eql(o));
    try testing.expectEqual(before, tmp_seq.load(.monotonic));
}

test "a rename onto an unwritable destination leaves no litter" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    try testing.expectError(error.FileNotFound, store.writeFileAtomic("refs/heads/no/such/dir", "x\n"));
    try testing.expectEqual(@as(usize, 0), try shardEntryCount(io, store.root, ".", tmp_prefix));
}

test "refs and HEAD" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const branch = try store.headBranch();
    defer alloc.free(branch);
    try testing.expectEqualStrings("main", branch);

    try testing.expect(!store.refExists("main"));
    const o = Oid.ofBytes("a change");
    try store.updateRef("main", o);
    try testing.expect(store.refExists("main"));
    const got = try store.readRef("main");
    try testing.expect(got.eql(o));
}

test "an object round-trips under both durability modes" {
    const io = std.testing.io;
    const alloc = testing.allocator;

    for ([_]Durability{ .strict, .fast }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        var store = try Store.init(io, alloc, tmp.dir);
        defer store.deinit();
        store.durability = mode;

        const small = try store.writeRaw("a short object");
        const data = try alloc.alloc(u8, 1024 * 1024 + 7);
        defer alloc.free(data);
        var prng = std.Random.DefaultPrng.init(7);
        prng.random().bytes(data);
        const big = try store.writeRaw(data);

        const got_small = try store.readRaw(small);
        defer alloc.free(got_small);
        try testing.expectEqualStrings("a short object", got_small);

        const got_big = try store.readRaw(big);
        defer alloc.free(got_big);
        try testing.expectEqualSlices(u8, data, got_big);
        try testing.expect(Oid.ofBytes(got_big).eql(big));

        var hex: [Oid.len * 2]u8 = undefined;
        _ = big.toHex(&hex);
        var sbuf: [32]u8 = undefined;
        const shard = try std.fmt.bufPrint(&sbuf, "objects/{s}", .{hex[0..2]});
        try testing.expectEqual(@as(usize, 0), try shardEntryCount(io, store.root, shard, tmp_prefix));

        const o = Oid.ofBytes("a change");
        try store.updateRef("main", o);
        try testing.expect((try store.readRef("main")).eql(o));
    }
}

test "durability is read from config and defaults to strict" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    try testing.expectEqual(Durability.strict, store.durability);

    try config.set(&store, "store.durability", "fast");
    store.deinit();

    var fast = try Store.open(io, alloc, tmp.dir);
    try testing.expectEqual(Durability.fast, fast.durability);
    try config.set(&fast, "store.durability", "strict");
    fast.deinit();

    var strict = try Store.open(io, alloc, tmp.dir);
    try testing.expectEqual(Durability.strict, strict.durability);
    // A value this version does not know is not a reason to stop being durable.
    try config.set(&strict, "store.durability", "whenever");
    strict.deinit();

    var unknown = try Store.open(io, alloc, tmp.dir);
    defer unknown.deinit();
    try testing.expectEqual(Durability.strict, unknown.durability);
}

test "compressible objects land packed and read back verbatim" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = try Store.init(io, alloc, tmp.dir);
    defer store.deinit();

    const big = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(big);
    const phrase = "superdetermine records what worked\n";
    for (big, 0..) |*b, i| b.* = phrase[i % phrase.len];

    const o = try store.writeRaw(big);
    try testing.expect(o.eql(Oid.ofBytes(big)));
    var buf: [80]u8 = undefined;
    const on_disk = try store.root.readFileAlloc(io, Store.objectPath(o, &buf), alloc, .unlimited);
    defer alloc.free(on_disk);
    try testing.expect(on_disk.len < big.len / 4);
    try testing.expect(std.mem.startsWith(u8, on_disk, packed_magic));
    const back = try store.readRaw(o);
    defer alloc.free(back);
    try testing.expectEqualSlices(u8, big, back);

    const tricky = packed_magic ++ "not a packed object";
    const t = try store.writeRaw(tricky);
    const tricky_disk = try store.root.readFileAlloc(io, Store.objectPath(t, &buf), alloc, .unlimited);
    defer alloc.free(tricky_disk);
    try testing.expectEqual(packed_header_len + tricky.len, tricky_disk.len);
    const tricky_back = try store.readRaw(t);
    defer alloc.free(tricky_back);
    try testing.expectEqualStrings(tricky, tricky_back);

    const small = "tiny";
    const s = try store.writeRaw(small);
    const small_disk = try store.root.readFileAlloc(io, Store.objectPath(s, &buf), alloc, .unlimited);
    defer alloc.free(small_disk);
    try testing.expectEqualStrings(small, small_disk);

    try config.set(&store, "store.compress", "off");
    var plain = try Store.open(io, alloc, tmp.dir);
    defer plain.deinit();
    const other = try alloc.dupe(u8, big);
    defer alloc.free(other);
    other[0] = 'X';
    const p = try plain.writeRaw(other);
    const plain_disk = try plain.root.readFileAlloc(io, Store.objectPath(p, &buf), alloc, .unlimited);
    defer alloc.free(plain_disk);
    try testing.expectEqualSlices(u8, other, plain_disk);
}

test "local object copy keeps packed bytes and honors disabled compression" {
    const io = std.testing.io;
    const alloc = testing.allocator;
    var src_dir = std.testing.tmpDir(.{});
    defer src_dir.cleanup();
    var dst_dir = std.testing.tmpDir(.{});
    defer dst_dir.cleanup();

    var from = try Store.init(io, alloc, src_dir.dir);
    defer from.deinit();
    var to = try Store.init(io, alloc, dst_dir.dir);
    defer to.deinit();

    const data = repeat("clone fixture\n", 512);
    const packed_oid = try from.writeRaw(data);
    const encoded = try from.readStoredObject(packed_oid);
    defer alloc.free(encoded);
    try testing.expect(std.mem.startsWith(u8, encoded, packed_magic));
    const tally = try to.copyRawLocals(&from, &.{ packed_oid, packed_oid });
    try testing.expectEqual(@as(usize, 1), tally.objects);
    try testing.expectEqual(@as(u64, data.len), tally.bytes);
    const copied = try to.readStoredObject(packed_oid);
    defer alloc.free(copied);
    try testing.expectEqualSlices(u8, encoded, copied);
    try testing.expectEqual(null, try to.copyRawLocal(&from, packed_oid));

    to.compress = false;
    const second = data ++ "uncompressed";
    const plain_oid = try from.writeRaw(second);
    try testing.expectEqual(@as(?usize, second.len), try to.copyRawLocal(&from, plain_oid));
    const plain = try to.readStoredObject(plain_oid);
    defer alloc.free(plain);
    try testing.expectEqualStrings(second, plain);

    from.compress = false;
    to.compress = true;
    const escaped = packed_magic ++ data;
    const escaped_oid = try from.writeRaw(escaped);
    const escaped_disk = try from.readStoredObject(escaped_oid);
    defer alloc.free(escaped_disk);
    try testing.expectEqual(escaped.len + packed_header_len, escaped_disk.len);
    try testing.expectEqual(@as(?usize, escaped.len), try to.copyRawLocal(&from, escaped_oid));
    const compressed = try to.readStoredObject(escaped_oid);
    defer alloc.free(compressed);
    try testing.expect(compressed.len < escaped.len);
    const restored = try to.readRaw(escaped_oid);
    defer alloc.free(restored);
    try testing.expectEqualStrings(escaped, restored);
}

test "local object batch rejects a symlink in place of a shard" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const alloc = testing.allocator;
    var src_dir = std.testing.tmpDir(.{});
    defer src_dir.cleanup();
    var dst_dir = std.testing.tmpDir(.{});
    defer dst_dir.cleanup();
    var from = try Store.init(io, alloc, src_dir.dir);
    defer from.deinit();
    var to = try Store.init(io, alloc, dst_dir.dir);
    defer to.deinit();

    const blob = try from.writeRaw("local clone fixture");
    var hex_buf: [Oid.len * 2]u8 = undefined;
    const hex = blob.toHex(&hex_buf);
    var shard_buf: [16]u8 = undefined;
    const shard = try std.fmt.bufPrint(&shard_buf, "objects/{s}", .{hex[0..2]});
    try to.root.symLink(io, "../refs", shard, .{ .is_directory = true });
    try testing.expectError(error.NotDir, to.copyRawLocals(&from, &.{blob}));
    try testing.expect(!to.has(blob));
}
