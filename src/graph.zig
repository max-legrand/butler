const std = @import("std");
const root = @import("root.zig");
const utils = @import("utils.zig");

pub const State = enum {
    pending,
    ready,
    running,
    succeeded,
    failed,
    blocked,
};

pub const Node = struct {
    item: ?*root.ConfigItem = null,
    dependencies: utils.BoundedList(usize, root.MAX_CONFIG_ITEMS) = .{},
    dependents: utils.BoundedList(usize, root.MAX_CONFIG_ITEMS) = .{},
    state: State = .pending,
};

pub const Graph = struct {
    nodes: [root.MAX_CONFIG_ITEMS]Node,
    len: usize = 0,

    pub const empty: @This() = .{ .nodes = undefined, .len = 0 };
};

pub const Partition = struct {
    prerequisites: utils.BoundedList(usize, root.MAX_CONFIG_ITEMS) = .{},
    services: utils.BoundedList(usize, root.MAX_CONFIG_ITEMS) = .{},
};

pub fn build(graph: *Graph, config: *const root.Config) !void {
    std.debug.assert(config.count <= graph.nodes.len);
    graph.len = config.count;

    for (config.Items[0..config.count], 0..) |item, index| {
        for (config.Items[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, item.name)) return error.DuplicateService;
        }
        graph.nodes[index] = .{ .item = item };
    }

    for (graph.nodes[0..graph.len], 0..) |*node, index| {
        for (node.item.?.dependencies.items()) |dependency| {
            const dependency_name = std.mem.trim(u8, dependency, " \t\r");
            const dependency_index = root.findItemByName(config, dependency_name) orelse return error.UnknownDependency;
            try node.dependencies.append(dependency_index.idx);
            try graph.nodes[dependency_index.idx].dependents.append(index);
        }
    }
}

pub const SortResult = union(enum) {
    ok: usize,
    cycle: []const []const u8,
};

fn nameLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

pub fn topologicalSort(graph: *const Graph, order: []usize, blocked_names: [][]const u8) SortResult {
    std.debug.assert(order.len >= graph.len);
    std.debug.assert(blocked_names.len >= graph.len);

    var unmet_dependencies: [root.MAX_CONFIG_ITEMS]usize = undefined;
    @memset(&unmet_dependencies, 0);
    var ready: [root.MAX_CONFIG_ITEMS]usize = undefined;
    var ready_start: usize = 0;
    var ready_end: usize = 0;

    for (graph.nodes[0..graph.len], 0..) |node, index| {
        unmet_dependencies[index] = node.dependencies.len;
        if (node.dependencies.len == 0) {
            ready[ready_end] = index;
            ready_end += 1;
        }
    }

    var ordered: usize = 0;
    while (ready_start < ready_end) {
        const index = ready[ready_start];
        ready_start += 1;
        order[ordered] = index;
        ordered += 1;

        for (graph.nodes[index].dependents.items()) |dependent| {
            std.debug.assert(unmet_dependencies[dependent] > 0);
            unmet_dependencies[dependent] -= 1;
            if (unmet_dependencies[dependent] == 0) {
                ready[ready_end] = dependent;
                ready_end += 1;
            }
        }
    }

    if (ordered == graph.len) return .{ .ok = ordered };

    var blocked_count: usize = 0;
    for (graph.nodes[0..graph.len], 0..) |node, index| {
        if (unmet_dependencies[index] > 0) {
            blocked_names[blocked_count] = node.item.?.name;
            blocked_count += 1;
        }
    }
    std.mem.sort([]const u8, blocked_names[0..blocked_count], {}, nameLessThan);
    return .{ .cycle = blocked_names[0..blocked_count] };
}

pub fn prerequisiteClosure(graph: *const Graph, order: []const usize, targets: []const usize, closure: []usize) usize {
    std.debug.assert(closure.len >= graph.len);
    var in_closure: [root.MAX_CONFIG_ITEMS]bool = undefined;
    @memset(&in_closure, false);
    var stack: [root.MAX_CONFIG_ITEMS]usize = undefined;
    var stack_len: usize = 0;
    for (targets) |target| {
        stack[stack_len] = target;
        stack_len += 1;
    }
    while (stack_len > 0) {
        stack_len -= 1;
        for (graph.nodes[stack[stack_len]].dependencies.items()) |dependency| {
            if (!in_closure[dependency]) {
                in_closure[dependency] = true;
                stack[stack_len] = dependency;
                stack_len += 1;
            }
        }
    }
    var count: usize = 0;
    for (order) |index| {
        if (in_closure[index]) {
            closure[count] = index;
            count += 1;
        }
    }
    return count;
}

pub fn partition(graph: *const Graph) Partition {
    var result: Partition = .{};
    for (graph.nodes[0..graph.len], 0..) |node, index| {
        if (node.dependents.len == 0) {
            result.services.append(index) catch unreachable;
        } else {
            result.prerequisites.append(index) catch unreachable;
        }
    }
    return result;
}

fn itemNamed(name: []const u8, dependencies: []const []const u8) root.ConfigItem {
    var item = root.ConfigItem{ .name = name };
    for (dependencies) |dependency| item.dependencies.append(dependency) catch unreachable;
    return item;
}

