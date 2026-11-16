const std = @import("std");

pub fn split(allocator: std.mem.Allocator, command: []const u8) ![]const []const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(allocator);
    errdefer for (tokens.items) |token| allocator.free(token);

    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(allocator);

    var has_token = false;
    var index: usize = 0;
    while (index < command.len) {
        switch (command[index]) {
            ' ', '\t' => {
                if (has_token) {
                    try tokens.append(allocator, try token.toOwnedSlice(allocator));
                    has_token = false;
                }
                index += 1;
            },
            '\'' => {
                const closing = std.mem.indexOfScalarPos(u8, command, index + 1, '\'') orelse return error.UnterminatedQuote;
                try token.appendSlice(allocator, command[index + 1 .. closing]);
                has_token = true;
                index = closing + 1;
            },
            '"' => {
                has_token = true;
                index += 1;
                var closed = false;
                while (index < command.len) {
                    switch (command[index]) {
                        '"' => {
                            closed = true;
                            index += 1;
                            break;
                        },
                        '\\' => {
                            index += 1;
                            if (index >= command.len) return error.TrailingEscape;
                            try token.append(allocator, command[index]);
                            index += 1;
                        },
                        else => {
                            try token.append(allocator, command[index]);
                            index += 1;
                        },
                    }
                }
                if (!closed) return error.UnterminatedQuote;
            },
            '\\' => {
                index += 1;
                if (index >= command.len) return error.TrailingEscape;
                try token.append(allocator, command[index]);
                has_token = true;
                index += 1;
            },
            else => {
                try token.append(allocator, command[index]);
                has_token = true;
                index += 1;
            },
        }
    }
    if (has_token) try tokens.append(allocator, try token.toOwnedSlice(allocator));
    return tokens.toOwnedSlice(allocator);
}

fn freeTokens(allocator: std.mem.Allocator, tokens: []const []const u8) void {
    for (tokens) |token| allocator.free(token);
    allocator.free(tokens);
}

fn expectSplit(command: []const u8, expected: []const []const u8) !void {
    const tokens = try split(std.testing.allocator, command);
    defer freeTokens(std.testing.allocator, tokens);
    try std.testing.expectEqual(expected.len, tokens.len);
    for (expected, tokens) |expected_token, token| {
        try std.testing.expectEqualStrings(expected_token, token);
    }
}

test "splits on whitespace" {
    try expectSplit("cargo build --release", &.{ "cargo", "build", "--release" });
    try expectSplit("  echo   hello\tworld  ", &.{ "echo", "hello", "world" });
}

test "empty input produces no tokens" {
    try expectSplit("", &.{});
    try expectSplit("   ", &.{});
}

test "single quotes preserve spaces literally" {
    try expectSplit("echo 'hello world'", &.{ "echo", "hello world" });
    try expectSplit("echo 'a\\b'", &.{ "echo", "a\\b" });
}

test "double quotes preserve spaces and allow escaped quotes" {
    try expectSplit("echo \"hello world\"", &.{ "echo", "hello world" });
    try expectSplit("echo \"say \\\"hi\\\"\"", &.{ "echo", "say \"hi\"" });
}

test "backslash escapes the next character outside quotes" {
    try expectSplit("echo hello\\ world", &.{ "echo", "hello world" });
    try expectSplit("echo a\\\\b", &.{ "echo", "a\\b" });
}

test "adjacent fragments concatenate into one token" {
    try expectSplit("a\"b c\"d", &.{"ab cd"});
    try expectSplit("echo pre' mid 'post", &.{ "echo", "pre mid post" });
}

test "empty quotes produce an empty argument" {
    try expectSplit("echo \"\"", &.{ "echo", "" });
    try expectSplit("echo ''", &.{ "echo", "" });
}

test "unterminated quotes are an error" {
    try std.testing.expectError(error.UnterminatedQuote, split(std.testing.allocator, "echo 'hello"));
    try std.testing.expectError(error.UnterminatedQuote, split(std.testing.allocator, "echo \"hello"));
}

test "a trailing backslash is an error" {
    try std.testing.expectError(error.TrailingEscape, split(std.testing.allocator, "echo hello\\"));
    try std.testing.expectError(error.TrailingEscape, split(std.testing.allocator, "echo \"hello\\"));
}
