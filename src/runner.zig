const builtin = @import("builtin");
const std = @import("std");
const zlog = @import("zlog");
const command = @import("command.zig");
const root = @import("root.zig");
const native_watcher = @import("native_watcher.zig");
const watcher = @import("watcher.zig");

const poll_interval = std.Io.Duration.fromNanoseconds(100_000_000);
const poll_interval_ns: i64 = 100 * std.time.ns_per_ms;

fn syncNativeWatcher(io: std.Io, native: *native_watcher.NativeWatcher, scanner: *watcher.Scanner, allocator: std.mem.Allocator) void {
    if (!native.available()) return;
    const dirs = scanner.dirPaths(allocator) catch |err| {
        zlog.err("native watch failed ({s}), falling back to polling", .{@errorName(err)});
        native.disable(io);
        return;
    };
    const files = scanner.candidatePaths(allocator) catch |err| {
        zlog.err("native watch failed ({s}), falling back to polling", .{@errorName(err)});
        native.disable(io);
        return;
    };
    native.sync(io, dirs, files) catch |err| {
        zlog.err("native watch sync failed ({s}), falling back to polling", .{@errorName(err)});
        native.disable(io);
    };
}

fn parseRgb(color: []const u8) ?[3]u8 {
    if (color.len != 7 or color[0] != '#') return null;
    const red = std.fmt.parseInt(u8, color[1..3], 16) catch return null;
    const green = std.fmt.parseInt(u8, color[3..5], 16) catch return null;
    const blue = std.fmt.parseInt(u8, color[5..7], 16) catch return null;
    return .{ red, green, blue };
}

fn serviceColor(item: *const root.ConfigItem, buffer: []u8) []const u8 {
    if (item.color) |color| {
        if (parseRgb(color)) |rgb| {
            return std.fmt.bufPrint(buffer, "\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] }) catch return "\x1b[36m";
        }
    }
    return "\x1b[36m";
}

fn logService(level: enum { info, warn, err }, item: *const root.ConfigItem, comptime fmt: []const u8, args: anytype) void {
    var prefix_buffer: [32]u8 = undefined;
    const prefix = serviceColor(item, &prefix_buffer);
    if (zlog.glog.colors) {
        switch (level) {
            .info => zlog.info("{s}[{s}] \x1b[0m" ++ fmt, .{ prefix, item.name } ++ args),
            .warn => zlog.warn("{s}[{s}] \x1b[0m" ++ fmt, .{ prefix, item.name } ++ args),
            .err => zlog.err("{s}[{s}] \x1b[0m" ++ fmt, .{ prefix, item.name } ++ args),
        }
    } else {
        switch (level) {
            .info => zlog.info("[{s}] " ++ fmt, .{item.name} ++ args),
            .warn => zlog.warn("[{s}] " ++ fmt, .{item.name} ++ args),
            .err => zlog.err("[{s}] " ++ fmt, .{item.name} ++ args),
        }
    }
}

const ChildSlot = struct {
    index: usize,
    item: *root.ConfigItem,
    child: std.process.Child,
    term: std.process.Child.Term = .{ .unknown = 0 },
    wait_failed: bool = false,
    finished: std.atomic.Value(bool) = .init(false),
    reaped: bool = false,
    waiter: ?std.Thread = null,
    output_threads: [2]?std.Thread = .{ null, null },
};

var stop_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) return;
    var action: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    action.handler = .{ .handler = &onSignal };
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |signal| {
        std.posix.sigaction(signal, &action, null);
    }
}

fn killProcessGroup(child: *std.process.Child) std.posix.KillError!void {
    const pid = child.id orelse return;
    std.debug.assert(pid > 0);
    std.posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => return,
        else => |other| return other,
    };
}