fn graphOf(items: []root.ConfigItem) !Graph {
    var item_pointers: [root.MAX_CONFIG_ITEMS]*root.ConfigItem = undefined;
    for (items, 0..) |*item, index| item_pointers[index] = item;
    const config = root.Config{ .Items = &item_pointers, .count = items.len };
    var graph: Graph = .empty;
    try build(&graph, &config);
    return graph;
}

fn sortedOrder(graph: *const Graph, order: []usize) !void {
    var blocked_names: [root.MAX_CONFIG_ITEMS][]const u8 = undefined;
    switch (topologicalSort(graph, order, &blocked_names)) {
        .ok => {},
        .cycle => return error.DependencyCycle,
    }
}

test "topologicalSort puts every service after its dependencies" {
    var items = [_]root.ConfigItem{
        itemNamed("leaf", &.{"middle"}),
        itemNamed("base", &.{}),
        itemNamed("middle", &.{"base"}),
    };
    const graph = try graphOf(&items);
    var order: [root.MAX_CONFIG_ITEMS]usize = undefined;
    try sortedOrder(&graph, &order);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, order[0..graph.len]);
}

test "topologicalSort breaks ties by configuration order" {
    var items = [_]root.ConfigItem{
        itemNamed("a", &.{}),
        itemNamed("b", &.{"a"}),
        itemNamed("c", &.{"a"}),
        itemNamed("d", &.{ "b", "c" }),
    };
    const graph = try graphOf(&items);
    var order: [root.MAX_CONFIG_ITEMS]usize = undefined;
    try sortedOrder(&graph, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, order[0..graph.len]);
}

test "topologicalSort rejects dependency cycles" {
    var items = [_]root.ConfigItem{
        itemNamed("b", &.{"a"}),
        itemNamed("a", &.{"b"}),
    };
    const graph = try graphOf(&items);
    var order: [root.MAX_CONFIG_ITEMS]usize = undefined;
    var blocked_names: [root.MAX_CONFIG_ITEMS][]const u8 = undefined;
    switch (topologicalSort(&graph, &order, &blocked_names)) {
        .ok => return error.TestUnexpectedResult,
        .cycle => |names| {
            try std.testing.expectEqual(@as(usize, 2), names.len);
            try std.testing.expectEqualStrings("a", names[0]);
            try std.testing.expectEqualStrings("b", names[1]);
        },
    }
}

test "topologicalSort rejects a service that depends on itself" {
    var items = [_]root.ConfigItem{itemNamed("a", &.{"a"})};
    const graph = try graphOf(&items);
    var order: [root.MAX_CONFIG_ITEMS]usize = undefined;
    var blocked_names: [root.MAX_CONFIG_ITEMS][]const u8 = undefined;
    switch (topologicalSort(&graph, &order, &blocked_names)) {
        .ok => return error.TestUnexpectedResult,
        .cycle => |names| {
            try std.testing.expectEqual(@as(usize, 1), names.len);
            try std.testing.expectEqualStrings("a", names[0]);
        },
    }
}

test "build rejects duplicate service names" {
    var items = [_]root.ConfigItem{
        itemNamed("a", &.{}),
        itemNamed("a", &.{}),
    };
    try std.testing.expectError(error.DuplicateService, graphOf(&items));
}

test "build rejects unknown dependencies" {
    var items = [_]root.ConfigItem{itemNamed("a", &.{"missing"})};
    try std.testing.expectError(error.UnknownDependency, graphOf(&items));
}

test "partition separates prerequisites from leaf services" {
    var items = [_]root.ConfigItem{
        itemNamed("base", &.{}),
        itemNamed("leaf", &.{"base"}),
        itemNamed("standalone", &.{}),
    };
    const graph = try graphOf(&items);
    const result = partition(&graph);
    try std.testing.expectEqualSlices(usize, &.{0}, result.prerequisites.items());
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, result.services.items());
}

test "prerequisiteClosure collects transitive dependencies in order" {
    var items = [_]root.ConfigItem{
        itemNamed("base", &.{}),
        itemNamed("middle", &.{"base"}),
        itemNamed("leaf-a", &.{"middle"}),
        itemNamed("leaf-b", &.{"base"}),
    };
    const graph = try graphOf(&items);
    var order: [root.MAX_CONFIG_ITEMS]usize = undefined;
    try sortedOrder(&graph, &order);
    var closure: [root.MAX_CONFIG_ITEMS]usize = undefined;
    const count = prerequisiteClosure(&graph, order[0..graph.len], &.{2}, &closure);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, closure[0..count]);
}

test "empty graph sorts and partitions to nothing" {
    var items = [_]root.ConfigItem{};
    const graph = try graphOf(&items);
    var order: [root.MAX_CONFIG_ITEMS]usize = undefined;
    try sortedOrder(&graph, &order);
    const result = partition(&graph);
    try std.testing.expectEqual(@as(usize, 0), graph.len);
    try std.testing.expectEqual(@as(usize, 0), result.prerequisites.len);
    try std.testing.expectEqual(@as(usize, 0), result.services.len);
}
