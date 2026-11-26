//! WebSocket 连接 — 帧读写的高级 API
//!
//! 包装底层 `std.Io.Reader` / `std.Io.Writer`，提供 message 级别的 API：
//! - `sendText` / `sendBinary`：发送一个完整 message（FIN=1）
//! - `receive`：阻塞读一个 message，自动处理分片与 ping/pong 控制帧
//! - `ping` / `pong`：主动发送控制帧
//! - `close`：发送 close 帧（带状态码 + 原因）
//!
//! # 服务端 vs 客户端
//!
//! 服务端发送的帧必须 NOT masked（RFC §5.1），客户端→服务端必须 masked。
//! `WebSocket` 结构带一个 `is_client` 标志决定 encode 时的 mask 策略。
//! 服务端模式（默认）：发送不 mask，接收期望对方 mask（decode 自动 unmask）。
//!
//! # 自动 ping/pong 处理
//!
//! `receive` 在读到 ping 帧时自动回 pong（RFC §5.5.2 要求），
//! 读到 close 帧时自动回 close（RFC §7.1.2 关闭握手）。
//! 这些控制帧不会作为 Message 返回给调用方——调用方只看到数据 message。
//!
//! # 分片（continuation）
//!
//! 一个 message 可能被分成多个帧：首帧 opcode=text/binary FIN=0，
//! 后续帧 opcode=continuation FIN=0，末帧 FIN=1。
//! `receive` 会把所有分片的 payload 拼到一个 buffer 里，最后才返回。
//! 拼接用 `ArrayList` 按需增长——控制帧（ping/pong/close）可以插在分片中间，
//! RFC §5.4 允许。

const std = @import("std");
const frame_mod = @import("frame.zig");

pub const Frame = frame_mod.Frame;
pub const OpCode = frame_mod.OpCode;

/// 一个完整的 WebSocket message（分片已拼合）。
/// `payload` 是 reader.allocator 分配的 owned 内存，调用方负责通过
/// `Message.deinit` 释放（或用同一个 allocator free）。
pub const Message = struct {
    opcode: OpCode,
    payload: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Message) void {
        self.allocator.free(self.payload);
    }
};

/// WebSocket 关闭状态码 — RFC §7.4
pub const CloseCode = enum(u16) {
    normal_closure = 1000,
    going_away = 1001,
    protocol_error = 1002,
    unsupported_data = 1003,
    no_status_received = 1005,
    abnormal_closure = 1006,
    invalid_frame_payload_data = 1007,
    policy_violation = 1008,
    message_too_big = 1009,
    mandatory_extension = 1010,
    internal_server_error = 1011,
    _,
};

