pub fn repeat(comptime pattern: []const u8, comptime count: usize) *const [pattern.len * count:0]u8 {
    const Static = struct {
        const result = blk: {
            var repeated: [pattern.len * count:0]u8 = undefined;
            for (0..count) |n| @memcpy(repeated[n * pattern.len ..][0..pattern.len], pattern);
            repeated[repeated.len] = 0;
            break :blk repeated;
        };
    };
    return &Static.result;
}
