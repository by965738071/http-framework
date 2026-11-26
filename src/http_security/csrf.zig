//! CSRF 防护中间件 — 迁移到新架构
//!
//! Double Submit Cookie 模式：
//! 1. 服务端在 Cookie 中设置随机 token
//! 2. 客户端在 X-CSRF-Token 头或表单字段中提交相同 token
//! 3. 常量时间比对两者
//!
//! 修复 bug.md Part 2 P0：旧代码用 mem.eql 比对 token — 时序侧信道。

const std = @import("std");
const root = @import("root.zig");
const Context = root.Context;
const Response = root.Response;
const Next = root.Next;
const constantTimeEql = root.constantTimeEql;

const http = std.http;

/// 为了从表单体里取 CSRF token 而允许缓冲的最大 body 字节数。
/// token 本身只有几十字节，但表单里还有其它字段；64KB 对普通表单足够，
/// 又不会让 CSRF 中间件变成一个内存放大面。
const MAX_FORM_TOKEN_BODY: u64 = 64 * 1024;

pub const CsrfConfig = struct {
    cookie_name: []const u8 = "csrf_token",
    header_name: []const u8 = "X-CSRF-Token",
    form_field_name: []const u8 = "csrf_token",
    token_length: usize = 32,
    cookie_path: []const u8 = "/",
    /// CSRF cookie 是否只经 TLS 传输。默认 true（M9）：token 虽无 HttpOnly 仍须
    /// 防明文嗅探——明文 HTTP 下被嗅探即可伪造表单；纯本机开发请显式关掉。
    secure: bool = true,
    ignored_methods: []const http.Method = &.{ .GET, .HEAD, .OPTIONS },
    /// M-13：会话绑定模式。设置 session_cookie_name 与 binding_secret 后，
    /// token 形如 `<random_hex>.<mac_hex>`，MAC = HMAC-SHA256(secret,
    /// random_hex ++ session_id)——攻击者即便通过 cookie tossing 同时固定
    /// cookie 与 header，没有会话值/密钥也无法伪造 token。会话 cookie 缺失时
    /// 不下发 token（无会话 GET 不再无条件发 token）。
    /// 两者都未设置时维持向后兼容的纯 double-submit 语义。
    session_cookie_name: ?[]const u8 = null,
    binding_secret: ?[]const u8 = null,
};