/// 高级 WebSocket 连接。持有 reader/writer 和一个 allocator（用于 payload）。
///
/// 生命周期：调用方在握手成功、底层 stream 劫持后构造本对象。
/// 帧编解码完全通过 reader/writer 抽象，不依赖具体 stream 类型。
pub const WebSocket = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    /// true = 客户端模式（发送时 mask payload）。
    is_client: bool = false,
    /// 已发送/收到 close 帧——避免重复发送。
    closed: bool = false,
    /// 单帧 payload 上限（修复 E1）。
    max_frame_payload: usize = frame_mod.DEFAULT_MAX_PAYLOAD,
    /// 分片拼接后的单个 message 总大小上限（修复 E2）。
    max_message_size: usize = frame_mod.DEFAULT_MAX_PAYLOAD,
    /// 客户端 mask key 递增计数器（无 io 时的退化派生用）。
    mask_counter: u64 = 0,
    /// 密码学熵源。客户端模式下 RFC 6455 §5.3 要求每帧 mask key **不可预测**
    /// （否则经过代理时可做缓存投毒）。设了 io 就用 `std.Io.randomSecure`。
    /// 为 null 时退化成计数器派生 —— 仅可用于单元测试，不要用于真实客户端。
    io: ?std.Io = null,

    /// 发送互斥锁（修复 M19）：服务端推送任务与 receive() 内自动 pong/close
    /// 可能并发写同一个 writer，字节流交错会破坏帧边界。send() 全程持锁，
    /// 保证单帧的 encode+flush 原子完成（相对其他发送方）。
    /// io 为 null（无调度器的单元测试裸 writer）时无并发前提，跳过加锁。
    send_mutex: std.Io.Mutex = .init,

    const Self = @This();

    /// M22：单次 receive() 组装一个 message 允许消费的帧数上限（数据帧 +
    /// 控制帧都计数）。max_message_size 只限总字节数，挡不住「无穷多个
    /// 0 长度 continuation / ping 帧」——总字节恒为 0，receive() 永不返回，
    /// 阻塞式服务端线程被钉死（DoS）。65536 对现实客户端（分片粒度 ≥ 数百
    /// 字节、默认消息上限 16MB）有约 3 个数量级的余量。
    pub const MAX_FRAMES_PER_MESSAGE: usize = 65536;

    /// 服务端模式构造（发送不 mask）。
    ///
    /// **io 必须传真实调度器**（生产里是 zio runtime）：服务端推送任务与
    /// receive() 内的 auto-pong/close 并发写同一 writer，send() 要靠持锁保证
    /// 帧边界原子。旧实现 io=null 导致锁是死代码、生产路径可交错写坏帧。
    /// 只有裸的单元测试（无多任务并发）才允许传 std.testing.io 之外的无调度
    /// 场景——测试统一传 std.testing.io。
    pub fn initServer(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) Self {
        return .{ .reader = reader, .writer = writer, .allocator = allocator, .io = io };
    }

    /// 客户端模式构造（发送时 mask）。
    ///
    /// **注意**：没有 io 就没有密码学熵源，mask key 退化成计数器派生（可预测）。
    /// RFC 6455 §5.3 要求客户端每帧用不可预测的 mask key（防代理缓存投毒），
    /// 真实客户端请用 `initClientSecure`。本构造函数保留给单元测试（可重现）。
    pub fn initClient(reader: *std.Io.Reader, writer: *std.Io.Writer, allocator: std.mem.Allocator) Self {
        return .{ .reader = reader, .writer = writer, .allocator = allocator, .is_client = true };
    }

    /// 客户端模式构造（带密码学熵源）。mask key 用 `std.Io.randomSecure` 生成。
    pub fn initClientSecure(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        allocator: std.mem.Allocator,
        io: std.Io,
    ) Self {
        return .{
            .reader = reader,
            .writer = writer,
            .allocator = allocator,
            .is_client = true,
            .io = io,
        };
    }

    /// 发送一个 text message（完整帧，FIN=1）。
    pub fn sendText(self: *Self, message: []const u8) !void {
        try self.send(.text, message);
    }

    /// 发送一个 binary message。
    pub fn sendBinary(self: *Self, message: []const u8) !void {
        try self.send(.binary, message);
    }

    /// 内部发送：按 is_client 决定 mask，写完立即 flush。
    ///
    /// **flush 不是可选的**：self.writer 是带缓冲的 socket writer（生产里是 zio
    /// stream writer，默认 8KB 缓冲）。只 encode 不 flush 的话帧会一直卡在缓冲区，
    /// 对端在缓冲填满前收不到任何东西 —— echo/推送场景表现为「WebSocket 毫无反应」。
    /// 获取发送锁（io 为 null 的无调度器单元测试场景下为 no-op）。
    fn lockSend(self: *Self) void {
        if (self.io) |io| self.send_mutex.lockUncancelable(io);
    }

    fn unlockSend(self: *Self) void {
        if (self.io) |io| self.send_mutex.unlock(io);
    }

    fn send(self: *Self, opcode: OpCode, payload: []const u8) !void {
        // 修复 M19：持锁发送，避免推送任务与 auto-pong 交错写同一 writer。
        // 只有真实 io（多任务并发）才有竞态；单元测试 io 为 null，不加锁。
        self.lockSend();
        defer self.unlockSend();
        try self.sendLocked(opcode, payload);
    }

    /// 已持 send 锁时的发送实现（不重复加锁，避免自死锁）。
    fn sendLocked(self: *Self, opcode: OpCode, payload: []const u8) !void {
        // L-48：关闭握手发起后禁止再发数据帧（控制帧 close 本身例外）。
        if (self.closed and opcode != .close) return error.ConnectionClosed;

        if (self.is_client) {
            // RFC 6455 §5.3: 客户端每帧必须用不可预测的随机 mask key，
            // 防经过代理时的缓存投毒攻击。
            var key: [4]u8 = undefined;
            if (self.io) |io| {
                try std.Io.randomSecure(io, &key);
            } else {
                // 无熵源的退化路径（仅单元测试会走到，initClientSecure 才是生产用法）。
                self.mask_counter +%= 1;
                var seed: [16]u8 = undefined;
                std.mem.writeInt(u64, seed[0..8], self.mask_counter, .little);
                std.mem.writeInt(u64, seed[8..16], @intFromPtr(self), .little);
                const h = std.hash.Wyhash.hash(0x9e3779b97f4a7c15, &seed);
                std.mem.writeInt(u32, &key, @truncate(h), .little);
            }
            try frame_mod.encode(self.writer, opcode, payload, true, key);
        } else {
            try frame_mod.encode(self.writer, opcode, payload, false, .{ 0, 0, 0, 0 });
        }
        try self.writer.flush();
    }

    /// L-49：协议错误统一以 1002 close 帧完成关闭握手后再返回错误，
    /// 避免裸断 TCP（RFC 6455 §7.1.7）。
    fn protocolError(self: *Self) anyerror {
        self.closeWithCode(1002) catch {};
        return error.ProtocolError;
    }

    /// 用指定数字状态码发送 close 帧（内部用,不做 CloseCode enum 约束）。
    /// closed 只在 close 帧成功发出后置位：旧实现先置位再 send，send 瞬时
    /// 失败会把唯一一次 close 握手机会烧进幂等分支，客户端收不到任何 close
    /// 帧就断连（无握手关闭）。失败后上层可重试 close()。
    fn closeWithCode(self: *Self, code: u16) !void {
        // 修复：closed 的检查与置位都在发送锁内，与 sendLocked 的读形成同步，
        // 消除 send 线程与 close 线程对 closed 的数据竞争。
        self.lockSend();
        defer self.unlockSend();
        if (self.closed) return;
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, code, .big);
        try self.sendLocked(.close, &buf);
        self.closed = true;
    }

    /// 发送 ping（控制帧，payload ≤ 125）。
    pub fn ping(self: *Self, payload: []const u8) !void {
        if (payload.len > 125) return error.ControlFramePayloadTooLong;
        try self.send(.ping, payload);
    }

    /// 发送 pong（控制帧，payload ≤ 125）。通常自动回复 ping，无需手动调。
    pub fn pong(self: *Self, payload: []const u8) !void {
        if (payload.len > 125) return error.ControlFramePayloadTooLong;
        try self.send(.pong, payload);
    }

    /// 发送 close 帧。`code` 是 RFC §7.4 状态码，`reason` 是可读关闭原因。
    /// payload 格式：2 字节状态码（big endian）+ reason UTF-8。
    pub fn close(self: *Self, code: CloseCode, reason: []const u8) !void {
        // 修复：closed 的检查/置位与 send 同锁，消除数据竞争。校验本身是纯读，
        // 放在锁内也只是短暂持锁，无副作用。
        self.lockSend();
        defer self.unlockSend();

        if (self.closed) return; // 关闭握手已发起，幂等返回

        // 禁止把 1005/1006/1015 等保留码写到线路上（RFC §7.4.1）。
        if (!isValidCloseCode(@backingInt(code))) return error.InvalidCloseCode;

        // M20：close reason 必须是合法 UTF-8（RFC §7.1.5）——发到线路上会被
        // 对端判 1007 断连，不如从源头拒绝。
        if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidUtf8;

        // M20：长度校验也必须发生在置位 closed 之前——旧顺序（先 closed=true
        // 再查长度）一旦 reason 超长，close 帧没发出、close 机会却被烧掉，
        // 后续合法的 close 会被幂等分支吞掉。
        if (reason.len > 123) return error.ControlFramePayloadTooLong;

        // 所有校验通过后才 send；closed 置位在 send 成功之后 —— send 瞬时
        // 失败（如 EPIPE 恢复）不烧掉重试机会（原因同 closeWithCode）。
        var buf: [125]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], @backingInt(code), .big);
        @memcpy(buf[2 .. 2 + reason.len], reason);
        try self.sendLocked(.close, buf[0 .. 2 + reason.len]);
        self.closed = true;
    }

    /// 收到对端 close 后回一个 close 帧（若尚未关闭）。closed 的检查/置位与
    /// send 同锁，避免与并发 send() 竞争。
    fn replyCloseFrame(self: *Self, peer_payload: []const u8) !void {
        self.lockSend();
        defer self.unlockSend();
        if (self.closed) return;
        // 用对方的 close code 回应（如果有 payload）。无 payload 时发空 close。
        var reply_buf: [125]u8 = undefined;
        var reply_len: usize = 0;
        if (peer_payload.len >= 2) {
            var reply_code = std.mem.readInt(u16, peer_payload[0..2], .big);
            // RFC §7.4.1: 1005/1006/1015 等不得出现在线路上;
            // 对方发了无效码则用 1002 protocol_error 回应，不直接回显。
            if (!isValidCloseCode(reply_code)) reply_code = 1002;
            std.mem.writeInt(u16, reply_buf[0..2], reply_code, .big);
            const reason = peer_payload[2..];
            const rlen = @min(reason.len, 123);
            @memcpy(reply_buf[2 .. 2 + rlen], reason[0..rlen]);
            reply_len = 2 + rlen;
        }
        // closed 在 send 成功后置位（原因同 closeWithCode）；send 失败留给上层
        // close() 重试。返回的 ConnectionClosed 不变。
        try self.sendLocked(.close, reply_buf[0..reply_len]);
        self.closed = true;
    }

    /// 阻塞读一个完整的 message。
    ///
    /// 自动处理：
    /// - 分片：累积 continuation 帧 payload 直到 FIN=1
    /// - ping：自动回 pong，继续读下一个帧
    /// - pong：忽略（不需要回应），继续读
    /// - close：自动回 close 帧，返回 error.ConnectionClosed
    ///
    /// 返回的 Message.payload 由 self.allocator 拥有，调用方用 Message.deinit 释放。
    pub fn receive(self: *Self) !Message {
        var payload_list = std.ArrayList(u8).empty;
        defer payload_list.deinit(self.allocator);

        var first_opcode: OpCode = .text; // 默认值，首帧循环里会被覆盖
        var saw_first_frame: bool = false;
        // M22：本次 receive() 消费的帧计数（数据帧 + 控制帧都算）。
        var frame_count: usize = 0;

        while (true) {
            frame_count += 1;
            if (frame_count > MAX_FRAMES_PER_MESSAGE) {
                // 超限：0 长度 continuation / 无穷 ping 永远触不到字节上限，
                // 却能让本函数永不返回。按 1009（too big）关闭握手后报错。
                self.closeWithCode(1009) catch {};
                return error.MessageTooBig;
            }
            var f = try frame_mod.decode(self.reader, self.allocator, self.max_frame_payload);
            defer self.allocator.free(f.payload);

            // 修复 E6：未协商扩展时 RSV 位必须为 0。
            if (f.rsv1 or f.rsv2 or f.rsv3) return self.protocolError();

            // 修复 E4：控制帧不可分片（RFC §5.4，FIN 必须为 1）。
            if (f.opcode.isControl() and !f.fin) return self.protocolError();

            // 修复 E3：服务端必须拒绝未 mask 的客户端帧（RFC §5.1）。
            if (!self.is_client and !f.mask) return self.protocolError();

            // 修复：客户端模式必须拒绝 mask 的服务端帧（RFC §5.1）——
            // 服务端→客户端帧不得 mask，否则必须失败连接。
            if (self.is_client and f.mask) return self.protocolError();

            switch (f.opcode) {
                .ping => {
                    // RFC §5.5.2: 收到 ping 必须尽快回相同 payload 的 pong。
                    try self.pong(f.payload);
                    continue; // ping 不算数据 message，继续读
                },
                .pong => {
                    // 主动 ping 的响应，这里不维护 outstanding ping 队列，直接忽略。
                    continue;
                },
                .close => {
                    // RFC §5.5.1：close payload 长度必须为 0 或 ≥ 2（P2-17）。
                    // 长度为 1 无法容纳 2 字节 close code → 协议错误。
                    if (f.payload.len == 1) return self.protocolError();
                    // close reason（code 之后的字节）必须是合法 UTF-8（RFC §5.5.1 / §8.1）。
                    if (f.payload.len > 2 and !std.unicode.utf8ValidateSlice(f.payload[2..])) {
                        return self.protocolError();
                    }
                    // RFC §7.1.2: 收到 close 后应回一个 close（如果还没发过）。
                    try self.replyCloseFrame(f.payload);
                    return error.ConnectionClosed;
                },
                .text, .binary => {
                    // 新 message 的首帧。如果之前有未完成的分片，是协议错误——
                    // RFC §5.4: 不允许在 FIN=0 后开始新 message。
                    // 修复 E5：用 saw_first_frame 判定（而非 payload_list.len），
                    // 否则首帧空 payload+FIN=0 时会漏判。
                    if (saw_first_frame) {
                        return self.protocolError();
                    }
                    first_opcode = f.opcode;
                    saw_first_frame = true;
                    try self.appendBounded(&payload_list, f.payload);
                    if (f.fin) return self.finishMessage(&payload_list, first_opcode);
                    // FIN=0: 等待 continuation 帧
                },
                .continuation => {
                    // 必须在已有首帧的上下文里——否则协议错误。
                    if (!saw_first_frame) {
                        return self.protocolError();
                    }
                    try self.appendBounded(&payload_list, f.payload);
                    if (f.fin) return self.finishMessage(&payload_list, first_opcode);
                },
                else => {
                    // 保留 opcode（0x3-0x7, 0xB-0xF）——未知帧，协议错误。
                    return self.protocolError();
                },
            }
        }
    }

    /// 收尾一个完整 message：取走 payload 所有权、校验 text 的 UTF-8（RFC §5.6）。
    ///
    /// **释放路径只有这一条**：失败时本函数自己 free。调用点绝对不能再写
    /// `errdefer allocator.free(owned)` 或额外的显式 free —— 旧实现两者共存，
    /// `return error.InvalidUtf8` 会先执行分支内的 free 再触发 errdefer 的 free
    /// → double free（远程可触发：一个 payload=`\xff` 的 text 帧即可）。
    fn finishMessage(self: *Self, list: *std.ArrayList(u8), opcode: OpCode) !Message {
        const owned = try list.toOwnedSlice(self.allocator);
        if (opcode == .text and !std.unicode.utf8ValidateSlice(owned)) {
            self.allocator.free(owned);
            self.closeWithCode(1007) catch {};
            return error.InvalidUtf8;
        }
        return .{ .opcode = opcode, .payload = owned, .allocator = self.allocator };
    }

    /// 向分片缓冲追加，受 max_message_size 限制（修复 E2：防分片总大小无限增长 OOM）。
    fn appendBounded(self: *Self, list: *std.ArrayList(u8), data: []const u8) !void {
        if (list.items.len + data.len > self.max_message_size) {
            // M21：RFC §7.1.7 —— 因消息超过本地承受上限而断连，必须以
            // 1009 (Message Too Big) 完成关闭握手（与 finishMessage 里
            // InvalidUtf8 → 1007 的既有处理对称），不能只报错裸断。
            self.closeWithCode(1009) catch {};
            return error.MessageTooBig;
        }
        try list.appendSlice(self.allocator, data);
    }
};

