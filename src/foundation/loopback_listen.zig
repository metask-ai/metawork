//! A TCP listener on the loopback address that no other socket shares: an
//! engine, composed by Application.
//!
//! Zig 0.16's `IpAddress.listen` cannot give one. On Windows it binds
//! through AFD in a share mode that lets any later socket bind the same
//! address, so it never reports a port another program serves as in use,
//! and the two then share it. On POSIX it either leaves SO_REUSEADDR out,
//! and a port whose connections this side closed first cannot be bound
//! again while they wait in TIME_WAIT (about half a minute on macOS), or
//! sets it together with SO_REUSEPORT, which lets another socket bind the
//! same address.
//!
//! - Windows: Winsock with SO_EXCLUSIVEADDRUSE. A port any socket holds
//!   answers `AddressInUse`, and while this one listens no other socket
//!   binds it. The socket is an AFD endpoint: std accepts on it with any
//!   Io, and reads, writes and cancels what it accepted.
//! - POSIX: SO_REUSEADDR alone. TIME_WAIT no longer stands in the way, and
//!   without SO_REUSEPORT no other socket binds the address while this one
//!   listens.
//!
//! `AddressInUse` says only that the port is someone's; every other error
//! is a failure of this attempt. Close the listener with `close`, never
//! `Server.deinit`: Winsock closes its own sockets.

const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;

pub const Error = error{
    /// Another socket holds the port.
    AddressInUse,
    /// The system refused the port, as Windows does for the ranges it reserves.
    AccessDenied,
    AddressUnavailable,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    NetworkDown,
    Unexpected,
};

/// Listens on `127.0.0.1:port`, which must not be 0.
pub fn listen(port: u16, backlog: u31) Error!net.Server {
    std.debug.assert(port != 0);
    return .{
        .socket = .{
            .handle = try if (builtin.os.tag == .windows) listenWindows(port, backlog) else listenPosix(port, backlog),
            .address = .{ .ip4 = .loopback(port) },
        },
        .options = if (net.Server.AcceptOptions != void) .{ .mode = .stream, .protocol = .tcp } else {},
    };
}

/// Closes a listener `listen` opened. `io` is the one std accepts with.
pub fn close(server: *net.Server, io: std.Io) void {
    if (builtin.os.tag == .windows) {
        _ = winsock.closesocket(@intFromPtr(server.socket.handle));
        _ = winsock.WSACleanup();
        server.* = undefined;
    } else server.deinit(io);
}

const loopback_address: u32 = 0x7f00_0001;

fn listenPosix(port: u16, backlog: u31) Error!std.posix.fd_t {
    const posix = std.posix;
    const darwin = builtin.os.tag.isDarwin();
    const socket_type: u32 = posix.SOCK.STREAM | if (darwin) 0 else posix.SOCK.CLOEXEC;
    const opened = posix.system.socket(posix.AF.INET, socket_type, posix.IPPROTO.TCP);
    switch (posix.errno(opened)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
    const fd: posix.fd_t = @intCast(opened);
    errdefer _ = posix.system.close(fd);
    if (darwin) while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.Unexpected,
    };
    const on: c_int = 1;
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&on)) catch return error.Unexpected;
    var address: posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, loopback_address) };
    while (true) switch (posix.errno(posix.system.bind(fd, @ptrCast(&address), @sizeOf(posix.sockaddr.in)))) {
        .SUCCESS => break,
        .INTR => continue,
        .ADDRINUSE => return error.AddressInUse,
        .ACCES => return error.AccessDenied,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .NOMEM, .NOBUFS => return error.SystemResources,
        else => return error.Unexpected,
    };
    while (true) switch (posix.errno(posix.system.listen(fd, backlog))) {
        .SUCCESS => break,
        .INTR => continue,
        .ADDRINUSE => return error.AddressInUse,
        else => return error.Unexpected,
    };
    return fd;
}

