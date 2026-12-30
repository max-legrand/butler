//! Kernel-backed directory watches: kqueue on BSD/macOS, inotify on
//! Linux, polling fallback elsewhere.
//!
//! This is only a trigger, never the source of truth. The runner still
//! diffs full Scanner snapshots on activity, so missed/coalesced events
//! (new dirs racing watch registration, overflowing queues) self-heal
//! on the next scan. If any directory cannot be watched, sync() fails
//! and the caller disables this backend and polls instead: an
//! unwatched subtree would silently miss changes, which is worse than
//! polling.
//!
//! Watchexec was considered: the CLI (2.5.1) offers --only-emit-events
//! and the ecosystem has libwatchexec (C API), but using it means an
//! unpinned runtime binary dependency or a Rust staticlib in a Zig
//! build. The std.c surface needed here is small, so hand-roll it.

const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

const is_kqueue_os = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .driverkit,
    .freebsd, .openbsd, .netbsd, .dragonfly => true,
    else => false,
};
const is_linux_os = builtin.os.tag == .linux;

const debounce_quiet_ns: i64 = 25 * std.time.ns_per_ms;
const debounce_max_rounds: usize = 10;

fn timespecFromNs(timeout_ns: i64) std.c.timespec {
    const sec: i64 = @divFloor(timeout_ns, std.time.ns_per_s);
    const nsec: i64 = @mod(timeout_ns, std.time.ns_per_s);
    return .{ .sec = @intCast(sec), .nsec = @intCast(nsec) };
}

const KqueueImpl = struct {
    allocator: std.mem.Allocator,
    fd: c_int = -1,
    // rel path ("" = root) -> open dir being watched, plus candidate
    // files watched directly (see module doc: content edits to an
    // existing file fire on the file vnode, not the parent dir).
    dirs: std.StringHashMap(Io.Dir),
    files: std.StringHashMap(Io.File),

    fn init(allocator: std.mem.Allocator) !KqueueImpl {
        const fd = std.c.kqueue();
        if (fd < 0) return error.NativeWatchUnavailable;
        return .{
            .allocator = allocator,
            .fd = fd,
            .dirs = std.StringHashMap(Io.Dir).init(allocator),
            .files = std.StringHashMap(Io.File).init(allocator),
        };
    }

    fn deinit(self: *KqueueImpl, io: Io) void {
        var dit = self.dirs.valueIterator();
        while (dit.next()) |dir| dir.close(io);
        self.dirs.deinit();
        var fit = self.files.valueIterator();
        while (fit.next()) |file| file.close(io);
        self.files.deinit();
        if (self.fd >= 0) {
            var fd_file: Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = true } };
            fd_file.close(io);
        }
        self.fd = -1;
    }

    fn register(self: *KqueueImpl, fd: std.posix.fd_t) !void {
        const change = std.c.Kevent{
            .ident = @intCast(fd),
            .filter = @intCast(std.c.EVFILT.VNODE),
            .flags = std.c.EV.ADD | std.c.EV.CLEAR,
            .fflags = std.c.NOTE.WRITE | std.c.NOTE.EXTEND | std.c.NOTE.DELETE |
                std.c.NOTE.RENAME | std.c.NOTE.ATTRIB | std.c.NOTE.REVOKE | std.c.NOTE.LINK,
            .data = 0,
            .udata = 0,
        };
        const rc = std.c.kevent(self.fd, &.{change}, 1, &.{}, 0, null);
        if (std.posix.errno(rc) != .SUCCESS) return error.NativeWatchFailed;
    }

    fn unregister(self: *KqueueImpl, fd: std.posix.fd_t) void {
        const change = std.c.Kevent{
            .ident = @intCast(fd),
            .filter = @intCast(std.c.EVFILT.VNODE),
            .flags = std.c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        _ = std.c.kevent(self.fd, &.{change}, 1, &.{}, 0, null);
    }

    fn sync(self: *KqueueImpl, io: Io, desired_dirs: []const []const u8, desired_files: []const []const u8) !void {
        // Remove watches for dirs the scanner no longer sees.
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);
        var keys = self.dirs.keyIterator();
        while (keys.next()) |key| {
            var wanted = false;
            for (desired_dirs) |path| {
                if (std.mem.eql(u8, key.*, path)) {
                    wanted = true;
                    break;
                }
            }
            if (!wanted) try stale.append(self.allocator, key.*);
        }
        for (stale.items) |path| {
            const dir = self.dirs.get(path).?;
            self.unregister(dir.handle);
            dir.close(io);
            _ = self.dirs.remove(path);
        }

        for (desired_dirs) |path| {
            if (self.dirs.contains(path)) continue;
            const open_path = if (path.len == 0) "." else path;
            var dir = std.Io.Dir.cwd().openDir(io, open_path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => continue, // raced a delete; next scan reconciles
                else => return err,
            };
            errdefer dir.close(io);
            try self.register(dir.handle);
            const key = try self.allocator.dupe(u8, path);
            try self.dirs.put(key, dir);
        }

        // Candidate files, watched directly (see struct comment).
        stale.clearRetainingCapacity();
        var fkeys = self.files.keyIterator();
        while (fkeys.next()) |key| {
            var wanted = false;
            for (desired_files) |path| {
                if (std.mem.eql(u8, key.*, path)) {
                    wanted = true;
                    break;
                }
            }
            if (!wanted) try stale.append(self.allocator, key.*);
        }
        for (stale.items) |path| {
            const file = self.files.get(path).?;
            self.unregister(file.handle);
            file.close(io);
            _ = self.files.remove(path);
        }
        for (desired_files) |path| {
            if (self.files.contains(path)) continue;
            var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            errdefer file.close(io);
            try self.register(file.handle);
            const key = try self.allocator.dupe(u8, path);
            try self.files.put(key, file);
        }

        // Zero watches with work wanted means every open raced a
        // delete or paths are wrong: fail so the caller polls.
        if (desired_dirs.len + desired_files.len > 0 and self.dirs.count() + self.files.count() == 0) return error.NativeWatchFailed;
    }

    fn wait(self: *KqueueImpl, _: Io, timeout_ns: i64) bool {
        var events: [64]std.c.Kevent = undefined;
        const timeout = timespecFromNs(timeout_ns);
        while (true) {
            const rc = std.c.kevent(self.fd, &.{}, 0, &events, events.len, &timeout);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return rc > 0,
                .INTR => continue,
                else => return true, // fail safe: treat errors as activity, force a scan
            }
        }
    }
};