/// 判断 close 状态码是否允许出现在线路上（RFC 6455 §7.4.1）。
/// 1005/1006/1015 是保留码，不得在实际 close 帧中发送。
fn isValidCloseCode(code: u16) bool {
    return switch (code) {
        1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011 => true,
        1012, 1013, 1014 => true, // RFC 6455 §7.4.2: 服务重启/负载过高/处理异常 (修复 M15)
        3000...4999 => true, // 应用/私有保留区
        else => false,
    };
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

/// 手动写一个帧，控制 FIN 位（frame.encode 总是 FIN=1，测试分片需要 FIN=0）。
/// 仅供测试用——所以没有用更复杂的扩展长度档位。
fn writeTestFrame(
    writer: *std.Io.Writer,
    opcode: OpCode,
    fin: bool,
    payload: []const u8,
    mask: bool,
    key: [4]u8,
) !void {
    // FIN bit 在 first byte 的 bit 7；MASK bit 在 second byte 的 bit 7。
    var first: u8 = @backingInt(opcode);
    if (fin) first |= 0x80;
    try writer.writeByte(first);

    var second: u8 = 0;
    if (mask) second |= 0x80;
    // payload ≤ 125 假设（测试用）
    std.debug.assert(payload.len <= 125);
    second |= @as(u8, @intCast(payload.len));
    try writer.writeByte(second);

    if (mask) {
        try writer.writeAll(&key);
        var i: usize = 0;
        while (i < payload.len) : (i += 1) {
            try writer.writeByte(payload[i] ^ key[i & 3]);
        }
    } else {
        try writer.writeAll(payload);
    }
}

test "sendText / receive roundtrip (server → client)" {
    const allocator = testing.allocator;

    // 服务端发送（不 mask）到 in-memory writer
    var send_w: std.Io.Writer.Allocating = .init(allocator);
    defer send_w.deinit();
    var dummy_r: std.Io.Reader = .fixed("");
    var server_ws = WebSocket.initServer(&dummy_r, &send_w.writer, allocator, std.testing.io);
    try server_ws.sendText("hello world");
    const sent = send_w.written();

    // 用一个新 reader 解码这些字节，模拟"客户端收到"
    var client_r: std.Io.Reader = .fixed(sent);
    var client_w: std.Io.Writer.Allocating = .init(allocator);
    defer client_w.deinit();
    var client_ws = WebSocket.initClient(&client_r, &client_w.writer, allocator);

    var msg = try client_ws.receive();
    defer msg.deinit();
    try testing.expectEqual(OpCode.text, msg.opcode);
    try testing.expectEqualStrings("hello world", msg.payload);
}

test "sendBinary / receive roundtrip (client → server)" {
    const allocator = testing.allocator;

    // 客户端发送（mask=true）
    var send_w: std.Io.Writer.Allocating = .init(allocator);
    defer send_w.deinit();
    var dummy_r: std.Io.Reader = .fixed("");
    var client_ws = WebSocket.initClient(&dummy_r, &send_w.writer, allocator);
    try client_ws.sendBinary("\x00\x01\x02\xff");
    const sent = send_w.written();

    var server_r: std.Io.Reader = .fixed(sent);
    var server_w: std.Io.Writer.Allocating = .init(allocator);
    defer server_w.deinit();
    var server_ws = WebSocket.initServer(&server_r, &server_w.writer, allocator, std.testing.io);

    var msg = try server_ws.receive();
    defer msg.deinit();
    try testing.expectEqual(OpCode.binary, msg.opcode);
    try testing.expectEqualSlices(u8, "\x00\x01\x02\xff", msg.payload);
}

test "receive auto-replies to ping with pong" {
    const allocator = testing.allocator;

    // 构造一个 ping 帧后跟一个 text 帧，作为"客户端发来的输入"
    var input_w: std.Io.Writer.Allocating = .init(allocator);
    defer input_w.deinit();
    try writeTestFrame(&input_w.writer, .ping, true, "pingdata", true, .{ 0xAA, 0xBB, 0xCC, 0xDD });
    try writeTestFrame(&input_w.writer, .text, true, "after-ping", true, .{ 0x11, 0x22, 0x33, 0x44 });
    const input = try allocator.dupe(u8, input_w.written());
    defer allocator.free(input);

    var r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var ws = WebSocket.initServer(&r, &out_w.writer, allocator, std.testing.io);

    // receive 应跳过 ping（自动回 pong），返回 text
    var msg = try ws.receive();
    defer msg.deinit();
    try testing.expectEqual(OpCode.text, msg.opcode);
    try testing.expectEqualStrings("after-ping", msg.payload);

    // 验证服务端发出了 pong（payload 应等于 ping 的 "pingdata"）
    const sent = out_w.written();
    var sent_r: std.Io.Reader = .fixed(sent);
    const pong_frame = try frame_mod.decode(&sent_r, allocator, frame_mod.DEFAULT_MAX_PAYLOAD);
    defer allocator.free(pong_frame.payload);
    try testing.expectEqual(OpCode.pong, pong_frame.opcode);
    try testing.expectEqualStrings("pingdata", pong_frame.payload);
}

test "receive auto-replies to close and returns ConnectionClosed" {
    const allocator = testing.allocator;

    var input_w: std.Io.Writer.Allocating = .init(allocator);
    defer input_w.deinit();
    // 客户端发 close（code=1000, reason="bye"）
    var close_buf: [5]u8 = undefined;
    std.mem.writeInt(u16, close_buf[0..2], 1000, .big);
    @memcpy(close_buf[2..], "bye");
    try writeTestFrame(&input_w.writer, .close, true, &close_buf, true, .{ 0x01, 0x02, 0x03, 0x04 });
    const input = try allocator.dupe(u8, input_w.written());
    defer allocator.free(input);

    var r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var ws = WebSocket.initServer(&r, &out_w.writer, allocator, std.testing.io);

    try testing.expectError(error.ConnectionClosed, ws.receive());

    // 验证回了一个 close
    const sent = out_w.written();
    var sent_r: std.Io.Reader = .fixed(sent);
    var reply = try frame_mod.decode(&sent_r, allocator, frame_mod.DEFAULT_MAX_PAYLOAD);
    defer allocator.free(reply.payload);
    try testing.expectEqual(OpCode.close, reply.opcode);
    try testing.expect(reply.payload.len >= 2);
    const reply_code = std.mem.readInt(u16, reply.payload[0..2], .big);
    try testing.expectEqual(@as(u16, 1000), reply_code);
}

test "receive assembles fragmented message" {
    const allocator = testing.allocator;

    // 三个帧：text FIN=0 "part1", continuation FIN=0 "part2", continuation FIN=1 "part3"
    var input_w: std.Io.Writer.Allocating = .init(allocator);
    defer input_w.deinit();
    const k1: [4]u8 = .{ 0xA0, 0xA1, 0xA2, 0xA3 };
    const k2: [4]u8 = .{ 0xB0, 0xB1, 0xB2, 0xB3 };
    try writeTestFrame(&input_w.writer, .text, false, "part1", true, k1);
    try writeTestFrame(&input_w.writer, .continuation, false, "part2", true, k2);
    try writeTestFrame(&input_w.writer, .continuation, true, "part3", true, k1);
    const input = try allocator.dupe(u8, input_w.written());
    defer allocator.free(input);

    var r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var ws = WebSocket.initServer(&r, &out_w.writer, allocator, std.testing.io);

    var msg = try ws.receive();
    defer msg.deinit();
    try testing.expectEqual(OpCode.text, msg.opcode);
    try testing.expectEqualStrings("part1part2part3", msg.payload);
}

test "close method sends close frame and is idempotent" {
    const allocator = testing.allocator;

    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var dummy_r: std.Io.Reader = .fixed("");
    var ws = WebSocket.initServer(&dummy_r, &out_w.writer, allocator, std.testing.io);

    try ws.close(.normal_closure, "bye");
    // 二次 close 应幂等返回，不重复发帧
    try ws.close(.going_away, "");

    const sent = out_w.written();
    var sent_r: std.Io.Reader = .fixed(sent);
    var f = try frame_mod.decode(&sent_r, allocator, frame_mod.DEFAULT_MAX_PAYLOAD);
    defer allocator.free(f.payload);
    try testing.expectEqual(OpCode.close, f.opcode);
    try testing.expectEqual(@as(usize, 5), f.payload.len);
    const code = std.mem.readInt(u16, f.payload[0..2], .big);
    try testing.expectEqual(@as(u16, 1000), code);
    try testing.expectEqualStrings("bye", f.payload[2..]);
}

test "close method rejects reserved code 1005 (low-prio)" {
    const allocator = testing.allocator;

    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var dummy_r: std.Io.Reader = .fixed("");
    var ws = WebSocket.initServer(&dummy_r, &out_w.writer, allocator, std.testing.io);

    // 1005 (no_status_received) 不得出现在线路上。
    const err = ws.close(@fromBackingInt(@intCast(1005)), "");
    try testing.expectError(error.InvalidCloseCode, err);
    // 失败后不应发送任何帧。
    try testing.expectEqual(@as(usize, 0), out_w.written().len);
}

test "peer closing with 1013/1014 is not re-encoded as 1002 (M15)" {
    const allocator = testing.allocator;

    var input_w: std.Io.Writer.Allocating = .init(allocator);
    defer input_w.deinit();
    var close_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &close_buf, 1013, .big);
    try writeTestFrame(&input_w.writer, .close, true, &close_buf, true, .{ 0x01, 0x02, 0x03, 0x04 });
    const input = try allocator.dupe(u8, input_w.written());
    defer allocator.free(input);

    var r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var ws = WebSocket.initServer(&r, &out_w.writer, allocator, std.testing.io);

    try testing.expectError(error.ConnectionClosed, ws.receive());

    const sent = out_w.written();
    var sent_r: std.Io.Reader = .fixed(sent);
    var reply = try frame_mod.decode(&sent_r, allocator, frame_mod.DEFAULT_MAX_PAYLOAD);
    defer allocator.free(reply.payload);
    try testing.expectEqual(OpCode.close, reply.opcode);
    const reply_code = std.mem.readInt(u16, reply.payload[0..2], .big);
    // 1013 是合法状态码，必须原样回显，不能改成 1002。
    try testing.expectEqual(@as(u16, 1013), reply_code);
}

