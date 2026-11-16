const std = @import("std");
const zlog = @import("zlog");
const Io = std.Io;

const butler = @import("butler");

const version = struct {
    const major: u8 = 0;
    const minor: u8 = 0;
    const patch: u8 = 1;
    const Self = @This();

    pub fn print(buffer: []u8) ![]u8 {
        return try std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ major, minor, patch });
    }
};

fn usage(output: *std.Io.Writer) !void {
    const usage_string =
        \\Usage: butler [options] <command> [<args>]
        \\
        \\ Arguments:
        \\ -h, --help      Print this help and exit
        \\ -f, --file      Use custom file as input [default: butler.yaml]
        \\
        \\
    ;
    _ = try output.write(usage_string);
    try output.flush();
}

pub fn main(init: std.process.Init) !u8 {
    var stdout_file = std.Io.File.stdout();
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = stdout_file.writer(init.io, &stdout_buffer);
    var stdout = &stdout_writer.interface;

    var stderr_file = std.Io.File.stderr();
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = stderr_file.writer(init.io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const allocator = init.gpa;

    try zlog.initGlogDefault(allocator, init.io);
    defer zlog.deinitGlobalLogger();

    var args = init.minimal.args;
    var iter = args.iterate();
    var file: []const u8 = "butler.yaml";
    var verbose = false;

    while (iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try usage(stderr);
            return 0;
        }
        if (std.mem.eql(u8, arg, "--file") or std.mem.eql(u8, arg, "-f")) {
            const file_opt = iter.next();
            if (file_opt == null) {
                try stderr.print("Expected argument after --file\n", .{});
                try stderr.flush();
                return 1;
            }
            file = file_opt.?;
        }
        if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            verbose = true;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            var buffer: [36]u8 = undefined;
            try stdout.print("butler v{s}\n", .{try version.print(&buffer)});
            try stdout.flush();
            return 0;
        }
    }
    if (verbose) zlog.setLevel(.DEBUG);

    zlog.debug("Using file {s}", .{file});

    var items: [butler.MAX_CONFIG_ITEMS]*butler.ConfigItem = undefined;
    var config = butler.Config{ .Items = &items };

    try butler.parseConfig(allocator, init.io, file, &config);
    defer config.deinit(allocator);

    var graph: butler.graph.Graph = .empty;
    butler.graph.build(&graph, &config) catch |err| {
        zlog.err("graph error: {s}", .{@errorName(err)});
        return 1;
    };

    var order: [butler.MAX_CONFIG_ITEMS]usize = undefined;
    var blocked_names: [butler.MAX_CONFIG_ITEMS][]const u8 = undefined;
    switch (butler.graph.topologicalSort(&graph, &order, &blocked_names)) {
        .ok => {},
        .cycle => |names| {
            var joined_buffer: [2048]u8 = undefined;
            var used: usize = 0;
            for (names, 0..) |name, index| {
                std.debug.assert(used + name.len + 2 <= joined_buffer.len);
                if (index > 0) {
                    joined_buffer[used] = ',';
                    used += 1;
                    joined_buffer[used] = ' ';
                    used += 1;
                }
                @memcpy(joined_buffer[used..][0..name.len], name);
                used += name.len;
            }
            zlog.err("graph error: dependency cycle: {s}", .{joined_buffer[0..used]});
            return 1;
        },
    }
    butler.runner.run(init.io, allocator, init.environ_map, &graph, order[0..graph.len]) catch |err| {
        zlog.err("runner error: {s}", .{@errorName(err)});
        return 1;
    };

    return 0;
}