const InotifyImpl = struct {
    allocator: std.mem.Allocator,
    fd: c_int = -1,
    // rel path ("" = root) -> wd, and wd -> rel path
    by_path: std.StringHashMap(c_int),
    by_wd: std.AutoHashMap(c_int, []const u8),

    const mask: u32 = std.os.linux.IN.MODIFY | std.os.linux.IN.ATTRIB |
        std.os.linux.IN.CLOSE_WRITE | std.os.linux.IN.MOVED_FROM |
        std.os.linux.IN.MOVED_TO | std.os.linux.IN.CREATE |
        std.os.linux.IN.DELETE | std.os.linux.IN.DELETE_SELF |
        std.os.linux.IN.MOVE_SELF;

    fn init(allocator: std.mem.Allocator) !InotifyImpl {
        const flags: c_uint = std.os.linux.IN.NONBLOCK | std.os.linux.IN.CLOEXEC;
        const fd = std.c.inotify_init1(flags);
        if (fd < 0) return error.NativeWatchUnavailable;
        return .{
            .allocator = allocator,
            .fd = fd,
            .by_path = std.StringHashMap(c_int).init(allocator),
            .by_wd = std.AutoHashMap(c_int, []const u8).init(allocator),
        };
    }

    fn deinit(self: *InotifyImpl, io: Io) void {
        if (self.fd >= 0) {
            var fd_file: Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = true } };
            fd_file.close(io);
        }
        self.fd = -1;
        self.by_path.deinit();
        self.by_wd.deinit();
    }

    fn sync(self: *InotifyImpl, _: Io, desired_dirs: []const []const u8, desired_files: []const []const u8) !void {
        var stale: std.ArrayList([]const u8) = .empty;
        defer stale.deinit(self.allocator);
        var keys = self.by_path.keyIterator();
        while (keys.next()) |key| {
            var wanted = false;
            for (desired_dirs) |path| {
                if (std.mem.eql(u8, key.*, path)) {
                    wanted = true;
                    break;
                }
            }
            if (!wanted) {
                for (desired_files) |path| {
                    if (std.mem.eql(u8, key.*, path)) {
                        wanted = true;
                        break;
                    }
                }
            }
            if (!wanted) try stale.append(self.allocator, key.*);
        }
        for (stale.items) |path| {
            const wd = self.by_path.get(path).?;
            _ = std.c.inotify_rm_watch(self.fd, wd);
            _ = self.by_wd.remove(wd);
            _ = self.by_path.remove(path);
        }

        // Dirs and candidate files share the wd maps (a path is one
        // or the other). File watches duplicate the parent dir watch's
        // modify events; drain+scan coalesces them harmlessly.
        for (desired_dirs) |path| try self.addWatch(path);
        for (desired_files) |path| try self.addWatch(path);
        if (desired_dirs.len + desired_files.len > 0 and self.by_path.count() == 0) return error.NativeWatchFailed;
    }

    fn addWatch(self: *InotifyImpl, path: []const u8) !void {
        if (self.by_path.contains(path)) return;
        const open_path = if (path.len == 0) "." else path;
        const terminated = try self.allocator.dupeSentinel(u8, open_path, 0);
        defer self.allocator.free(terminated);
        const wd = std.c.inotify_add_watch(self.fd, terminated.ptr, mask);
        if (wd < 0) {
            // A vanished path races the scan; the next sync retries.
            // Any other failure disables the backend in the caller.
            if (std.posix.errno(wd) == .NOENT) return;
            return error.NativeWatchFailed;
        }
        const key = try self.allocator.dupe(u8, path);
        try self.by_path.put(key, wd);
        try self.by_wd.put(wd, key);
    }

    fn wait(self: *InotifyImpl, _: Io, timeout_ns: i64) bool {
        const POLLIN: i16 = 0x001;
        var fds = [_]std.c.pollfd{.{
            .fd = self.fd,
            .events = POLLIN,
            .revents = 0,
        }};
        const timeout_ms: c_int = @intCast(@divFloor(timeout_ns, std.time.ns_per_ms));
        while (true) {
            const rc = std.c.poll(&fds, 1, timeout_ms);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    drain(self.fd);
                    return true;
                },
                .INTR => continue,
                else => return true, // fail safe: force a scan
            }
        }
    }

    fn drain(fd: c_int) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            _ = std.posix.read(fd, &buf) catch return;
        }
    }
};

