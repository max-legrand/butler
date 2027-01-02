const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const utils = @import("utils.zig");
const yaml = @import("libyaml");

pub const command = @import("command.zig");
pub const graph = @import("graph.zig");
pub const native_watcher = @import("native_watcher.zig");
pub const runner = @import("runner.zig");
pub const shell_words = @import("shell_words.zig");
pub const watcher = @import("watcher.zig");

// The buffer holds the raw file first, then the extracted strings, so it
// must cover a whole config, not just one field. 64 KiB is far beyond a
// hand-written service list (64 items max) while staying stack-friendly.
const MAX_CONFIG_SIZE = 64 * 1024;

pub const Command = union(enum) {
    string: []const u8,
    args: []const []const u8,
};

pub const ConfigItem = struct {
    name: []const u8 = "",
    color: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    command: Command = .{ .string = "" },

    dependencies: utils.BoundedList([]const u8, 16) = .{},

    watchlist: utils.BoundedList([]const u8, 16) = .{},

    run_as_shell: bool = false,
    env: ?std.process.Environ.Map = null,

    pub fn print(self: *ConfigItem, writer: *std.Io.Writer) !void {
        try writer.print("name: {s}\n", .{self.name});
        switch (self.command) {
            .string => |source| try writer.print("command: {s}\n", .{source}),
            .args => |args| for (args) |arg| try writer.print("command arg: {s}\n", .{arg}),
        }
        if (self.cwd) |c| try writer.print("cwd: {s}\n", .{c});
        if (self.color) |c| try writer.print("color: {s}\n", .{c});
        for (self.dependencies.items()) |d| {
            try writer.print("dependencies: {s}\n", .{d});
        }
        for (self.watchlist.items()) |w| {
            try writer.print("watchlist: {s}\n", .{w});
        }
        if (self.run_as_shell) try writer.print("run_as_shell: true\n", .{});
        try writer.flush();
    }
};

// Any more than this and you seriously need to think about
// how you are setting up your repo...
pub const MAX_CONFIG_ITEMS = 64;

pub const Config = struct {
    Items: []*ConfigItem,
    count: usize = 0,
    buffer: [MAX_CONFIG_SIZE + 1]u8 = undefined,
    buffer_used: usize = 0,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        for (self.Items[0..self.count]) |item| {
            if (item.env) |*env| env.deinit();
            switch (item.command) {
                .string => {},
                .args => |args| allocator.free(args),
            }
            allocator.destroy(item);
        }
    }

    pub fn dupString(self: *Config, text: []const u8) ![]const u8 {
        if (text.len > self.buffer.len - self.buffer_used) return error.ConfigTooLarge;
        const start = self.buffer_used;
        @memcpy(self.buffer[start..][0..text.len], text);
        self.buffer_used += text.len;
        return self.buffer[start..][0..text.len];
    }

    pub fn hasItem(self: *const Config, name: []const u8) bool {
        return findItemByName(self, name) != null;
    }

    pub fn createItem(self: *const Config, allocator: std.mem.Allocator, name: []const u8) !*ConfigItem {
        if (self.hasItem(name)) return error.DuplicateConfigItem;
        if (self.count >= self.Items.len) return error.TooManyConfigItems;
        const item = try allocator.create(ConfigItem);
        item.* = .{ .name = name };
        return item;
    }

    pub fn addItem(self: *Config, item: *ConfigItem) !void {
        if (self.hasItem(item.name)) return error.DuplicateConfigItem;
        if (self.count >= self.Items.len) return error.TooManyConfigItems;
        self.Items[self.count] = item;
        self.count += 1;
    }
};

fn readConfigFile(io: std.Io, file: std.Io.File, buffer: *[MAX_CONFIG_SIZE + 1]u8) ![]u8 {
    var reader = file.reader(io, &.{});
    const n = try reader.interface.readSliceShort(buffer);
    if (n > MAX_CONFIG_SIZE) return error.ConfigTooLarge;
    return buffer[0..n];
}

