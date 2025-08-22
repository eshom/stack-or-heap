const std = @import("std");

pub const Space = enum {
    stack,
    heap,
    heap_anon,
    file,
    other,
};

pub const AddrSpace = struct {
    pid: i32,
    buf: []u8,
    range: std.ArrayList(AddrRange),
    kind: std.ArrayList(Space),

    fn parse(self: *AddrSpace, gpa: std.mem.Allocator) !void {
        self.range.clearRetainingCapacity();
        self.kind.clearRetainingCapacity();

        const proc_maps_path = try std.fmt.allocPrint(gpa, "/proc/{d}/maps", .{self.pid});
        defer gpa.free(proc_maps_path);

        const maps = try std.fs.openFileAbsolute(
            proc_maps_path,
            .{ .mode = .read_only },
        );
        defer maps.close();

        var reader_imp = maps.reader(self.buf);
        const reader = &reader_imp.interface;

        while (true) {
            const line = reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };

            var it = std.mem.tokenizeScalar(u8, line, ' ');

            const range = it.next();
            _ = it.next(); // perms
            _ = it.next(); // offset
            _ = it.next(); // dev
            const inode = it.next();
            const pathname = it.next();

            const file_backed = if (inode) |id| id[0] != '0' else false;

            if (range) |rg| {
                var rit = std.mem.tokenizeScalar(u8, rg, '-');
                const start_str = rit.next().?;
                const end_str = rit.next().?;

                const start = try std.fmt.parseInt(usize, start_str, 16);
                const end = try std.fmt.parseInt(usize, end_str, 16);
                try self.range.append(gpa, .{ .start = start, .end = end });
            } else {
                unreachable;
            }

            if (pathname) |name| {
                const kind: Space = blk: {
                    if (std.mem.eql(u8, "[stack]", name)) {
                        break :blk .stack;
                    } else if (std.mem.eql(u8, "[heap]", name)) {
                        break :blk .heap;
                    } else if (file_backed) {
                        break :blk .file;
                    } else {
                        break :blk .other;
                    }
                };
                try self.kind.append(gpa, kind);
            } else {
                try self.kind.append(gpa, .heap_anon);
            }
        }
    }

    pub fn init(gpa: std.mem.Allocator, buf: []u8, pid: i32) !*AddrSpace {
        const out = try gpa.create(AddrSpace);
        errdefer gpa.destroy(out);

        out.pid = pid;
        out.buf = buf;

        out.*.range = try .initCapacity(gpa, 30);
        errdefer out.range.deinit(gpa);

        out.kind = try .initCapacity(gpa, 30);
        errdefer out.kind.deinit(gpa);

        try out.parse(gpa);

        return out;
    }

    pub fn deinit(self: *AddrSpace, gpa: std.mem.Allocator) void {
        self.kind.deinit(gpa);
        self.range.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn format(self: *AddrSpace, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.kind.items, self.range.items) |k, r| {
            try w.print("{t:<9}: {f}\n", .{ k, r });
        }
    }

    pub fn where(self: *AddrSpace, ptr: *const anyopaque) ?Space {
        const addr = @intFromPtr(ptr);

        for (self.kind.items, self.range.items) |k, r| {
            if (addr >= r.start and addr < r.end) {
                return k;
            }
        } else {
            return null;
        }
    }

    pub fn update(self: *AddrSpace, gpa: std.mem.Allocator) !void {
        try self.parse(gpa);
    }

    pub fn whereUpdate(self: *AddrSpace, gpa: std.mem.Allocator, ptr: *const anyopaque) !?Space {
        return self.where(ptr) orelse {
            try self.update(gpa);
            return self.where(ptr);
        };
    }
};

const foo = struct {
    var bar: i32 = 5;
};

pub const AddrRange = struct {
    start: usize,
    end: usize,

    pub fn format(self: AddrRange, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{x:>16} - {x:>16}", .{ self.start, self.end });
    }
};

pub fn main() !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();

    var general_purpose_allocator: std.heap.GeneralPurposeAllocator(.{}) = .init;
    defer _ = general_purpose_allocator.deinit();

    // const gpa = arena.allocator();
    const gpa = std.heap.c_allocator;
    // const gpa = general_purpose_allocator.allocator();

    const x = try gpa.alloc(u64, 10);
    @memset(x, 0);
    defer gpa.free(x);

    const pid = std.os.linux.getpid();

    var buf: [1024]u8 = undefined;

    const spaces = try AddrSpace.init(gpa, &buf, pid);
    defer spaces.deinit(gpa);
    std.debug.print("{f}\n", .{spaces});

    const zoo = try std.heap.page_allocator.alloc(u8, 10);
    defer std.heap.page_allocator.free(zoo);

    std.debug.print("buf = {?t}\n", .{spaces.where(&buf)});
    std.debug.print("x = {?t}\n", .{spaces.where(x.ptr)});
    std.debug.print("bar = {?t}\n", .{spaces.where(&foo.bar)});
    std.debug.print("zoo = {?t}\n", .{try spaces.whereUpdate(gpa, zoo.ptr)});
}