const PollImpl = struct {
    fn deinit(_: *PollImpl, _: Io) void {}
    fn sync(_: *PollImpl, _: Io, _: []const []const u8, _: []const []const u8) !void {}
    fn wait(_: *PollImpl, io: Io, timeout_ns: i64) bool {
        std.Io.sleep(io, std.Io.Duration.fromNanoseconds(@intCast(timeout_ns)), .awake) catch return true;
        return true;
    }
};

const NativeImpl = if (is_kqueue_os) KqueueImpl else if (is_linux_os) InotifyImpl else PollImpl;

pub const NativeWatcher = struct {
    inner: union(enum) { native: NativeImpl, poll: PollImpl },
    available_flag: bool,

    pub fn init(allocator: std.mem.Allocator) !NativeWatcher {
        if (!is_kqueue_os and !is_linux_os) return .{ .inner = .{ .poll = .{} }, .available_flag = false };
        // Impl.init only fails with NativeWatchUnavailable (kernel fd
        // exhaustion); the caller polls in that case.
        const impl = NativeImpl.init(allocator) catch return .{ .inner = .{ .poll = .{} }, .available_flag = false };
        return .{ .inner = .{ .native = impl }, .available_flag = true };
    }

    /// Polling-fallback watcher, for when init failed.
    pub const unavailable: NativeWatcher = .{ .inner = .{ .poll = .{} }, .available_flag = false };

    pub fn deinit(self: *NativeWatcher, io: Io) void {
        switch (self.inner) {
            .native => |*impl| impl.deinit(io),
            .poll => |*impl| impl.deinit(io),
        }
        self.available_flag = false;
    }

    pub fn available(self: *const NativeWatcher) bool {
        return self.available_flag;
    }

    /// Disable permanently (e.g. after a sync failure); caller polls.
    /// Closes watches now so fds do not linger until runner shutdown.
    pub fn disable(self: *NativeWatcher, io: Io) void {
        if (!self.available_flag) return;
        self.available_flag = false;
        switch (self.inner) {
            .native => |*impl| impl.deinit(io),
            .poll => {},
        }
        self.inner = .{ .poll = .{} };
    }

    /// Reconcile watches against the scanner's current directory and
    /// candidate-file sets. Paths are relative to the process cwd
    /// ("" means the root itself), matching Scanner output at ".".
    pub fn sync(self: *NativeWatcher, io: Io, desired_dirs: []const []const u8, desired_files: []const []const u8) !void {
        switch (self.inner) {
            .native => |*impl| try impl.sync(io, desired_dirs, desired_files),
            .poll => |*impl| try impl.sync(io, desired_dirs, desired_files),
        }
    }

    fn waitOnce(self: *NativeWatcher, io: Io, timeout_ns: i64) bool {
        return switch (self.inner) {
            .native => |*impl| impl.wait(io, timeout_ns),
            .poll => |*impl| impl.wait(io, timeout_ns),
        };
    }

    /// Blocks up to timeout_ns for activity, then debounces: keeps
    /// draining quiet windows (bounded) so a burst of writes from one
    /// build becomes one scan, not one per write.
    pub fn waitForActivity(self: *NativeWatcher, io: Io, timeout_ns: i64) bool {
        if (!self.waitOnce(io, timeout_ns)) return false;
        if (!self.available_flag) return true;
        var rounds: usize = 0;
        while (rounds < debounce_max_rounds) : (rounds += 1) {
            if (!self.waitOnce(io, debounce_quiet_ns)) break;
        }
        return true;
    }
};