pub fn parseConfig(allocator: std.mem.Allocator, io: Io, filepath: []const u8, config: *Config) !void {
    var file = if (std.fs.path.isAbsolute(filepath))
        try std.Io.Dir.openFileAbsolute(
            io,
            filepath,
            .{ .mode = .read_only },
        )
    else
        try std.Io.Dir.cwd().openFile(io, filepath, .{ .mode = .read_only });
    defer file.close(io);

    const data = try readConfigFile(io, file, &config.buffer);
    try parseYamlServices(allocator, data, config);
}

const MAX_COMMAND_ARGUMENTS = 16;

fn nodeAt(document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t) !*yaml.yaml_node_t {
    return yaml.yaml_document_get_node(document, id) orelse return error.InvalidYaml;
}

fn scalarText(document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t) ![]const u8 {
    const node = try nodeAt(document, id);
    if (node.type != yaml.YAML_SCALAR_NODE) return error.InvalidFieldType;
    return node.data.scalar.value[0..node.data.scalar.length];
}

fn sequenceItems(node: *yaml.yaml_node_t) ![]yaml.yaml_node_item_t {
    if (node.type != yaml.YAML_SEQUENCE_NODE) return error.InvalidFieldType;
    const count = node.data.sequence.items.top - node.data.sequence.items.start;
    return node.data.sequence.items.start[0..count];
}

fn mappingPairs(node: *yaml.yaml_node_t) ![]yaml.yaml_node_pair_t {
    if (node.type != yaml.YAML_MAPPING_NODE) return error.InvalidFieldType;
    const count = node.data.mapping.pairs.top - node.data.mapping.pairs.start;
    return node.data.mapping.pairs.start[0..count];
}

fn stringList(config: *Config, document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t, list: *utils.BoundedList([]const u8, 16)) !void {
    for (try sequenceItems(try nodeAt(document, id))) |item| {
        try list.append(try config.dupString(try scalarText(document, item)));
    }
}

fn parseCommand(allocator: std.mem.Allocator, config: *Config, document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t) !Command {
    const node = try nodeAt(document, id);
    switch (node.type) {
        yaml.YAML_SCALAR_NODE => return .{ .string = try config.dupString(try scalarText(document, id)) },
        yaml.YAML_SEQUENCE_NODE => {
            const items = try sequenceItems(node);
            if (items.len > MAX_COMMAND_ARGUMENTS) return error.TooManyCommandArguments;
            var arguments: [MAX_COMMAND_ARGUMENTS][]const u8 = undefined;
            for (items, 0..) |item, index| arguments[index] = try config.dupString(try scalarText(document, item));
            const owned = try allocator.alloc([]const u8, items.len);
            @memcpy(owned, arguments[0..items.len]);
            return .{ .args = owned };
        },
        else => return error.InvalidFieldType,
    }
}

fn parseEnv(allocator: std.mem.Allocator, config: *Config, document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t, item: *ConfigItem) !void {
    if (item.env == null) item.env = .init(allocator);
    for (try mappingPairs(try nodeAt(document, id))) |pair| {
        try item.env.?.put(
            try config.dupString(try scalarText(document, pair.key)),
            try config.dupString(try scalarText(document, pair.value)),
        );
    }
}

fn parseBool(document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t) !bool {
    const text = try scalarText(document, id);
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return error.InvalidFieldType;
}

const Field = enum {
    name,
    command,
    cwd,
    env,
    run_as_shell,
    color,
    dependencies,
    watchlist,
};

fn fieldNamed(key: []const u8) !Field {
    if (std.mem.eql(u8, key, "name")) return .name;
    if (std.mem.eql(u8, key, "command")) return .command;
    if (std.mem.eql(u8, key, "cwd")) return .cwd;
    if (std.mem.eql(u8, key, "env")) return .env;
    if (std.mem.eql(u8, key, "run-as-shell")) return .run_as_shell;
    if (std.mem.eql(u8, key, "color")) return .color;
    if (std.mem.eql(u8, key, "dependencies")) return .dependencies;
    if (std.mem.eql(u8, key, "watchlist")) return .watchlist;
    return error.UnknownField;
}

