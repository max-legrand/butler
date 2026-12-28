const std = @import("std");

// Implemented in cregex.c. See cregex.h for why regex_t is never
// translated into Zig: glibc's struct re_pattern_buffer has bitfields,
// which aro demotes to an unallocatable opaque type.
extern fn mesero_regex_compile(pattern: [*:0]const u8) ?*anyopaque;
extern fn mesero_regex_matches(expression: *const anyopaque, text: [*:0]const u8) c_int;
extern fn mesero_regex_free(expression: *anyopaque) void;

pub const MAX_WATCH_ENTRIES = 8192;
pub const MAX_WATCH_PATTERN_LENGTH = 256;

const ignored_directory_names = [_][]const u8{
    ".git",
    ".jj",
    ".zig-cache",
    "zig-out",
    "zig-pkg",
    "node_modules",
};

fn appendByte(buffer: []u8, used: *usize, byte: u8) !void {
    if (used.* >= buffer.len) return error.WatchPatternTooLong;
    buffer[used.*] = byte;
    used.* += 1;
}

fn appendSlice(buffer: []u8, used: *usize, slice: []const u8) !void {
    for (slice) |byte| try appendByte(buffer, used, byte);
}

fn translatePattern(allocator: std.mem.Allocator, pattern: []const u8) ![:0]u8 {
    if (pattern.len > MAX_WATCH_PATTERN_LENGTH) return error.WatchPatternTooLong;
    var buffer: [1024]u8 = undefined;
    var used: usize = 0;
    try appendByte(&buffer, &used, '^');
    try appendByte(&buffer, &used, '(');
    var in_class = false;
    var index: usize = 0;
    while (index < pattern.len) {
        const byte = pattern[index];
        if (byte == '\\' and index + 1 < pattern.len) {
            const escaped = pattern[index + 1];
            if (in_class) {
                switch (escaped) {
                    'd' => try appendSlice(&buffer, &used, "0-9"),
                    'w' => try appendSlice(&buffer, &used, "A-Za-z0-9_"),
                    's' => try appendSlice(&buffer, &used, " \t\n\r\x0c\x0b"),
                    'D', 'W', 'S' => return error.UnsupportedWatchPattern,
                    else => {
                        try appendByte(&buffer, &used, '\\');
                        try appendByte(&buffer, &used, escaped);
                    },
                }
            } else {
                switch (escaped) {
                    'd' => try appendSlice(&buffer, &used, "[0-9]"),
                    'D' => try appendSlice(&buffer, &used, "[^0-9]"),
                    'w' => try appendSlice(&buffer, &used, "[A-Za-z0-9_]"),
                    'W' => try appendSlice(&buffer, &used, "[^A-Za-z0-9_]"),
                    's' => try appendSlice(&buffer, &used, "[ \t\n\r\x0c\x0b]"),
                    'S' => try appendSlice(&buffer, &used, "[^ \t\n\r\x0c\x0b]"),
                    else => {
                        try appendByte(&buffer, &used, '\\');
                        try appendByte(&buffer, &used, escaped);
                    },
                }
            }
            index += 2;
            continue;
        }
        if (byte == '[') in_class = true;
        if (byte == ']') in_class = false;
        try appendByte(&buffer, &used, byte);
        index += 1;
    }
    try appendByte(&buffer, &used, ')');
    try appendByte(&buffer, &used, '$');
    const translated = try allocator.allocSentinel(u8, used, 0);
    @memcpy(translated, buffer[0..used]);
    return translated;
}

pub const WatchPattern = struct {
    expression: *anyopaque,

    pub fn init(allocator: std.mem.Allocator, pattern: []const u8) !WatchPattern {
        const translated = try translatePattern(allocator, pattern);
        defer allocator.free(translated);
        const expression = mesero_regex_compile(translated) orelse return error.InvalidWatchPattern;
        return .{ .expression = expression };
    }

    pub fn deinit(self: WatchPattern) void {
        mesero_regex_free(self.expression);
    }

    pub fn matches(self: WatchPattern, allocator: std.mem.Allocator, text: []const u8) !bool {
        const terminated = try allocator.dupeSentinel(u8, text, 0);
        defer allocator.free(terminated);
        return mesero_regex_matches(self.expression, terminated.ptr) != 0;
    }
};

pub const Entry = struct {
    path: []const u8,
    modified_nanoseconds: i96,
    size: u64,
};

fn entryLessThan(_: void, lhs: Entry, rhs: Entry) bool {
    return std.mem.order(u8, lhs.path, rhs.path) == .lt;
}

fn isIgnoredDirectory(basename: []const u8) bool {
    for (ignored_directory_names) |name| {
        if (std.mem.eql(u8, basename, name)) return true;
    }
    return false;
}

