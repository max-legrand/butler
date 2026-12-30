const std = @import("std");

// Implemented in cregex.c. See cregex.h for why regex_t is never
// translated into Zig: glibc's struct re_pattern_buffer has bitfields,
// which aro demotes to an unallocatable opaque type.
extern fn mesero_regex_compile(pattern: [*:0]const u8) ?*anyopaque;
extern fn mesero_regex_matches(expression: *const anyopaque, text: [*:0]const u8) c_int;
extern fn mesero_regex_free(expression: *anyopaque) void;

pub const MAX_WATCH_ENTRIES = 8192;
pub const MAX_WATCH_PATTERN_LENGTH = 256;

// Tool caches and venvs are never watched sources, and at any depth
// (e.g. scripts/.venv) they can dominate the walk in Python projects.
const ignored_directory_names = [_][]const u8{
    ".git",
    ".jj",
    ".zig-cache",
    "zig-out",
    "zig-pkg",
    "node_modules",
    ".venv",
    ".direnv",
    ".cache",
    ".mypy_cache",
    ".ruff_cache",
    "__pycache__",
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

fn matchesAnyPattern(allocator: std.mem.Allocator, patterns: []const WatchPattern, path: []const u8) !bool {
    for (patterns) |pattern| {
        if (try pattern.matches(allocator, path)) return true;
    }
    return false;
}

/// Incremental scanner: collects only files matching at least one
/// pattern, so the entry limit bounds watched files, not repo size.
///
/// A full readdir + regex match of every file on every poll is O(repo)
/// per poll (pokebin: ~6.7k files in 30 dirs, mostly unwatched PNGs).
/// Instead each directory's candidate basenames are cached keyed by the
/// directory mtime: creating/deleting/renaming an entry updates the
/// parent dir mtime, so an unchanged dir is not re-listed - only its
/// (few) candidates are re-statted and child dir mtimes checked,
/// which still catches content edits at any depth.
/// Cache allocations come from a long-lived arena owned by the caller;
/// superseded candidate lists are abandoned to it, bounding leak-by-churn
/// to directory churn between rescans. Recursion depth = tree depth.
pub const Scanner = struct {
    cache_allocator: std.mem.Allocator,
    patterns: []const WatchPattern,
    dirs: std.StringHashMap(DirState),
    seen: std.StringHashMap(void),

    const DirState = struct {
        mtime_nanoseconds: i96,
        candidates: []const []const u8,
        child_dirs: []const []const u8,
    };

    pub fn init(cache_allocator: std.mem.Allocator, patterns: []const WatchPattern) Scanner {
        return .{
            .cache_allocator = cache_allocator,
            .patterns = patterns,
            .dirs = std.StringHashMap(DirState).init(cache_allocator),
            .seen = std.StringHashMap(void).init(cache_allocator),
        };
    }

    pub fn scan(self: *Scanner, io: std.Io, allocator: std.mem.Allocator, root: std.Io.Dir) ![]Entry {
        self.seen.clearRetainingCapacity();
        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |entry| allocator.free(entry.path);
            entries.deinit(allocator);
        }
        try self.scanDir(io, allocator, root, "", &entries);
        try self.evictUnseen();
        const owned = try entries.toOwnedSlice(allocator);
        std.mem.sort(Entry, owned, {}, entryLessThan);
        return owned;
    }

    /// Directory rel paths ("" = root) from the most recent scan:
    /// the exact watch set for the native backend to mirror.
    pub fn dirPaths(self: *Scanner, allocator: std.mem.Allocator) ![]const []const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer paths.deinit(allocator);
        var keys = self.dirs.keyIterator();
        while (keys.next()) |key| try paths.append(allocator, key.*);
        return paths.toOwnedSlice(allocator);
    }

    /// Full rel paths of candidate (pattern-matching) files from the
    /// most recent scan. The native backend watches these directly:
    /// a directory watch alone misses content edits to existing
    /// files on kqueue (they fire on the file vnode, not the parent).
    pub fn candidatePaths(self: *Scanner, allocator: std.mem.Allocator) ![]const []const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer paths.deinit(allocator);
        var it = self.dirs.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.candidates) |basename| {
                try paths.append(allocator, try joinPath(allocator, entry.key_ptr.*, basename));
            }
        }
        return paths.toOwnedSlice(allocator);
    }

    fn evictUnseen(self: *Scanner) !void {
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.cache_allocator);
        var keys = self.dirs.keyIterator();
        while (keys.next()) |key| {
            if (!self.seen.contains(key.*)) try stale.append(self.cache_allocator, key.*);
        }
        for (stale.items) |key| _ = self.dirs.remove(key);
    }

    fn appendEntry(allocator: std.mem.Allocator, entries: *std.ArrayList(Entry), path: []const u8, stat: std.Io.File.Stat) !void {
        if (entries.items.len >= MAX_WATCH_ENTRIES) return error.TooManyWatchEntries;
        try entries.append(allocator, .{
            .path = path,
            .modified_nanoseconds = stat.mtime.nanoseconds,
            .size = stat.size,
        });
    }

    fn joinPath(allocator: std.mem.Allocator, rel_path: []const u8, basename: []const u8) ![]const u8 {
        if (rel_path.len == 0) return allocator.dupe(u8, basename);
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_path, basename });
    }

    fn scanDir(self: *Scanner, io: std.Io, allocator: std.mem.Allocator, dir: std.Io.Dir, rel_path: []const u8, entries: *std.ArrayList(Entry)) !void {
        try self.seen.put(rel_path, {});
        const dir_stat = try dir.stat(io);
        if (self.dirs.get(rel_path)) |cached| {
            if (cached.mtime_nanoseconds == dir_stat.mtime.nanoseconds) {
                for (cached.candidates) |basename| {
                    const stat = dir.statFile(io, basename, .{}) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => |other| return other,
                    };
                    try appendEntry(allocator, entries, try joinPath(allocator, rel_path, basename), stat);
                }
                // Still descend: a child dir (or a candidate in it) may
                // have changed without touching this dir's mtime.
                for (cached.child_dirs) |basename| {
                    const child_rel = try joinPath(self.cache_allocator, rel_path, basename);
                    var child_dir = dir.openDir(io, basename, .{ .iterate = true }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => |other| return other,
                    };
                    self.scanDir(io, allocator, child_dir, child_rel, entries) catch |err| {
                        child_dir.close(io);
                        return err;
                    };
                    child_dir.close(io);
                }
                return;
            }
        }

        var candidates: std.ArrayList([]const u8) = .empty;
        errdefer candidates.deinit(self.cache_allocator);
        var child_dirs: std.ArrayList([]const u8) = .empty;
        errdefer child_dirs.deinit(self.cache_allocator);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            switch (entry.kind) {
                .directory => {
                    if (isIgnoredDirectory(entry.name)) continue;
                    try child_dirs.append(self.cache_allocator, try self.cache_allocator.dupe(u8, entry.name));
                    const child_rel = try joinPath(self.cache_allocator, rel_path, entry.name);
                    var child_dir = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => |other| return other,
                    };
                    self.scanDir(io, allocator, child_dir, child_rel, entries) catch |err| {
                        child_dir.close(io);
                        return err;
                    };
                    child_dir.close(io);
                },
                .file => {
                    const full_path = try joinPath(allocator, rel_path, entry.name);
                    if (!try matchesAnyPattern(allocator, self.patterns, full_path)) {
                        allocator.free(full_path);
                        continue;
                    }
                    const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
                        error.FileNotFound => {
                            allocator.free(full_path);
                            continue;
                        },
                        else => |other| return other,
                    };
                    try candidates.append(self.cache_allocator, try self.cache_allocator.dupe(u8, entry.name));
                    try appendEntry(allocator, entries, full_path, stat);
                },
                else => {},
            }
        }
        const key = if (self.dirs.contains(rel_path)) rel_path else try self.cache_allocator.dupe(u8, rel_path);
        try self.dirs.put(key, .{
            .mtime_nanoseconds = dir_stat.mtime.nanoseconds,
            .candidates = try candidates.toOwnedSlice(self.cache_allocator),
            .child_dirs = try child_dirs.toOwnedSlice(self.cache_allocator),
        });
    }
};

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