fn destroyItem(allocator: std.mem.Allocator, item: *ConfigItem) void {
    if (item.env) |*env| env.deinit();
    switch (item.command) {
        .string => {},
        .args => |args| allocator.free(args),
    }
    allocator.destroy(item);
}

fn parseService(allocator: std.mem.Allocator, config: *Config, document: *yaml.yaml_document_t, id: yaml.yaml_node_item_t) !*ConfigItem {
    const service_node = try nodeAt(document, id);
    if (service_node.type != yaml.YAML_MAPPING_NODE) return error.ExpectedServiceMapping;

    const item = try allocator.create(ConfigItem);
    item.* = .{};
    errdefer destroyItem(allocator, item);

    var seen: u32 = 0;
    for (try mappingPairs(service_node)) |pair| {
        const field = try fieldNamed(try scalarText(document, pair.key));
        const bit: u32 = @as(u32, 1) << @backingInt(field);
        if (seen & bit != 0) return error.DuplicateField;
        seen |= bit;
        switch (field) {
            .name => item.name = try config.dupString(try scalarText(document, pair.value)),
            .command => item.command = try parseCommand(allocator, config, document, pair.value),
            .cwd => item.cwd = try config.dupString(try scalarText(document, pair.value)),
            .env => try parseEnv(allocator, config, document, pair.value, item),
            .run_as_shell => item.run_as_shell = try parseBool(document, pair.value),
            .color => item.color = try config.dupString(try scalarText(document, pair.value)),
            .dependencies => try stringList(config, document, pair.value, &item.dependencies),
            .watchlist => try stringList(config, document, pair.value, &item.watchlist),
        }
    }

    const name_bit: u32 = @as(u32, 1) << @backingInt(Field.name);
    const command_bit: u32 = @as(u32, 1) << @backingInt(Field.command);
    if (seen & name_bit == 0) return error.MissingName;
    if (seen & command_bit == 0) return error.MissingCommand;
    if (item.run_as_shell and item.command == .args) return error.ShellCommandNotString;
    return item;
}

fn parseYamlServices(allocator: std.mem.Allocator, data: []const u8, config: *Config) !void {
    var parser: yaml.yaml_parser_t = undefined;
    if (yaml.yaml_parser_initialize(&parser) != 1) return error.InvalidYaml;
    defer yaml.yaml_parser_delete(&parser);
    yaml.yaml_parser_set_input_string(&parser, data.ptr, data.len);

    var document: yaml.yaml_document_t = undefined;
    if (yaml.yaml_parser_load(&parser, &document) != 1) {
        if (parser.problem) |problem| {
            std.debug.print("yaml: {s} at line {d}\n", .{ std.mem.span(problem), parser.problem_mark.line + 1 });
        }
        return error.InvalidYaml;
    }
    defer yaml.yaml_document_delete(&document);

    config.buffer_used = 0;
    const root_node: *yaml.yaml_node_t = yaml.yaml_document_get_root_node(&document) orelse return error.ExpectedServiceList;
    if (root_node.type != yaml.YAML_SEQUENCE_NODE) return error.ExpectedServiceList;
    const services = try sequenceItems(root_node);
    if (services.len > config.Items.len) return error.TooManyConfigItems;

    for (services) |service_id| {
        const item = try parseService(allocator, config, &document, service_id);
        config.addItem(item) catch |err| {
            destroyItem(allocator, item);
            return err;
        };
    }
}

const SearchResult = struct {
    item: *ConfigItem,
    idx: usize,
};

test {
    std.testing.refAllDecls(@This());
}

pub fn findItemByName(config: *const Config, name: []const u8) ?SearchResult {
    for (config.Items[0..config.count], 0..) |item, idx| {
        if (std.mem.eql(u8, item.name, name)) return .{
            .item = item,
            .idx = idx,
        };
    }
    return null;
}

fn expectStringSlices(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_item, actual_item| {
        try std.testing.expectEqualStrings(expected_item, actual_item);
    }
}

