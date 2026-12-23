//! A TLS connection to a server behind an HTTP proxy. `std.http.Client` sends
//! the request in plain text once the proxy accepted the CONNECT, and to the
//! proxy itself when it did not, so the tunnel is made here. It carries one
//! request.

const Tunnel = @This();

const std = @import("std");
const http = std.http;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const TlsClient = std.crypto.tls.Client;

client: *http.Client,
/// To the proxy.
outer: *http.Client.Connection,
/// Encrypted bytes. The buffers of `outer` are too small for TLS records.
cipher_in: Reader,
cipher_out: Writer,
tls: TlsClient,
/// For `http.Client.Request`: its reader and writer lead to `tls`. It is in no
/// pool, so a request must give it up before `Request.deinit`.
connection: http.Client.Connection,
memory: []u8,

const max_head_lines = 100;

/// `client.now` and its certificates must be set. Never sends anything but the
/// CONNECT request outside of TLS.
pub fn open(client: *http.Client, proxy: *const http.Client.Proxy, host: []const u8, port: u16) !*Tunnel {
    const gpa = client.allocator;
    const io = client.io;
    const tls_len = client.tls_buffer_size;
    const t = try gpa.create(Tunnel);
    errdefer gpa.destroy(t);
    // Three TLS buffers, one with room for a response head, and a plain pair.
    const memory = try gpa.alloc(u8, 4 * tls_len + 2 * client.read_buffer_size + client.write_buffer_size);
    errdefer gpa.free(memory);
    var rest = memory;
    const take = struct {
        fn take(from: *[]u8, n: usize) []u8 {
            defer from.* = from.*[n..];
            return from.*[0..n];
        }
    }.take;

    const outer = try client.connectTcp(proxy.host, proxy.port, proxy.protocol);
    errdefer release(client, outer);
    t.* = .{
        .client = client,
        .outer = outer,
        .cipher_in = .{ .vtable = &.{ .stream = readCipher }, .buffer = take(&rest, tls_len), .seek = 0, .end = 0 },
        .cipher_out = .{ .vtable = &.{ .drain = writeCipher, .flush = flushCipher }, .buffer = take(&rest, tls_len) },
        .tls = undefined,
        .connection = undefined,
        .memory = memory,
    };
    try t.connect(proxy, host, port);

    var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    t.tls = TlsClient.init(&t.cipher_in, &t.cipher_out, .{
        .host = .{ .explicit = host },
        .ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &client.ca_bundle_lock, .bundle = &client.ca_bundle } },
        .read_buffer = take(&rest, tls_len + client.read_buffer_size),
        .write_buffer = take(&rest, tls_len),
        .entropy = &entropy,
        .realtime_now = client.now.?,
        // HTTP itself notices a body that was cut, as in `std.http.Client`.
        .allow_truncation_attacks = true,
    }) catch |e| switch (e) {
        error.Canceled, error.ReadFailed, error.WriteFailed => |x| return x,
        else => return error.TlsInitializationFailed,
    };

    const stream = outer.stream_reader.stream;
    t.connection = .{
        .client = client,
        .stream_reader = stream.reader(io, take(&rest, client.read_buffer_size)),
        .stream_writer = stream.writer(io, rest),
        .pool_node = .{},
        .port = port,
        .host_len = 0,
        .proxied = false,
        .closing = true,
        .protocol = .plain, // selects the two interfaces below
    };
    t.connection.stream_reader.interface.vtable = &.{ .stream = readPlain };
    t.connection.stream_writer.interface.vtable = &.{ .drain = writePlain, .flush = flushPlain };
    return t;
}

pub fn close(t: *Tunnel) void {
    const gpa = t.client.allocator;
    release(t.client, t.outer);
    gpa.free(t.memory);
    gpa.destroy(t);
}

fn release(client: *http.Client, outer: *http.Client.Connection) void {
    outer.closing = true;
    client.connection_pool.release(outer, client.io);
}

fn connect(t: *Tunnel, proxy: *const http.Client.Proxy, host: []const u8, port: u16) !void {
    const w = &t.cipher_out;
    try w.print("CONNECT {s}:{d} HTTP/1.1\r\nhost: {s}:{d}\r\n", .{ host, port, host, port });
    if (proxy.authorization) |a| try w.print("proxy-authorization: {s}\r\n", .{a});
    try w.writeAll("\r\n");
    try w.flush();

    const status = try t.headLine();
    // "HTTP/1.1 200 Connection established"
    const accepted = std.mem.startsWith(u8, status, "HTTP/1.") and status.len >= 12 and status[8] == ' ' and status[9] == '2';
    if (!accepted) return error.ProxyRefusedConnect;
    for (0..max_head_lines) |_| {
        if ((try t.headLine()).len == 0) return;
    }
    return error.HttpHeadersInvalid;
}

fn headLine(t: *Tunnel) ![]const u8 {
    const line = t.cipher_in.takeDelimiterInclusive('\n') catch |e| switch (e) {
        error.EndOfStream => return error.HttpConnectionClosing,
        error.StreamTooLong => return error.HttpHeadersInvalid,
        error.ReadFailed => |x| return x,
    };
    return std.mem.trimEnd(u8, line, "\r\n");
}

// ---- readers and writers ----------------------------------------------------

fn readCipher(r: *Reader, w: *Writer, limit: Io.Limit) Reader.StreamError!usize {
    const t: *Tunnel = @alignCast(@fieldParentPtr("cipher_in", r));
    return copy(t.outer.reader(), w, limit);
}

fn writeCipher(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const t: *Tunnel = @alignCast(@fieldParentPtr("cipher_out", w));
    return forward(w, t.outer.writer(), data, splat);
}

fn flushCipher(w: *Writer) Writer.Error!void {
    const t: *Tunnel = @alignCast(@fieldParentPtr("cipher_out", w));
    _ = try forward(w, t.outer.writer(), &.{""}, 0);
    try t.outer.flush();
}

fn ofReader(r: *Reader) *Tunnel {
    const stream: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
    const connection: *http.Client.Connection = @alignCast(@fieldParentPtr("stream_reader", stream));
    return @alignCast(@fieldParentPtr("connection", connection));
}

fn ofWriter(w: *Writer) *Tunnel {
    const stream: *Io.net.Stream.Writer = @alignCast(@fieldParentPtr("interface", w));
    const connection: *http.Client.Connection = @alignCast(@fieldParentPtr("stream_writer", stream));
    return @alignCast(@fieldParentPtr("connection", connection));
}

fn readPlain(r: *Reader, w: *Writer, limit: Io.Limit) Reader.StreamError!usize {
    return copy(&ofReader(r).tls.reader, w, limit);
}

fn writePlain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    return forward(w, &ofWriter(w).tls.writer, data, splat);
}

fn flushPlain(w: *Writer) Writer.Error!void {
    const t = ofWriter(w);
    _ = try forward(w, &t.tls.writer, &.{""}, 0);
    try t.tls.writer.flush();
    try t.cipher_out.flush();
}

/// Passes on what is there; waits only when there is nothing.
fn copy(from: *Reader, to: *Writer, limit: Io.Limit) Reader.StreamError!usize {
    while (from.bufferedLen() == 0) try from.fillMore();
    const n = try to.write(limit.sliceConst(from.buffered()));
    from.toss(n);
    return n;
}

/// `Writer.VTable.drain` into another writer.
fn forward(w: *Writer, to: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    try to.writeAll(w.buffered());
    w.end = 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        try to.writeAll(bytes);
        n += bytes.len;
    }
    const last = data[data.len - 1];
    try to.splatBytesAll(last, splat);
    return n + last.len * splat;
}