test "native watcher reports activity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "v1" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var watcher = try NativeWatcher.init(arena.allocator());
    defer watcher.deinit(io);
    if (!watcher.available()) return; // unsupported platform: polling fallback

    // sub_path alone is just the random component; the dir lives
    // under .zig-cache/tmp/ and sync() opens paths relative to cwd.
    const root_rel = try arena.allocator().print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    const src_rel = try arena.allocator().print(".zig-cache/tmp/{s}/src", .{tmp.sub_path});
    const file_rel = try arena.allocator().print(".zig-cache/tmp/{s}/src/main.zig", .{tmp.sub_path});
    try watcher.sync(io, &.{ root_rel, src_rel }, &.{file_rel});

    // Idle: no spurious activity within a short window.
    try std.testing.expect(!watcher.waitForActivity(io, 50 * std.time.ns_per_ms));

    // Content edit to an existing candidate file. This is the case a
    // directory-only kqueue watch misses (event fires on the file
    // vnode), so candidate files are watched directly.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "v2 longer" });
    try std.testing.expect(watcher.waitForActivity(io, 2 * std.time.ns_per_s));

    // Creating a new file in a watched dir also reports activity.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/new.zig", .data = "hello" });
    try std.testing.expect(watcher.waitForActivity(io, 2 * std.time.ns_per_s));
}

test "native watcher unavailable falls back to polling semantics" {
    const io = std.testing.io;
    var watcher = NativeWatcher.unavailable;
    try std.testing.expect(!watcher.available());
    // waitForActivity still blocks briefly and reports activity so the
    // caller's poll loop keeps its cadence.
    try std.testing.expect(watcher.waitForActivity(io, 1 * std.time.ns_per_ms));
}
