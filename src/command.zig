const builtin = @import("builtin");
const std = @import("std");
const root = @import("root.zig");

pub fn argv(allocator: std.mem.Allocator, item: *const root.ConfigItem) ![]const []const u8 {
    switch (item.command) {
        .args => |args| {
            if (args.len == 0) return error.EmptyCommand;
            return args;
        },
        .string => |source| {
            if (item.run_as_shell) {
                const shell_argv = try allocator.alloc([]const u8, 3);
                if (builtin.os.tag == .windows) {
                    shell_argv[0] = "cmd.exe";
                    shell_argv[1] = "/C";
                } else {
                    shell_argv[0] = "sh";
                    shell_argv[1] = "-c";
                }
                shell_argv[2] = source;
                return shell_argv;
            }
            const split = try root.shell_words.split(allocator, source);
            if (split.len == 0) return error.EmptyCommand;
            return split;
        },
    }
}

pub fn environMap(allocator: std.mem.Allocator, parent: *const std.process.Environ.Map, item: *const root.ConfigItem) !std.process.Environ.Map {
    var map = try parent.clone(allocator);
    errdefer map.deinit();
    if (item.env) |*env| {
        var entries = env.iterator();
        while (entries.next()) |entry| {
            try map.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    return map;
}

test "string command splits into argv" {
    const item = root.ConfigItem{ .name = "x", .command = .{ .string = "cargo build --release" } };
    const result = try argv(std.testing.allocator, &item);
    defer {
        for (result) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqualStrings("cargo", result[0]);
    try std.testing.expectEqualStrings("build", result[1]);
    try std.testing.expectEqualStrings("--release", result[2]);
}

test "shell command runs through sh -c" {
    const item = root.ConfigItem{ .name = "x", .command = .{ .string = "echo hi | tr a b" }, .run_as_shell = true };
    const result = try argv(std.testing.allocator, &item);
    defer std.testing.allocator.free(result);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("cmd.exe", result[0]);
        try std.testing.expectEqualStrings("/C", result[1]);
    } else {
        try std.testing.expectEqualStrings("sh", result[0]);
        try std.testing.expectEqualStrings("-c", result[1]);
    }
    try std.testing.expectEqualStrings("echo hi | tr a b", result[2]);
}

test "args command passes through unchanged" {
    const item = root.ConfigItem{ .name = "x", .command = .{ .args = &.{ "echo", "hello world" } } };
    const result = try argv(std.testing.allocator, &item);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("hello world", result[1]);
}

test "empty commands are an error" {
    const empty_string = root.ConfigItem{ .name = "x", .command = .{ .string = "  " } };
    try std.testing.expectError(error.EmptyCommand, argv(std.testing.allocator, &empty_string));
    const empty_args = root.ConfigItem{ .name = "x", .command = .{ .args = &.{} } };
    try std.testing.expectError(error.EmptyCommand, argv(std.testing.allocator, &empty_args));
}

test "environMap clones the parent and applies overrides" {
    const allocator = std.testing.allocator;
    var parent = std.process.Environ.Map.init(allocator);
    defer parent.deinit();
    try parent.put("A", "1");
    try parent.put("FOO", "old");

    var item = root.ConfigItem{ .name = "x", .command = .{ .string = "echo" } };
    item.env = .init(allocator);
    defer item.env.?.deinit();
    try item.env.?.put("FOO", "new");
    try item.env.?.put("B", "2");

    var map = try environMap(allocator, &parent, &item);
    defer map.deinit();
    try std.testing.expectEqualStrings("1", map.get("A").?);
    try std.testing.expectEqualStrings("new", map.get("FOO").?);
    try std.testing.expectEqualStrings("2", map.get("B").?);
}