/// The Winsock calls a listener takes, and nothing else.
const winsock = struct {
    const Socket = usize;
    const invalid: Socket = ~@as(Socket, 0);
    /// WSADATA, opaque here: Winsock fills it and nothing reads it.
    const Data = [512]u8;
    extern "ws2_32" fn WSAStartup(version: u16, data: *Data) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn WSASocketW(family: i32, kind: i32, protocol: i32, info: ?*anyopaque, group: u32, flags: u32) callconv(.winapi) Socket;
    extern "ws2_32" fn setsockopt(socket: Socket, level: i32, name: i32, value: [*]const u8, length: i32) callconv(.winapi) i32;
    extern "ws2_32" fn bind(socket: Socket, address: *const anyopaque, length: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(socket: Socket, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(socket: Socket) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
};

/// Each listener holds one Winsock start until `close`: Winsock counts them.
fn listenWindows(port: u16, backlog: u31) Error!std.os.windows.HANDLE {
    const af_inet = 2;
    const sock_stream = 1;
    const ipproto_tcp = 6;
    const wsa_flag_overlapped = 0x01;
    const wsa_flag_no_handle_inherit = 0x80;
    const sol_socket = 0xffff;
    const so_exclusiveaddruse: i32 = ~@as(i32, 4);
    var data: winsock.Data = undefined;
    if (winsock.WSAStartup(0x0202, &data) != 0) return error.NetworkDown;
    errdefer _ = winsock.WSACleanup();
    const socket = winsock.WSASocketW(af_inet, sock_stream, ipproto_tcp, null, 0, wsa_flag_overlapped | wsa_flag_no_handle_inherit);
    if (socket == winsock.invalid) return winsockError();
    errdefer _ = winsock.closesocket(socket);
    const on: i32 = 1;
    if (winsock.setsockopt(socket, sol_socket, so_exclusiveaddruse, std.mem.asBytes(&on), @sizeOf(i32)) != 0) return winsockError();
    const Inet = extern struct { family: u16, port: u16, address: u32, zero: [8]u8 };
    const address: Inet = .{ .family = af_inet, .port = std.mem.nativeToBig(u16, port), .address = std.mem.nativeToBig(u32, loopback_address), .zero = @splat(0) };
    if (winsock.bind(socket, &address, @sizeOf(Inet)) != 0) return winsockError();
    if (winsock.listen(socket, backlog) != 0) return winsockError();
    return @ptrFromInt(socket);
}

fn winsockError() Error {
    return switch (winsock.WSAGetLastError()) {
        10048 => error.AddressInUse, // WSAEADDRINUSE
        10013 => error.AccessDenied, // WSAEACCES
        10049 => error.AddressUnavailable, // WSAEADDRNOTAVAIL
        10055 => error.SystemResources, // WSAENOBUFS
        10024 => error.ProcessFdQuotaExceeded, // WSAEMFILE
        10050, 10093 => error.NetworkDown, // WSAENETDOWN, WSANOTINITIALISED
        else => error.Unexpected,
    };
}

const testing = std.testing;

/// A port the system handed out a moment ago and nobody holds now.
fn freePort() !u16 {
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var probe = try address.listen(testing.io, .{});
    defer probe.deinit(testing.io);
    return probe.socket.address.getPort();
}

fn connect(port: u16) !net.Stream {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    return address.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
}

test "loopback listen: a port someone holds answers AddressInUse, and nothing binds the one it holds" {
    const port = try freePort();
    var held = try listen(port, 4);
    defer close(&held, testing.io);
    try testing.expectError(error.AddressInUse, listen(port, 4));
    // Not std's either, with or without its reuse options.
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    for ([_]bool{ false, true }) |reuse_address| {
        if (address.listen(testing.io, .{ .reuse_address = reuse_address })) |value| {
            var other = value;
            other.deinit(testing.io);
            return error.PortShared;
        } else |_| {}
    }

    // A port std's listener holds is reported as in use: on Windows std
    // shares it with whoever binds next.
    const other_port = try freePort();
    const other_address: net.IpAddress = .{ .ip4 = .loopback(other_port) };
    var std_listener = try other_address.listen(testing.io, .{});
    defer std_listener.deinit(testing.io);
    try testing.expectError(error.AddressInUse, listen(other_port, 4));
}

test "loopback listen: std accepts on it, and a blocked accept cancels" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    const port = try freePort();
    var server = try listen(port, 4);
    defer close(&server, io);

    const client = try connect(port);
    defer client.close(testing.io);
    const accepted = try server.accept(io);
    defer accepted.close(io);
    var write_buffer: [16]u8 = undefined;
    var writer = client.writer(testing.io, &write_buffer);
    try writer.interface.writeAll("ping");
    try writer.interface.flush();
    var read_buffer: [16]u8 = undefined;
    var reader = accepted.reader(io, &read_buffer);
    try reader.interface.fill(4);
    try testing.expectEqualStrings("ping", reader.interface.buffered());

    const Accept = struct {
        fn run(task_io: std.Io, listener: *net.Server) net.Server.AcceptError!net.Stream {
            return listener.accept(task_io);
        }
    };
    var pending = try io.concurrent(Accept.run, .{ io, &server });
    if (pending.cancel(io)) |stream| {
        // It took a connection nobody made: refuse the result.
        stream.close(io);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.Canceled, err);
}

test "loopback listen: a port binds again while connections this side closed wait in TIME_WAIT" {
    const port = try freePort();
    {
        var server = try listen(port, 4);
        defer close(&server, testing.io);
        const client = try connect(port);
        const accepted = try server.accept(testing.io);
        // This side closes first, as a server that answers one request does.
        accepted.close(testing.io);
        var buffer: [1]u8 = undefined;
        var reader = client.reader(testing.io, &buffer);
        try testing.expectError(error.EndOfStream, reader.interface.fill(1));
        client.close(testing.io);
    }
    var again = try listen(port, 4);
    close(&again, testing.io);
}
