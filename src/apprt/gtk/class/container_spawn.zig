const std = @import("std");
const compat_fd = @import("../../../lib/compat/fd.zig");
const Command = @import("../../../config/command.zig").Command;

/// Build the argv the agent runs inside a container, honoring the
/// configured `command` the same way a host tab does: a shell command
/// runs through the container's `/bin/sh -c`, a `direct:` command runs
/// as-is. With no command configured, `fallback_shell` runs.
///
/// The returned slice borrows its strings from `command` and
/// `fallback_shell`; the caller frees only the slice itself.
pub fn containerArgv(
    alloc: std.mem.Allocator,
    command: ?Command,
    fallback_shell: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    const cmd = command orelse {
        return try alloc.dupe([]const u8, &.{fallback_shell});
    };

    switch (cmd) {
        .shell => |v| {
            return try alloc.dupe([]const u8, &.{ "/bin/sh", "-c", v });
        },
        .direct => |args| {
            const argv = try alloc.alloc([]const u8, args.len);
            for (args, argv) |src, *dst| {
                dst.* = src;
            }

            return argv;
        },
    }
}

test "containerArgv: no command falls back to the shell" {
    const alloc = std.testing.allocator;
    const argv = try containerArgv(alloc, null, "/bin/bash");
    defer alloc.free(argv);

    try std.testing.expectEqual(@as(usize, 1), argv.len);
    try std.testing.expectEqualStrings("/bin/bash", argv[0]);
}

test "containerArgv: shell command runs through /bin/sh -c" {
    const alloc = std.testing.allocator;
    const value = "sh -c 'if [ -x /usr/bin/zsh ]; then exec /usr/bin/zsh; else exec /usr/bin/bash; fi'";
    const argv = try containerArgv(alloc, .{ .shell = value }, "/bin/bash");
    defer alloc.free(argv);

    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("/bin/sh", argv[0]);
    try std.testing.expectEqualStrings("-c", argv[1]);
    try std.testing.expectEqualStrings(value, argv[2]);
}

test "containerArgv: direct command runs as-is" {
    const alloc = std.testing.allocator;
    const args = [_][:0]const u8{ "/usr/bin/zsh", "-l" };
    const argv = try containerArgv(alloc, .{ .direct = &args }, "/bin/bash");
    defer alloc.free(argv);

    try std.testing.expectEqual(@as(usize, 2), argv.len);
    try std.testing.expectEqualStrings("/usr/bin/zsh", argv[0]);
    try std.testing.expectEqualStrings("-l", argv[1]);
}

/// Transaction representing an in-flight container spawn handoff.
///
/// Encapsulates the allocated PTY master descriptor, metadata (title and icon),
/// and a unique handoff token. Ownership of the master_fd is transferred exactly
/// once to the matching Surface. If tab/surface creation fails, or the transaction
/// is cancelled or dropped during application disposal, deinit() ensures the
/// master PTY descriptor is closed and metadata strings freed without leaking.
pub const PendingContainerSpawn = struct {
    token: u64,
    master_fd: c_int,
    title: ?[:0]const u8 = null,
    icon: ?[:0]const u8 = null,

    pub fn init(
        token: u64,
        master_fd: c_int,
        title: ?[:0]const u8,
        icon: ?[:0]const u8,
    ) PendingContainerSpawn {
        return .{
            .token = token,
            .master_fd = master_fd,
            .title = title,
            .icon = icon,
        };
    }

    /// Releases any resources held by this pending spawn.
    /// Closes the master_fd if it has not yet been taken, and frees title and icon.
    pub fn deinit(self: *PendingContainerSpawn, alloc: std.mem.Allocator) void {
        if (self.master_fd >= 0) {
            compat_fd.close(self.master_fd);
            self.master_fd = -1;
        }
        if (self.title) |t| {
            alloc.free(t);
            self.title = null;
        }
        if (self.icon) |i| {
            alloc.free(i);
            self.icon = null;
        }
        self.* = undefined;
    }

    /// Transfer ownership of the master_fd. The descriptor is returned and
    /// set to -1 in the transaction so that subsequent deinit() calls will not close it.
    pub fn takeMasterFd(self: *PendingContainerSpawn) ?c_int {
        if (self.master_fd < 0) return null;
        const fd = self.master_fd;
        self.master_fd = -1;
        return fd;
    }
};