fn logOutput(io: std.Io, stream: std.Io.File, item: *root.ConfigItem) void {
    defer stream.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    while (true) {
        const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                const chunk = reader.interface.peekGreedy(buffer.len) catch {
                    logService(.err, item, "failed to read output", .{});
                    break;
                };
                if (chunk.len == 0) {
                    logService(.err, item, "failed to read output", .{});
                    break;
                }
                logService(.info, item, "{s}", .{chunk});
                reader.interface.toss(chunk.len);
                continue;
            },
            error.ReadFailed => {
                logService(.err, item, "failed to read output", .{});
                break;
            },
        } orelse break;
        logService(.info, item, "{s}", .{std.mem.trimEnd(u8, line, "\r")});
    }
}

fn waitForChild(io: std.Io, slot: *ChildSlot) void {
    defer slot.finished.store(true, .release);
    slot.term = slot.child.wait(io) catch {
        slot.wait_failed = true;
        return;
    };
}

fn startWaiter(io: std.Io, slot: *ChildSlot) void {
    if (std.Thread.spawn(.{}, waitForChild, .{ io, slot })) |handle| {
        slot.waiter = handle;
    } else |err| {
        slot.child.kill(io);
        slot.wait_failed = true;
        slot.finished.store(true, .release);
        logService(.err, slot.item, "failed to start waiter: {s}", .{@errorName(err)});
    }
}

fn terminateSlot(slot: *ChildSlot) void {
    if (!slot.finished.load(.acquire)) {
        killProcessGroup(&slot.child) catch |err| {
            logService(.warn, slot.item, "failed to stop process group: {s}", .{@errorName(err)});
        };
    }
    joinWaiter(slot);
    joinOutputThreads(slot);
}

fn joinOutputThreads(slot: *ChildSlot) void {
    for (0..slot.output_threads.len) |index| {
        if (slot.output_threads[index]) |handle| {
            handle.join();
            slot.output_threads[index] = null;
        }
    }
}

fn joinWaiter(slot: *ChildSlot) void {
    if (slot.waiter) |handle| {
        handle.join();
        slot.waiter = null;
    }
}