test "matchesAnyPattern gates scan entries" {
    const allocator = std.testing.allocator;
    var zig_pattern = try WatchPattern.init(allocator, ".*\\.zig");
    defer zig_pattern.deinit();
    var web_pattern = try WatchPattern.init(allocator, "web/src/.*$");
    defer web_pattern.deinit();
    const patterns = [_]WatchPattern{ zig_pattern, web_pattern };

    // Unwatched repo bulk (assets, venv files) must not count toward
    // the limit or be reported as changed when it churns.
    try std.testing.expect(try matchesAnyPattern(allocator, &patterns, "src/main.zig"));
    try std.testing.expect(try matchesAnyPattern(allocator, &patterns, "web/src/app.ts"));
    try std.testing.expect(!try matchesAnyPattern(allocator, &patterns, "home/shiny/pikachu.png"));
    try std.testing.expect(!try matchesAnyPattern(allocator, &patterns, "scripts/.venv/lib/foo.py"));
    try std.testing.expect(!try matchesAnyPattern(allocator, &.{}, "src/main.zig"));
}

test "scanner only returns watched files and picks up changes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, ".venv/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/notes.txt", .data = "ignore me" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".venv/lib/skip.zig", .data = "ignored dir" });

    var cache_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer cache_arena.deinit();
    var scan_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scan_arena.deinit();

    var pattern = try WatchPattern.init(std.testing.allocator, ".*\\.zig");
    defer pattern.deinit();
    var scanner = Scanner.init(cache_arena.allocator(), &.{pattern});

    const first = try scanner.scan(io, scan_arena.allocator(), tmp.dir);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqualStrings("src/main.zig", first[0].path);
    const first_size = first[0].size;
    const first_mtime = first[0].modified_nanoseconds;

    // Content edit to a watched file: dir mtime is unchanged, so this
    // only passes if cached candidates are re-statted every scan.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "longer content" });
    _ = scan_arena.reset(.retain_capacity);
    const edited = try scanner.scan(io, scan_arena.allocator(), tmp.dir);
    try std.testing.expectEqual(@as(usize, 1), edited.len);
    try std.testing.expect(edited[0].size != first_size or edited[0].modified_nanoseconds != first_mtime);

    // New watched file changes its parent dir mtime, forcing a re-list.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/new.zig", .data = "b" });
    _ = scan_arena.reset(.retain_capacity);
    const added = try scanner.scan(io, scan_arena.allocator(), tmp.dir);
    try std.testing.expectEqual(@as(usize, 2), added.len);
    try std.testing.expectEqualStrings("src/main.zig", added[0].path);
    try std.testing.expectEqualStrings("src/new.zig", added[1].path);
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