pub const CsrfMiddleware = struct {
    config: CsrfConfig,
    io: std.Io,

    const Self = @This();

    /// 中间件入口：安全方法放行；其他方法验证 CSRF token。
    /// 验证失败时直接写 403 响应并 short-circuit（不调 next）。
    pub fn process(self: *Self, ctx: *Context, res: *Response, next: Next) !void {
        if (self.isMethodIgnored(ctx.request.method)) {
            // 安全方法：若尚无 CSRF cookie，生成并下发一个（双提交模式需先有 cookie）。
            // bug.md §6 csrf.zig:46-49：token 生成失败（OOM/随机源故障）不能静默
            // 放行——那样后续任何 POST 都会神秘 403。显式 500 让管理员能看见。
            if (ctx.request.getCookie(self.config.cookie_name) == null) {
                // M-13：绑定模式下没有会话就不发 token。
                if (self.isBindingMode() and self.sessionId(ctx) == null) {
                    try next.call(ctx, res);
                    return;
                }
                const token = (if (self.isBindingMode())
                    self.generateBoundToken(ctx.arena, self.sessionId(ctx).?)
                else
                    self.generateToken(ctx.arena)) catch {
                    _ = res.statusCode(.internal_server_error);
                    try res.text("Failed to generate CSRF token");
                    return;
                };
                self.setCookie(res, token) catch {
                    // setCookie 失败（OOM 或 token 含非法字符）不应静默：
                    // cookie 没下发，后续 POST 一律 403，管理员无法从日志定位。
                    _ = res.statusCode(.internal_server_error);
                    try res.text("Failed to set CSRF cookie");
                    return;
                };
            }
            try next.call(ctx, res);
            return;
        }

        const cookie_token = ctx.request.getCookie(self.config.cookie_name);
        // 表单字段回退必须走 ctx.formDecoded（它会 readBody 并缓存）。
        // 旧代码用的是 ctx.request.getForm —— 而 getForm 只处理 `.buffered` body，
        // 而 Request.init 对任何带 body 的请求都只产生 `.streaming`
        // （request.zig: `if (!has_body) .none else .{ .streaming = request }`），
        // 所以那条回退**恒为 null**：纯 HTML `<form method="post">` 一律 403，
        // 只有能读 cookie 并设 X-CSRF-Token 的 JS 客户端能通过。
        const submitted: ?[]const u8 = if (ctx.request.getHeader(self.config.header_name)) |h|
            h
        else
            ctx.formDecoded(self.config.form_field_name, MAX_FORM_TOKEN_BODY) catch |err| {
                // bug.md §6 csrf.zig:63-64：表单超过 MAX_FORM_TOKEN_BODY 是「body 太大」
                // 而非「token 缺失」——分开报错，日志才能区分「攻击者灌大 body」与
                // 「正常表单忘带 token」两种 4xx。
                if (err == error.BodyTooLarge) {
                    _ = res.statusCode(.payload_too_large);
                    try res.text("CSRF form body too large");
                    return;
                }
                // OOM 等其它错误：保守按验证失败处理。
                _ = res.statusCode(.forbidden);
                try res.text("CSRF token missing");
                return;
            };

        if (cookie_token == null or submitted == null) {
            _ = res.statusCode(.forbidden);
            try res.text("CSRF token missing");
            return; // short-circuit，不调 next
        }

        // 拒绝空 token（否则 constantTimeEql("","") == true 会误放行）。
        if (cookie_token.?.len == 0 or submitted.?.len == 0) {
            _ = res.statusCode(.forbidden);
            try res.text("CSRF token empty");
            return;
        }

        // M-13：会话绑定校验——token 必须是 <random>.<mac> 且 MAC 与当前
        // 会话值匹配；缺失会话 cookie 一律拒绝。
        if (self.isBindingMode()) {
            // 修复：绑定模式下缺会话 cookie 时不能 `.?` 强解引用（旧代码会 panic，
            // 攻击者只需去掉会话 cookie 即可让每个绑定模式请求崩溃）。
            const session_id = self.sessionId(ctx) orelse {
                _ = res.statusCode(.forbidden);
                try res.text("CSRF token invalid for session");
                return;
            };
            if (!self.verifyBound(ctx.arena, cookie_token.?, submitted.?, session_id)) {
                _ = res.statusCode(.forbidden);
                try res.text("CSRF token invalid for session");
                return;
            }
        }

        // 常量时间比较——修复 P0 时序侧信道
        if (!constantTimeEql(cookie_token.?, submitted.?)) {
            _ = res.statusCode(.forbidden);
            try res.text("CSRF token mismatch");
            return;
        }

        try next.call(ctx, res);
    }

    fn isBindingMode(self: *const Self) bool {
        return self.config.session_cookie_name != null and self.config.binding_secret != null;
    }

    fn sessionId(self: *const Self, ctx: *Context) ?[]const u8 {
        const name = self.config.session_cookie_name orelse return null;
        return ctx.request.getCookie(name);
    }

    fn hexEncode(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
        const out = try allocator.alloc(u8, bytes.len * 2);
        const chars = "0123456789abcdef";
        for (bytes, 0..) |b, i| {
            out[i * 2] = chars[b >> 4];
            out[i * 2 + 1] = chars[b & 0x0f];
        }
        return out;
    }

    fn boundMac(self: *const Self, arena: std.mem.Allocator, random_hex: []const u8, session_id: []const u8) ![32]u8 {
        const msg = try std.fmt.allocPrint(arena, "{s}{s}", .{ random_hex, session_id });
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, self.config.binding_secret.?);
        return mac;
    }

    /// 会话绑定 token：<random_hex>.<HMAC(secret, random_hex || session_id) hex>。
    pub fn generateBoundToken(self: *const Self, allocator: std.mem.Allocator, session_id: []const u8) ![]u8 {
        const random = try self.generateToken(allocator);
        defer allocator.free(random);
        const mac = try self.boundMac(allocator, random, session_id);
        const mac_hex = try hexEncode(allocator, &mac);
        defer allocator.free(mac_hex);
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ random, mac_hex });
    }

    fn verifyBound(self: *const Self, allocator: std.mem.Allocator, cookie_token: []const u8, submitted: []const u8, session_id: []const u8) bool {
        _ = cookie_token;
        const dot = std.mem.indexOfScalar(u8, submitted, '.') orelse return false;
        const random_hex = submitted[0..dot];
        const mac_hex = submitted[dot + 1 ..];
        if (random_hex.len == 0 or mac_hex.len != 64) return false;
        const expected = self.boundMac(allocator, random_hex, session_id) catch return false;
        const expected_hex = hexEncode(allocator, &expected) catch return false;
        defer allocator.free(expected_hex);
        return constantTimeEql(expected_hex, mac_hex);
    }

    /// 生成安全的随机 CSRF token（hex 编码字符串）。
    /// 返回的内存由调用者负责释放。
    pub fn generateToken(self: *const Self, allocator: std.mem.Allocator) ![]u8 {
        // M-13/L-34：token_length 无下限会退化到 8 bit 熵；clamp 到 16 字节。
        const byte_len = @max(self.config.token_length, 16);
        const random_bytes = try allocator.alloc(u8, byte_len);
        defer allocator.free(random_bytes);

        try std.Io.randomSecure(self.io, random_bytes);

        const hex_len = byte_len * 2;
        const hex = try allocator.alloc(u8, hex_len);
        const hex_chars = "0123456789abcdef";
        for (random_bytes, 0..) |byte, i| {
            hex[i * 2] = hex_chars[byte >> 4];
            hex[i * 2 + 1] = hex_chars[byte & 0x0F];
        }
        return hex;
    }

    /// 在响应中设置 CSRF Cookie。
    /// 注意：双提交模式要求客户端 JS 能读到该 cookie 并回填到请求头，
    /// 所以**不能**设 HttpOnly（否则 SPA/AJAX 永远读不到 token）。
    pub fn setCookie(self: *const Self, res: *Response, token: []const u8) !void {
        _ = try res.setCookieFull(.{
            .name = self.config.cookie_name,
            .value = token,
            .path = self.config.cookie_path,
            .secure = self.config.secure,
            .http_only = false,
            .same_site = "Strict",
        });
    }

    fn isMethodIgnored(self: *const Self, method: http.Method) bool {
        for (self.config.ignored_methods) |ignored| {
            if (method == ignored) return true;
        }
        return false;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "CsrfConfig defaults" {
    const cfg = CsrfConfig{};
    try std.testing.expectEqualStrings("csrf_token", cfg.cookie_name);
    try std.testing.expectEqualStrings("X-CSRF-Token", cfg.header_name);
    try std.testing.expectEqual(@as(usize, 32), cfg.token_length);
    try std.testing.expectEqual(@as(usize, 3), cfg.ignored_methods.len);
}

test "CsrfMiddleware isMethodIgnored" {
    const csrf = CsrfMiddleware{ .config = .{}, .io = std.testing.io };
    try std.testing.expect(csrf.isMethodIgnored(.GET));
    try std.testing.expect(csrf.isMethodIgnored(.HEAD));
    try std.testing.expect(csrf.isMethodIgnored(.OPTIONS));
    try std.testing.expect(!csrf.isMethodIgnored(.POST));
}

test "CsrfMiddleware.generateToken produces hex string" {
    const allocator = std.testing.allocator;
    const csrf = CsrfMiddleware{ .config = .{ .token_length = 16 }, .io = std.testing.io };
    const token = try csrf.generateToken(allocator);
    defer allocator.free(token);

    try std.testing.expectEqual(@as(usize, 32), token.len);
    for (token) |c| {
        const is_hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        try std.testing.expect(is_hex);
    }
}

test "CsrfMiddleware.generateToken token_length >= 128 without overflow" {
    // bug.md §1 回归：token_length 曾为 u8，byte_len*2 在 >=128 时溢出，
    // hex 分配长度归零而循环仍按原长度写入 → 堆越界。改为 usize 后必须安全。
    const allocator = std.testing.allocator;
    const csrf = CsrfMiddleware{ .config = .{ .token_length = 200 }, .io = std.testing.io };
    const token = try csrf.generateToken(allocator);
    defer allocator.free(token);
    try std.testing.expectEqual(@as(usize, 400), token.len);
}

test "CsrfMiddleware.generateToken produces different tokens" {
    const allocator = std.testing.allocator;
    const csrf = CsrfMiddleware{ .config = .{}, .io = std.testing.io };
    const t1 = try csrf.generateToken(allocator);
    defer allocator.free(t1);
    const t2 = try csrf.generateToken(allocator);
    defer allocator.free(t2);
    try std.testing.expect(!std.mem.eql(u8, t1, t2));
}
test {
    std.testing.refAllDecls(@This());
}