test "close rejects non-UTF-8 reason and does not burn the close (M20)" {
    const allocator = testing.allocator;
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var dummy_r: std.Io.Reader = .fixed("");
    var ws = WebSocket.initServer(&dummy_r, &out_w.writer, allocator, std.testing.io);

    // 非法 UTF-8 reason → 拒绝，不发帧，不置位 closed
    try testing.expectError(error.InvalidUtf8, ws.close(.policy_violation, "\xff\xfe"));
    try testing.expect(!ws.closed);
    // 超长 reason 同样不得烧掉 close 机会
    var long_buf: [124]u8 = @splat('x');
    try testing.expectError(error.ControlFramePayloadTooLong, ws.close(.policy_violation, &long_buf));
    try testing.expect(!ws.closed);
    // 之后一次合法 close 仍应成功发出
    try ws.close(.normal_closure, "ok");
    try testing.expect(ws.closed);
    try testing.expect(out_w.written().len > 0);
}

test "message over max_message_size closes with 1009 (M21)" {
    const allocator = testing.allocator;

    var input_w: std.Io.Writer.Allocating = .init(allocator);
    defer input_w.deinit();
    const k: [4]u8 = .{ 1, 2, 3, 4 };
    try writeTestFrame(&input_w.writer, .text, false, "part1", true, k);
    try writeTestFrame(&input_w.writer, .continuation, false, "part2", true, k);
    try writeTestFrame(&input_w.writer, .continuation, true, "part3", true, k);
    const input = try allocator.dupe(u8, input_w.written());
    defer allocator.free(input);

    var r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var ws = WebSocket.initServer(&r, &out_w.writer, allocator, std.testing.io);
    ws.max_message_size = 10; // 第三片累计 13 字节 > 10

    try testing.expectError(error.MessageTooBig, ws.receive());

    // 对端必须收到 close 1009（RFC §7.1.7）
    var sent_r: std.Io.Reader = .fixed(out_w.written());
    var f = try frame_mod.decode(&sent_r, allocator, frame_mod.DEFAULT_MAX_PAYLOAD);
    defer allocator.free(f.payload);
    try testing.expectEqual(OpCode.close, f.opcode);
    try testing.expectEqual(@as(usize, 2), f.payload.len);
    try testing.expectEqual(@as(u16, 1009), std.mem.readInt(u16, f.payload[0..2], .big));
}