test "PendingContainerSpawn: takeMasterFd transfers ownership once" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const dummy_fd: c_int = 42;
    const title_copy = try alloc.dupeZ(u8, "fedora-toolbox");
    const icon_copy = try alloc.dupeZ(u8, "container-toolbox-symbolic");

    var spawn = PendingContainerSpawn.init(1001, dummy_fd, title_copy, icon_copy);
    try testing.expectEqual(@as(u64, 1001), spawn.token);
    try testing.expectEqual(@as(?c_int, 42), spawn.takeMasterFd());
    try testing.expectEqual(@as(?c_int, null), spawn.takeMasterFd());
    try testing.expectEqual(@as(c_int, -1), spawn.master_fd);

    // deinit should free strings and not crash or close master_fd because master_fd < 0
    spawn.deinit(alloc);
}

test "PendingContainerSpawn: deinit cleans up untaken fd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // Create a real pipe to test that deinit closes the untaken fd
    const pipe_fds = try compat_fd.pipe();
    const read_fd = pipe_fds[0];
    const write_fd = pipe_fds[1];
    defer compat_fd.close(read_fd);

    const title_copy = try alloc.dupeZ(u8, "ubuntu-lts");
    var spawn = PendingContainerSpawn.init(2002, write_fd, title_copy, null);
    try testing.expectEqual(@as(c_int, write_fd), spawn.master_fd);

    // deinit should close write_fd
    spawn.deinit(alloc);

    // Reading from read_fd should now return 0 (EOF) since write_fd was closed
    var buf: [1]u8 = undefined;
    const bytes_read = try std.posix.read(read_fd, &buf);
    try testing.expectEqual(@as(usize, 0), bytes_read);
}

/// The single in-flight container spawn, handed off in two parts: the
/// surface takes the master fd (on its first resize) and the window takes
/// the title/icon. Either may go first; whoever goes last frees the slot.
pub const ContainerSpawnStore = struct {
    pending: ?PendingContainerSpawn = null,
    next_token: u64 = 1,

    pub const Metadata = struct {
        title: ?[:0]const u8 = null,
        icon: ?[:0]const u8 = null,
    };

    pub fn allocToken(self: *ContainerSpawnStore) u64 {
        const token = self.next_token;
        self.next_token +%= 1;

        if (self.next_token == 0) {
            self.next_token = 1;
        }

        return token;
    }

    /// Replaces (and frees) any older pending spawn.
    pub fn set(self: *ContainerSpawnStore, alloc: std.mem.Allocator, spawn: PendingContainerSpawn) void {
        self.deinit(alloc);
        self.pending = spawn;
    }

    pub fn takeMasterFd(self: *ContainerSpawnStore, alloc: std.mem.Allocator, token: u64) ?c_int {
        const spawn = self.match(token) orelse return null;
        const fd = spawn.takeMasterFd();

        if (spawn.title == null and spawn.icon == null) {
            self.deinit(alloc);
        }

        return fd;
    }

    /// Caller owns the returned strings.
    pub fn takeMetadata(self: *ContainerSpawnStore, alloc: std.mem.Allocator, token: u64) ?Metadata {
        const spawn = self.match(token) orelse return null;
        const meta: Metadata = .{ .title = spawn.title, .icon = spawn.icon };
        spawn.title = null;
        spawn.icon = null;

        if (spawn.master_fd < 0) {
            self.deinit(alloc);
        }

        return meta;
    }

    pub fn abort(self: *ContainerSpawnStore, alloc: std.mem.Allocator, token: u64) void {
        if (self.match(token) != null) {
            self.deinit(alloc);
        }
    }

    pub fn deinit(self: *ContainerSpawnStore, alloc: std.mem.Allocator) void {
        if (self.pending) |*spawn| {
            spawn.deinit(alloc);
            self.pending = null;
        }
    }

    fn match(self: *ContainerSpawnStore, token: u64) ?*PendingContainerSpawn {
        if (self.pending) |*spawn| {
            if (spawn.token == token) {
                return spawn;
            }
        }

        return null;
    }
};

