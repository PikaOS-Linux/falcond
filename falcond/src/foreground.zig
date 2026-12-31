//! The socket a compositor names the fullscreen program in front on: a datagram holding its pid as
//! a native 32-bit number, 0 for none. Its video memory is then protected without a profile.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const log = std.log.scoped(.foreground);

pub const socket_path: []const u8 = @import("build_options").foreground_socket;

const Credentials = extern struct { pid: i32, uid: u32, gid: u32 };
const control_len = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr) + @sizeOf(Credentials), @alignOf(usize));

/// What a session asks for. `uid` comes from the kernel, the pid only from the sender.
pub const Request = struct { pid: u32, uid: u32 };

pub fn listen(path: []const u8) ?posix.fd_t {
    return open(path) catch |err| {
        log.warn("no compositor can name the program in front, {s}: {}", .{ path, err });
        return null;
    };
}

fn open(path: []const u8) !posix.fd_t {
    var addr = linux.sockaddr.un{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);

    const raw = posix.system.socket(posix.AF.UNIX, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
    if (raw < 0) return error.SocketFailed;
    const fd: posix.fd_t = @intCast(raw);
    errdefer _ = posix.system.close(fd);

    const on: c_int = 1;
    try posix.setsockopt(fd, posix.SOL.SOCKET, linux.SO.PASSCRED, std.mem.asBytes(&on));
    _ = posix.system.unlink(@ptrCast(&addr.path));
    if (posix.system.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)) != 0) return error.BindFailed;
    // Every session may write; who does is checked with each request.
    if (posix.system.chmod(@ptrCast(&addr.path), 0o666) != 0) return error.ChmodFailed;
    return fd;
}

/// The next request, or null once none is left. A malformed one is skipped.
pub fn next(fd: posix.fd_t) ?Request {
    while (true) {
        var pid: u32 = 0;
        var control: [control_len]u8 align(@alignOf(linux.cmsghdr)) = undefined;
        var iov = [1]posix.iovec{.{ .base = std.mem.asBytes(&pid), .len = @sizeOf(u32) }};
        var msg = std.mem.zeroes(posix.msghdr);
        msg.iov = &iov;
        msg.iovlen = 1;
        msg.control = &control;
        msg.controllen = control.len;
        const n = posix.system.recvmsg(fd, &msg, 0);
        if (n < 0) return null;
        if (n != @sizeOf(u32) or msg.controllen < @sizeOf(linux.cmsghdr) + @sizeOf(Credentials)) continue;
        const header: *const linux.cmsghdr = @ptrCast(&control);
        if (header.level != posix.SOL.SOCKET or header.type != linux.SCM.CREDENTIALS) continue;
        const sender = std.mem.bytesToValue(Credentials, control[@sizeOf(linux.cmsghdr)..][0..@sizeOf(Credentials)]);
        return .{ .pid = pid, .uid = sender.uid };
    }
}

test "a request carries the pid sent and the sender's own user" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/fg", .{&tmp.sub_path});
    const fd = try open(path);
    defer _ = posix.system.close(fd);
    try std.testing.expectEqual(@as(?Request, null), next(fd));

    var addr = linux.sockaddr.un{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const raw = posix.system.socket(posix.AF.UNIX, posix.SOCK.DGRAM, 0);
    const sender: posix.fd_t = @intCast(raw);
    defer _ = posix.system.close(sender);
    for ([_][]const u8{ "xy", std.mem.asBytes(&@as(u32, 4321)) }) |bytes| {
        try std.testing.expectEqual(@as(isize, @intCast(bytes.len)), posix.system.sendto(sender, bytes.ptr, bytes.len, 0, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
    }
    try std.testing.expectEqual(Request{ .pid = 4321, .uid = linux.getuid() }, next(fd).?);
    try std.testing.expectEqual(@as(?Request, null), next(fd));
}
