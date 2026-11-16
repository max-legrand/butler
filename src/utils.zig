const std = @import("std");

pub fn BoundedList(comptime T: type, comptime cap: usize) type {
    return struct {
        buf: [cap]T = undefined,
        len: usize = 0,

        pub fn items(self: *const @This()) []const T {
            return self.buf[0..self.len];
        }

        pub fn append(self: *@This(), item: T) !void {
            if (self.len >= cap) return error.ListIsFull;
            self.buf[self.len] = item;
            self.len += 1;
        }
    };
}