fn spawnInto(slot: *ChildSlot, io: std.Io, scratch: *std.heap.ArenaAllocator, parent_env: *const std.process.Environ.Map, index: usize, item: *root.ConfigItem) !void {
    const allocator = scratch.allocator();
    const args = try command.argv(allocator, item);
    var environ = try command.environMap(allocator, parent_env, item);

    var child = try std.process.spawn(io, .{
        .pgid = 0,
        .argv = args,
        .cwd = if (item.cwd) |cwd| .{ .path = cwd } else .inherit,
        .environ_map = &environ,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    _ = scratch.reset(.retain_capacity);

    const stdout = child.stdout.?;
    child.stdout = null;
    const stderr = child.stderr.?;
    child.stderr = null;
    slot.* = .{ .index = index, .item = item, .child = child };

    slot.output_threads[0] = std.Thread.spawn(.{}, logOutput, .{ io, stdout, item }) catch |err| {
        slot.child.kill(io);
        return err;
    };
    slot.output_threads[1] = std.Thread.spawn(.{}, logOutput, .{ io, stderr, item }) catch |err| {
        slot.child.kill(io);
        joinOutputThreads(slot);
        return err;
    };
}

fn logTerm(item: *root.ConfigItem, slot: *const ChildSlot) void {
    if (slot.wait_failed) {
        logService(.err, item, "failed to wait for exit", .{});
        return;
    }
    switch (slot.term) {
        .exited => |code| logService(.info, item, "exited with code {d}", .{code}),
        .signal => |sig| logService(.info, item, "terminated with signal {d}", .{@backingInt(sig)}),
        .stopped => |sig| logService(.info, item, "stopped with signal {d}", .{@backingInt(sig)}),
        .unknown => |status| logService(.info, item, "terminated unexpectedly ({d})", .{status}),
    }
}

fn runPrerequisite(io: std.Io, scratch: *std.heap.ArenaAllocator, parent_env: *const std.process.Environ.Map, graph: *root.graph.Graph, index: usize) !bool {
    if (stop_requested.load(.acquire)) return true;
    const node = &graph.nodes[index];
    node.state = .ready;
    var slot: ChildSlot = undefined;
    spawnInto(&slot, io, scratch, parent_env, index, node.item.?) catch |err| {
        node.state = .failed;
        logService(.err, node.item.?, "failed to start: {s}", .{@errorName(err)});
        return error.PrerequisiteFailed;
    };
    node.state = .running;
    logService(.info, node.item.?, "started prerequisite", .{});
    startWaiter(io, &slot);
    while (!slot.finished.load(.acquire)) {
        if (stop_requested.load(.acquire)) {
            terminateSlot(&slot);
            node.state = .pending;
            return true;
        }
        try std.Io.sleep(io, poll_interval, .awake);
    }
    joinWaiter(&slot);
    joinOutputThreads(&slot);
    if (slot.wait_failed) {
        node.state = .failed;
        logService(.err, node.item.?, "failed to wait for exit", .{});
        return error.PrerequisiteFailed;
    }
    if (slot.term.success()) {
        node.state = .succeeded;
        logService(.info, node.item.?, "prerequisite completed", .{});
        return false;
    }
    node.state = .failed;
    logService(.err, node.item.?, "prerequisite exited unsuccessfully", .{});
    return error.PrerequisiteFailed;
}

const WatchTarget = struct {
    index: usize,
    patterns: []watcher.WatchPattern,
};

fn markAffected(allocator: std.mem.Allocator, targets: []const WatchTarget, changed: []const []const u8, affected: []bool) !void {
    for (targets) |target| {
        for (changed) |path| {
            if (affected[target.index]) break;
            for (target.patterns) |pattern| {
                if (try pattern.matches(allocator, path)) {
                    affected[target.index] = true;
                    break;
                }
            }
        }
    }
}

fn findSlot(slots: []ChildSlot, index: usize) ?*ChildSlot {
    for (slots) |*slot| {
        if (slot.index == index) return slot;
    }
    return null;
}

pub fn run(io: std.Io, allocator: std.mem.Allocator, parent_env: *const std.process.Environ.Map, graph: *root.graph.Graph, order: []const usize) !void {
    stop_requested.store(false, .release);
    installSignalHandlers();

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var slots_arena = std.heap.ArenaAllocator.init(allocator);
    defer slots_arena.deinit();
    const slots = try slots_arena.allocator().alloc(ChildSlot, graph.len);

    const partition = root.graph.partition(graph);
    var is_prerequisite: [root.MAX_CONFIG_ITEMS]bool = undefined;
    @memset(&is_prerequisite, false);
    for (partition.prerequisites.items()) |index| is_prerequisite[index] = true;

    var watch_targets: [root.MAX_CONFIG_ITEMS]WatchTarget = undefined;
    var watch_target_count: usize = 0;
    defer {
        for (watch_targets[0..watch_target_count]) |target| {
            for (target.patterns) |pattern| pattern.deinit();
        }
    }
    for (partition.services.items()) |index| {
        const item = graph.nodes[index].item.?;
        if (item.watchlist.len == 0) continue;
        const patterns = try slots_arena.allocator().alloc(watcher.WatchPattern, item.watchlist.len);
        var compiled: usize = 0;
        for (item.watchlist.items()) |pattern_text| {
            patterns[compiled] = watcher.WatchPattern.init(allocator, pattern_text) catch |err| {
                for (patterns[0..compiled]) |pattern| pattern.deinit();
                logService(.err, item, "invalid watch pattern {s}: {s}", .{ pattern_text, @errorName(err) });
                return error.InvalidWatchPattern;
            };
            compiled += 1;
        }
        watch_targets[watch_target_count] = .{ .index = index, .patterns = patterns };
        watch_target_count += 1;
    }

    // Flattened view for scan(): it records only files matching some
    // target, so the watch limit tracks watched files, not repo size.
    // These are copies of the WatchPattern structs in watch_targets;
    // the cleanup above frees each underlying regex exactly once.
    var watch_patterns: []watcher.WatchPattern = &.{};
    if (watch_target_count > 0) {
        var pattern_count: usize = 0;
        for (watch_targets[0..watch_target_count]) |target| pattern_count += target.patterns.len;
        watch_patterns = try slots_arena.allocator().alloc(watcher.WatchPattern, pattern_count);
        var offset: usize = 0;
        for (watch_targets[0..watch_target_count]) |target| {
            @memcpy(watch_patterns[offset..][0..target.patterns.len], target.patterns);
            offset += target.patterns.len;
        }
    }

    for (order) |index| {
        if (is_prerequisite[index] and try runPrerequisite(io, &scratch, parent_env, graph, index)) return;
    }

    var baseline_arena = std.heap.ArenaAllocator.init(allocator);
    defer baseline_arena.deinit();
    var scan_arena = std.heap.ArenaAllocator.init(allocator);
    defer scan_arena.deinit();
    // Scanner cache outlives individual scans; only reset at shutdown.
    var scanner_arena = std.heap.ArenaAllocator.init(allocator);
    defer scanner_arena.deinit();
    var scanner = watcher.Scanner.init(scanner_arena.allocator(), watch_patterns);
    var native = native_watcher.NativeWatcher.unavailable;
    defer native.deinit(io);
    var baseline: []watcher.Entry = &.{};
    var watch_root: std.Io.Dir = undefined;
    var watch_root_open = false;
    defer {
        if (watch_root_open) watch_root.close(io);
    }
    if (watch_target_count > 0) {
        watch_root = std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true }) catch |err| {
            zlog.err("watch scan failed: {s}", .{@errorName(err)});
            return error.WatchFailed;
        };
        watch_root_open = true;
        baseline = scanner.scan(io, baseline_arena.allocator(), watch_root) catch |err| {
            zlog.err("watch scan failed: {s}", .{@errorName(err)});
            return error.WatchFailed;
        };
        native = native_watcher.NativeWatcher.init(scanner_arena.allocator()) catch |err| blk: {
            zlog.warn("native watch unavailable ({s}), polling", .{@errorName(err)});
            break :blk native_watcher.NativeWatcher.unavailable;
        };
        syncNativeWatcher(io, &native, &scanner, baseline_arena.allocator());
    }

    var spawned: usize = 0;
    for (partition.services.items()) |index| {
        if (stop_requested.load(.acquire)) break;
        const node = &graph.nodes[index];
        node.state = .ready;
        const slot = &slots[spawned];
        spawnInto(slot, io, &scratch, parent_env, index, node.item.?) catch |err| {
            node.state = .failed;
            logService(.err, node.item.?, "failed to start: {s}", .{@errorName(err)});
            continue;
        };
        node.state = .running;
        logService(.info, node.item.?, "started", .{});
        startWaiter(io, slot);
        spawned += 1;
    }

    while (true) {
        if (stop_requested.load(.acquire)) break;
        for (slots[0..spawned]) |*slot| {
            if (slot.reaped or !slot.finished.load(.acquire)) continue;
            joinWaiter(slot);
            joinOutputThreads(slot);
            const node = &graph.nodes[slot.index];
            node.state = if (!slot.wait_failed and slot.term.success()) .succeeded else .failed;
            logTerm(slot.item, slot);
            slot.reaped = true;
        }
        var any_running = false;
        for (slots[0..spawned]) |*slot| {
            if (!slot.reaped) any_running = true;
        }
        if (watch_target_count == 0 and !any_running) break;

        if (watch_target_count > 0) {
            // Native events are the trigger; the scan below is ground
            // truth (it also catches dirs created before their watch
            // was registered). Without a native backend, scan every
            // iteration and let the loop-tail sleep set the cadence.
            const activity = native.waitForActivity(io, poll_interval_ns);
            if (native.available() and !activity) continue;
            _ = scan_arena.reset(.retain_capacity);
            const current = scanner.scan(io, scan_arena.allocator(), watch_root) catch |err| {
                zlog.err("watch scan failed: {s}", .{@errorName(err)});
                try std.Io.sleep(io, poll_interval, .awake);
                continue;
            };
            syncNativeWatcher(io, &native, &scanner, scan_arena.allocator());
            var changed: std.ArrayList([]const u8) = .empty;
            try watcher.collectChangedPaths(scan_arena.allocator(), baseline, current, &changed);
            if (changed.items.len > 0) {
                var affected: [root.MAX_CONFIG_ITEMS]bool = undefined;
                @memset(&affected, false);
                try markAffected(scan_arena.allocator(), watch_targets[0..watch_target_count], changed.items, &affected);
                _ = baseline_arena.reset(.retain_capacity);
                baseline = try watcher.copyEntries(baseline_arena.allocator(), current);

                var affected_indices: [root.MAX_CONFIG_ITEMS]usize = undefined;
                var affected_count: usize = 0;
                for (affected, 0..) |is_affected, index| {
                    if (is_affected) {
                        affected_indices[affected_count] = index;
                        affected_count += 1;
                    }
                }
                if (affected_count > 0) {
                    var closure: [root.MAX_CONFIG_ITEMS]usize = undefined;
                    const closure_count = root.graph.prerequisiteClosure(graph, order, affected_indices[0..affected_count], &closure);
                    var stopped = false;
                    var prereq_failed = false;
                    for (closure[0..closure_count]) |prereq_index| {
                        const was_stopped = runPrerequisite(io, &scratch, parent_env, graph, prereq_index) catch {
                            prereq_failed = true;
                            break;
                        };
                        if (was_stopped) {
                            stopped = true;
                            break;
                        }
                    }
                    if (stopped) break;
                    if (prereq_failed) {
                        zlog.err("watch-triggered prerequisite run failed", .{});
                    } else {
                        for (order) |index| {
                            if (!affected[index]) continue;
                            if (stop_requested.load(.acquire)) {
                                stopped = true;
                                break;
                            }
                            var slot: *ChildSlot = undefined;
                            if (findSlot(slots[0..spawned], index)) |found| {
                                slot = found;
                            } else {
                                slot = &slots[spawned];
                                spawned += 1;
                            }
                            terminateSlot(slot);
                            const node = &graph.nodes[index];
                            node.state = .ready;
                            spawnInto(slot, io, &scratch, parent_env, index, node.item.?) catch |err| {
                                node.state = .failed;
                                slot.reaped = true;
                                logService(.err, node.item.?, "failed to start: {s}", .{@errorName(err)});
                                continue;
                            };
                            node.state = .running;
                            logService(.info, node.item.?, "started", .{});
                            startWaiter(io, slot);
                        }
                        if (stopped) break;
                    }
                }
            }
        }
        if (!native.available()) try std.Io.sleep(io, poll_interval, .awake);
    }

    if (stop_requested.load(.acquire)) {
        for (slots[0..spawned]) |*slot| {
            if (slot.reaped) continue;
            terminateSlot(slot);
            graph.nodes[slot.index].state = .pending;
            slot.reaped = true;
        }
    }
}

test "parseRgb parses hex service colors" {
    try std.testing.expectEqual([3]u8{ 116, 172, 223 }, parseRgb("#74ACDF").?);
    try std.testing.expectEqual(@as(?[3]u8, null), parseRgb("74ACDF"));
    try std.testing.expectEqual(@as(?[3]u8, null), parseRgb("#bad"));
    try std.testing.expectEqual(@as(?[3]u8, null), parseRgb("#GGGGGG"));
}

test "serviceColor falls back to cyan without a valid color" {
    var buffer: [32]u8 = undefined;
    const plain = root.ConfigItem{ .name = "x", .command = .{ .string = "echo" } };
    try std.testing.expectEqualStrings("\x1b[36m", serviceColor(&plain, &buffer));
    const colored = root.ConfigItem{ .name = "x", .command = .{ .string = "echo" }, .color = "#74ACDF" };
    try std.testing.expectEqualStrings("\x1b[38;2;116;172;223m", serviceColor(&colored, &buffer));
}