test "zero-length continuation flood is capped (M22)" {
    const allocator = testing.allocator;

    var input_w: std.Io.Writer.Allocating = .init(allocator);
    defer input_w.deinit();
    const k: [4]u8 = .{ 9, 8, 7, 6 };
    // 首帧空 payload + FIN=0，再灌入恰好触限数量的空 continuation 帧：
    // 字节上限永远不触发，若无帧数上限则 receive() 永不返回。
    try writeTestFrame(&input_w.writer, .text, false, "", true, k);
    var i: usize = 0;
    while (i < WebSocket.MAX_FRAMES_PER_MESSAGE) : (i += 1) {
        try writeTestFrame(&input_w.writer, .continuation, false, "", true, k);
    }
    const input = try allocator.dupe(u8, input_w.written());
    defer allocator.free(input);

    var r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(allocator);
    defer out_w.deinit();
    var ws = WebSocket.initServer(&r, &out_w.writer, allocator, std.testing.io);

    try testing.expectError(error.MessageTooBig, ws.receive());
    // 同样须发 close 1009 告知对端断开原因
    var sent_r: std.Io.Reader = .fixed(out_w.written());
    var f = try frame_mod.decode(&sent_r, allocator, frame_mod.DEFAULT_MAX_PAYLOAD);
    defer allocator.free(f.payload);
    try testing.expectEqual(OpCode.close, f.opcode);
    try testing.expectEqual(@as(u16, 1009), std.mem.readInt(u16, f.payload[0..2], .big));
}

test {
    std.testing.refAllDecls(@This());
}