test "yaml list parses services with dependencies and watchlist" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try parseYamlServices(std.testing.allocator, "- name: example\n  command: cargo build\n  color: '#74ACDF'\n- name: dep example\n  command: [cargo, build]\n  dependencies: [echo]\n  watchlist: [\".*\\\\.txt\"]\n  color: '#CDC1FF'\n- name: echo\n  run-as-shell: true\n  command: cat test/test.txt\n", &config);
    defer config.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), config.count);
    try std.testing.expectEqualStrings("example", config.Items[0].name);
    try std.testing.expectEqualStrings("cargo build", config.Items[0].command.string);
    try std.testing.expectEqualStrings("#74ACDF", config.Items[0].color.?);
    try expectStringSlices(&.{ "cargo", "build" }, config.Items[1].command.args);
    try expectStringSlices(&.{"echo"}, config.Items[1].dependencies.items());
    try expectStringSlices(&.{".*\\.txt"}, config.Items[1].watchlist.items());
    try std.testing.expect(config.Items[2].run_as_shell);
    try std.testing.expectEqualStrings("cat test/test.txt", config.Items[2].command.string);
}

test "strings longer than the old 1KiB limit parse" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    defer config.deinit(std.testing.allocator);

    const long_command = try std.testing.allocator.alloc(u8, 2048);
    defer std.testing.allocator.free(long_command);
    @memset(long_command, 'x');
    const data = try std.fmt.allocPrint(std.testing.allocator, "- name: big\n  command: {s}\n", .{long_command});
    defer std.testing.allocator.free(data);

    try parseYamlServices(std.testing.allocator, data, &config);
    try std.testing.expectEqual(@as(usize, 1), config.count);
    try std.testing.expectEqualStrings(long_command, config.Items[0].command.string);
}

test "sequence command parses arguments with cwd and env" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try parseYamlServices(std.testing.allocator, "- name: configured\n  command: [echo, hello]\n  cwd: ./project\n  env: { FOO: bar }\n", &config);
    defer config.deinit(std.testing.allocator);

    const item = config.Items[0];
    try expectStringSlices(&.{ "echo", "hello" }, item.command.args);
    try std.testing.expectEqualStrings("./project", item.cwd.?);
    try std.testing.expectEqualStrings("bar", item.env.?.get("FOO").?);
}

test "run-as-shell with a sequence command is rejected" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.ShellCommandNotString, parseYamlServices(std.testing.allocator, "- name: shell-args\n  run-as-shell: true\n  command: [echo, hello]\n", &config));
    try std.testing.expectEqual(@as(usize, 0), config.count);
}

test "top level must be a list of services" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.ExpectedServiceList, parseYamlServices(std.testing.allocator, "name: solo\ncommand: echo\n", &config));
    try std.testing.expectError(error.ExpectedServiceList, parseYamlServices(std.testing.allocator, "", &config));
    try std.testing.expectEqual(@as(usize, 0), config.count);
}

test "unknown and duplicate fields are rejected" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.UnknownField, parseYamlServices(std.testing.allocator, "- name: a\n  command: echo\n  bogus: 1\n", &config));
    try std.testing.expectError(error.DuplicateField, parseYamlServices(std.testing.allocator, "- name: a\n  name: b\n  command: echo\n", &config));
    try std.testing.expectEqual(@as(usize, 0), config.count);
}

test "run-as-shell accepts only true and false" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.InvalidFieldType, parseYamlServices(std.testing.allocator, "- name: a\n  run-as-shell: yes\n  command: echo\n", &config));
}

test "missing name and missing command are rejected" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.MissingName, parseYamlServices(std.testing.allocator, "- command: echo\n", &config));
    try std.testing.expectError(error.MissingCommand, parseYamlServices(std.testing.allocator, "- name: a\n", &config));
}

test "invalid yaml is rejected" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.InvalidYaml, parseYamlServices(std.testing.allocator, "- name: [unclosed\n", &config));
}

test "duplicate service names are rejected" {
    var items: [MAX_CONFIG_ITEMS]*ConfigItem = undefined;
    var config = Config{ .Items = &items };
    try std.testing.expectError(error.DuplicateConfigItem, parseYamlServices(std.testing.allocator, "- name: a\n  command: echo\n- name: a\n  command: echo\n", &config));
    try std.testing.expectEqual(@as(usize, 1), config.count);
    config.deinit(std.testing.allocator);
}