fn testSpawn(alloc: std.mem.Allocator, token: u64, fd: c_int) !PendingContainerSpawn {
    return .init(token, fd, try alloc.dupeZ(u8, "alpine-dev"), try alloc.dupeZ(u8, "container-generic-symbolic"));
}

fn freeMeta(alloc: std.mem.Allocator, meta: ContainerSpawnStore.Metadata) void {
    if (meta.title) |t| {
        alloc.free(t);
    }

    if (meta.icon) |i| {
        alloc.free(i);
    }
}

test "ContainerSpawnStore: wrong token is rejected and consumes nothing" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var store: ContainerSpawnStore = .{};
    defer store.deinit(alloc);

    const fds = try compat_fd.pipe();
    defer compat_fd.close(fds[0]);
    const token = store.allocToken();
    store.set(alloc, try testSpawn(alloc, token, fds[1]));

    try testing.expectEqual(@as(?c_int, null), store.takeMasterFd(alloc, 999));
    try testing.expect(store.takeMetadata(alloc, 999) == null);
    try testing.expect(store.pending != null);
}

test "ContainerSpawnStore: fd first, then metadata frees the slot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var store: ContainerSpawnStore = .{};
    defer store.deinit(alloc);

    const fds = try compat_fd.pipe();
    defer compat_fd.close(fds[0]);
    const token = store.allocToken();
    store.set(alloc, try testSpawn(alloc, token, fds[1]));

    const fd = store.takeMasterFd(alloc, token);
    try testing.expectEqual(@as(?c_int, fds[1]), fd);
    defer compat_fd.close(fds[1]);
    try testing.expectEqual(@as(?c_int, null), store.takeMasterFd(alloc, token));

    const meta = store.takeMetadata(alloc, token).?;
    defer freeMeta(alloc, meta);
    try testing.expectEqualStrings("alpine-dev", meta.title.?);
    try testing.expect(store.pending == null);
}

test "ContainerSpawnStore: metadata first keeps the fd open for the surface" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var store: ContainerSpawnStore = .{};
    defer store.deinit(alloc);

    const fds = try compat_fd.pipe();
    defer compat_fd.close(fds[0]);
    const token = store.allocToken();
    store.set(alloc, try testSpawn(alloc, token, fds[1]));

    const meta = store.takeMetadata(alloc, token).?;
    defer freeMeta(alloc, meta);
    try testing.expect(store.pending != null);

    const fd = store.takeMasterFd(alloc, token).?;
    defer compat_fd.close(fd);
    try testing.expect(store.pending == null);

    // The fd must still be open: writing to it succeeds.
    try testing.expectEqual(@as(isize, 1), std.c.write(fd, "x", 1));
}

test "PendingContainerSpawn: pre-handoff abort cleans up pipe" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const pipe_fds = try compat_fd.pipe();
    const read_fd = pipe_fds[0];
    const write_fd = pipe_fds[1];
    defer compat_fd.close(read_fd);

    var spawn = PendingContainerSpawn.init(42, write_fd, try alloc.dupeZ(u8, "test-abort"), null);
    // Simulating pre-handoff error path: spawn.deinit() is called
    spawn.deinit(alloc);

    // write_fd should be closed, reading read_fd returns EOF
    var buf: [1]u8 = undefined;
    const bytes_read = try std.posix.read(read_fd, &buf);
    try testing.expectEqual(@as(usize, 0), bytes_read);
}