pub fn scan(io: std.Io, allocator: std.mem.Allocator, root: std.Io.Dir) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.path);
        entries.deinit(allocator);
    }
    var walker = try root.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory and isIgnoredDirectory(entry.basename)) {
            walker.leave(io);
            continue;
        }
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |other| return other,
        };
        if (entries.items.len >= MAX_WATCH_ENTRIES) return error.TooManyWatchEntries;
        try entries.append(allocator, .{
            .path = try allocator.dupe(u8, entry.path),
            .modified_nanoseconds = stat.mtime.nanoseconds,
            .size = stat.size,
        });
    }
    const owned = try entries.toOwnedSlice(allocator);
    std.mem.sort(Entry, owned, {}, entryLessThan);
    return owned;
}

pub fn copyEntries(allocator: std.mem.Allocator, entries: []const Entry) ![]Entry {
    const copied = try allocator.alloc(Entry, entries.len);
    for (entries, 0..) |entry, index| {
        copied[index] = .{
            .path = try allocator.dupe(u8, entry.path),
            .modified_nanoseconds = entry.modified_nanoseconds,
            .size = entry.size,
        };
    }
    return copied;
}

pub fn collectChangedPaths(allocator: std.mem.Allocator, baseline: []const Entry, current: []const Entry, changed: *std.ArrayList([]const u8)) !void {
    var baseline_index: usize = 0;
    var current_index: usize = 0;
    while (baseline_index < baseline.len and current_index < current.len) {
        switch (std.mem.order(u8, baseline[baseline_index].path, current[current_index].path)) {
            .lt => {
                try changed.append(allocator, baseline[baseline_index].path);
                baseline_index += 1;
            },
            .gt => {
                try changed.append(allocator, current[current_index].path);
                current_index += 1;
            },
            .eq => {
                if (baseline[baseline_index].modified_nanoseconds != current[current_index].modified_nanoseconds or
                    baseline[baseline_index].size != current[current_index].size)
                {
                    try changed.append(allocator, current[current_index].path);
                }
                baseline_index += 1;
                current_index += 1;
            },
        }
    }
    while (baseline_index < baseline.len) : (baseline_index += 1) {
        try changed.append(allocator, baseline[baseline_index].path);
    }
    while (current_index < current.len) : (current_index += 1) {
        try changed.append(allocator, current[current_index].path);
    }
}

test "watch pattern matches whole paths" {
    const allocator = std.testing.allocator;
    var pattern = try WatchPattern.init(allocator, ".*\\.txt");
    defer pattern.deinit();
    try std.testing.expect(try pattern.matches(allocator, "a/b.txt"));
    try std.testing.expect(!try pattern.matches(allocator, "a.txt.bak"));
    try std.testing.expect(!try pattern.matches(allocator, "txt"));
}

test "watch pattern alternation stays anchored" {
    const allocator = std.testing.allocator;
    var pattern = try WatchPattern.init(allocator, "foo|bar");
    defer pattern.deinit();
    try std.testing.expect(try pattern.matches(allocator, "foo"));
    try std.testing.expect(try pattern.matches(allocator, "bar"));
    try std.testing.expect(!try pattern.matches(allocator, "nested/foo"));
    try std.testing.expect(!try pattern.matches(allocator, "foobar"));
}

test "watch pattern digit class translates" {
    const allocator = std.testing.allocator;
    var pattern = try WatchPattern.init(allocator, "\\d+\\.txt");
    defer pattern.deinit();
    try std.testing.expect(try pattern.matches(allocator, "123.txt"));
    try std.testing.expect(!try pattern.matches(allocator, "abc.txt"));

    var class_pattern = try WatchPattern.init(allocator, "[\\d]");
    defer class_pattern.deinit();
    try std.testing.expect(try class_pattern.matches(allocator, "5"));
    try std.testing.expect(!try class_pattern.matches(allocator, "x"));
}

test "invalid and unsupported watch patterns are errors" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidWatchPattern, WatchPattern.init(allocator, "("));
    try std.testing.expectError(error.UnsupportedWatchPattern, WatchPattern.init(allocator, "[\\D]"));
}

test "collectChangedPaths finds creates modifies and removes" {
    const allocator = std.testing.allocator;
    const baseline = [_]Entry{
        .{ .path = "changed.txt", .modified_nanoseconds = 1, .size = 1 },
        .{ .path = "removed.txt", .modified_nanoseconds = 1, .size = 1 },
        .{ .path = "same.txt", .modified_nanoseconds = 1, .size = 1 },
    };
    const current = [_]Entry{
        .{ .path = "changed.txt", .modified_nanoseconds = 2, .size = 1 },
        .{ .path = "created.txt", .modified_nanoseconds = 1, .size = 1 },
        .{ .path = "same.txt", .modified_nanoseconds = 1, .size = 1 },
    };
    var changed: std.ArrayList([]const u8) = .empty;
    defer changed.deinit(allocator);
    try collectChangedPaths(allocator, &baseline, &current, &changed);
    try std.testing.expectEqual(@as(usize, 3), changed.items.len);
    try std.testing.expectEqualStrings("changed.txt", changed.items[0]);
    try std.testing.expectEqualStrings("created.txt", changed.items[1]);
    try std.testing.expectEqualStrings("removed.txt", changed.items[2]);
}
