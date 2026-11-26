//! 速率限制中间件 — 迁移到新架构
//!
//! **注意**：实现是「固定窗口 + 窗口过期重置」，不是滑动窗口——窗口边界处可以打出
//! 2× max_requests 的突发（例如第 59 秒把窗口用满、第 61 秒又满）。若业务需要严格
//! 平滑的速率，请改用加权固定窗口或真滑动窗口（当前 API 不保证平滑上限）。
//!
//! 修复 bug.md Part 2 P0/P1：
//! - P0：线程不安全 — records map 无锁访问 → 加 std.Io.Mutex
//! - P1：时间类型 i128/i96 不一致 → 统一用 i96（Timestamp.nanoseconds 类型）

const std = @import("std");
const http_app = @import("http_app");
const http_protocol = @import("http_protocol");

const Context = http_app.Context;
const Response = http_protocol.Response;
const Next = http_app.Next;
const Handler = http_app.Handler;

pub const RateLimitConfig = struct {
    window_seconds: u32 = 60,
    max_requests: u32 = 100,
    per_ip: bool = true,
    /// 从自定义头（如网关注入的可信 client id）读取限流标识。
    /// 仅在 trust_proxy=true 时生效——否则客户端可任意伪造该头绕过限流（P2-22）。
    identifier_header: ?[]const u8 = null,
    limit_message: []const u8 = "Rate limit exceeded",
    /// M-23：records 条目数上限（0 = 不设限）。XFF 的任意唯一值 / IPv6 大地址段
    /// 可让每个唯一 identifier 建一条记录；无上限时单窗口内 map 可无限增长。
    max_records: usize = 100_000,
    /// M-23：identifier 最大字节数，超过则截断（同一攻击者仍归同一桶）。
    max_identifier_len: usize = 64,
    /// 是否信任 X-Forwarded-For / X-Real-IP 头。
    /// false 时不读代理头——但 per_ip 仍会退化为内核 accept 得到的对端 IP
    /// （H3：默认配置不再静默失效）。
    /// true 时按 X-Real-IP → X-Forwarded-For（从右向左跳过可信代理）取真实客户端。
    trust_proxy: bool = false,
    /// trust_proxy=true 时的可信代理 IP 列表。X-Forwarded-For 从右向左扫描时，
    /// 跳过这些地址，返回第一个不可信地址（真正客户端）。为空列表则取最右值。
    /// 条目是 IP 字面量（如 "203.0.113.10"），精确匹配。
    trusted_proxies: []const []const u8 = &.{},
    /// 不受限流约束的**路径前缀**（F-13）。典型用途：健康检查、监控探针、
    /// 静态资源、登录接口——它们要么由基础设施高频调用，要么本身就有
    /// 更强的保护（验证码 / 口令错误计数）。
    ///
    /// 匹配按 `/` 段对齐：`/health` 命中 `/health` 与 `/health/live`，
    /// 但**不**命中 `/healthz`（纯字节前缀会把豁免泄漏给拼写相近的 URL）。
    /// 空列表（默认）= 所有路径都限流。
    ///
    /// 豁免的请求既不计数也不写 `X-RateLimit-*` 头——没有这几个头本身就是
    /// 「该路径不参与限流」的信号。
    ///
    /// 想要「不同路径不同阈值」而不是全豁免：本类型不提供（records 只有一个
    /// 窗口配置），但可以把另一个 `RateLimiter` 实例挂到 `RouteGroup.use` 上，
    /// 按组做独立窗口。
    exclude_paths: []const []const u8 = &.{},
};

pub const RateLimiter = struct {
    config: RateLimitConfig,
    allocator: std.mem.Allocator,
    io: std.Io,
    records: std.StringHashMapUnmanaged(Record) = .empty,
    mutex: std.Io.Mutex = .init,
    /// 上次清理过期记录的时间（纳秒）。用于周期性驱逐，防止 map 无限增长（修复 B1）。
    last_cleanup: i96 = 0,
    /// 清理时暂存待删 key 的复用缓冲。这条路径每窗口一次、且在全局锁内执行，
    /// 临时建一个 ArrayList 会让清理成本随 map 大小线性抖动（全是持锁时间）。
    cleanup_scratch: std.ArrayList([]const u8) = .empty,

    const Self = @This();

    const Record = struct {
        count: u32,
        window_start: i96, // 修复 P1：统一用 i96
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: RateLimitConfig) !Self {
        // window_seconds=0 是致命的手误：窗口长度 0 意味着每条记录在写入的
        // 同一纳秒就已过期——isRateLimitedLocked 恒为 false、updateRecordLocked
        // 每次重置、maybeCleanupLocked 立刻回收，限流器**静默失效**且无任何报错
        // ——一个为了防 DoS 而存在的防线被直接关掉。旧实现用
        // std.debug.assert 表达这个约定，ReleaseFast/ReleaseSmall 下被编译掉，
        // 生产构建里 0 窗口照样静默失效。这里改为运行时检查（无法构造出失效的
        // 限流器）；max_requests=0 也一并拒绝（语义上 = 每窗口全拒，几乎必是
        // 手误，启动即失败比吞掉所有请求好排查）。
        if (config.window_seconds == 0) return error.InvalidConfig;
        if (config.max_requests == 0) return error.InvalidConfig;
        return .{
            .config = config,
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn deinit(self: *Self) void {
        var it = self.records.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.records.deinit(self.allocator);
        self.cleanup_scratch.deinit(self.allocator);
    }

    /// 一次限流判定的结果快照。在锁内填好，锁外用于写响应头 —— 这样
    /// `next.call` 就不必在持锁状态下执行。
    const Snapshot = struct {
        limit: u32,
        remaining: u32,
        reset_unix_sec: i64,
        retry_after_s: u64,
    };

    /// 中间件入口：检查速率限制
    /// - 超限 → 写 429 响应，short-circuit
    /// - 未超限 → 更新记录，调 next
    ///
    /// **临界区绝不能包住 `next.call`**：旧实现是
    /// `lockUncancelable(); defer unlock(); ...; try next.call(ctx, res);`，
    /// 意味着整条下游管道（后续中间件、handler、DB IO、socket 写出）都在这一把
    /// 全局互斥锁里跑 —— 服务器并发度被压成 1，一个慢读客户端就能让全服停摆；
    /// handler 里再进一次限流器（嵌套 dispatch / 重试）会直接自死锁。
    /// 一个为了防 DoS 而存在的中间件，反而制造了一个更好的 DoS。
    pub fn process(self: *Self, ctx: *Context, res: *Response, next: Next) !void {
        // 豁免判定放在最前面：既不该计数，也不该因为拿不到 identifier 而误判。
        if (self.isExcluded(ctx.request.path)) {
            try next.call(ctx, res);
            return;
        }

        // ip_buf 供 peerIpString 格式化对端 IP；identifier 的生命周期只到本次
        // updateRecordLocked（内部会 dup 成键），栈缓冲足够。
        var ip_buf: [64]u8 = undefined;
        const identifier_raw = self.getIdentifier(ctx, &ip_buf) orelse {
            try next.call(ctx, res);
            return;
        };
        // M-23：截断过长的客户端可控 identifier（防海量唯一长 key 放大内存）。
        // 修复：max_identifier_len == 0 时旧代码把 identifier 截成空串，所有
        // 客户端塌缩进同一个桶（限流形同全局限流）。0 按「不限长」处理。
        const max_len = if (self.config.max_identifier_len == 0)
            identifier_raw.len
        else
            self.config.max_identifier_len;
        const identifier = identifier_raw[0..@min(identifier_raw.len, max_len)];

        // 单调时钟：墙钟（.real）被 NTP 校正/手工改时间会重置或冻结限流窗口。
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;

        // 临界区：只做「判定 + 计数 + 驱逐 + 取快照」，全部是纯内存操作。
        var snap: Snapshot = undefined;
        var limited: bool = undefined;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            limited = self.isRateLimitedLocked(identifier, now);
            if (!limited) try self.updateRecordLocked(identifier, now);
            self.maybeCleanupLocked(now);
            snap = self.snapshotLocked(identifier, now);
        }

        // 锁已释放，下面全部是锁外操作。
        try writeRateLimitHeaders(res, snap);

        if (!limited) {
            try next.call(ctx, res);
            return;
        }

        _ = res.statusCode(.too_many_requests);
        // Retry-After = 距当前窗口重置还剩多少秒（RFC 9110 §10.2.3）。
        // 栈缓冲即可：res.setHeader 内部会 dupe，没必要在 arena 上留一份。
        var retry_buf: [24]u8 = undefined;
        _ = try res.setHeader("Retry-After", std.fmt.bufPrint(&retry_buf, "{d}", .{snap.retry_after_s}) catch "1");
        try res.text(self.config.limit_message);
    }

    /// 在锁内取一份限流状态快照（调用方必须已持锁）。
    fn snapshotLocked(self: *Self, identifier: []const u8, now: i96) Snapshot {
        const limit = self.config.max_requests;
        const window_ns = @as(i96, self.config.window_seconds) * 1_000_000_000;
        // X-RateLimit-Reset 是 Unix 秒时间戳，必须用墙钟（.real）算；判定/计数用
        // 单调钟（.awake）。旧实现拿 .awake 当 Unix 秒，客户端解析出 1970 年附近
        // 的无意义值。
        const real_now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        const record = self.records.get(identifier) orelse return .{
            .limit = limit,
            .remaining = limit,
            .reset_unix_sec = @intCast(@divTrunc(real_now + @as(i96, self.config.window_seconds) * 1_000_000_000, 1_000_000_000)),
            .retry_after_s = self.config.window_seconds,
        };
        const remaining_ns = window_ns - (now - record.window_start);
        return .{
            .limit = limit,
            .remaining = if (limit > record.count) limit - record.count else 0,
            .reset_unix_sec = @intCast(@divTrunc(real_now + @max(remaining_ns, 0), 1_000_000_000)),
            .retry_after_s = if (remaining_ns <= 0)
                1
            else
                @intCast(@divTrunc(remaining_ns + 999_999_999, 1_000_000_000)),
        };
    }

    /// 周期性驱逐窗口已过期的记录，防止 records map 无限增长（修复 B1）。
    /// 攻击者轮换 X-Forwarded-For 可制造无限 key —— 无驱逐会导致内存耗尽。
    /// 清理间隔取窗口长度（至少 1 秒），在锁内调用。
    /// L-54：当前是带节流的全表 O(n) 扫描（持锁），条目到 max_records 时扫描
    /// 成本毫秒级；后续若需进一步摊薄，可把 records 分片、每 tick 只扫一片。
    fn maybeCleanupLocked(self: *Self, now: i96) void {
        const window_ns = @as(i96, self.config.window_seconds) * 1_000_000_000;
        const interval_ns = @max(window_ns, 1_000_000_000);
        if (now - self.last_cleanup < interval_ns) return;
        self.last_cleanup = now;

        // 复用成员缓冲，稳态零分配（仍然在锁内，但不做堆分配）。
        const to_remove = &self.cleanup_scratch;
        defer to_remove.clearRetainingCapacity();

        var it = self.records.iterator();
        while (it.next()) |entry| {
            if (now - entry.value_ptr.window_start >= window_ns) {
                // OOM 时停止收集，但下面仍会删掉已收集的部分——下次窗口再补。
                to_remove.append(self.allocator, entry.key_ptr.*) catch break;
            }
        }
        for (to_remove.items) |key| {
            if (self.records.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
            }
        }
    }

    /// 路径是否落在豁免前缀里（段对齐，见 `RateLimitConfig.exclude_paths`）。
    fn isExcluded(self: *const Self, path: []const u8) bool {
        for (self.config.exclude_paths) |prefix| {
            const p = std.mem.trimEnd(u8, prefix, "/");
            // 空前缀（"/" 或 ""）等于全部豁免：显式写出来的意图，照做。
            if (p.len == 0) return true;
            if (!std.mem.startsWith(u8, path, p)) continue;
            if (path.len == p.len or path[p.len] == '/') return true;
        }
        return false;
    }

    /// 解析客户端标识。返回的切片生命期：
    ///   - 头值 → 指向请求 head 字节（updateRecordLocked 会 dup 成键，安全）；
    ///   - peerIpString → 指向 `buf`（调用方栈上，同样只在本次判定内使用，安全）。
    fn getIdentifier(self: *const Self, ctx: *Context, buf: []u8) ?[]const u8 {
        if (self.config.identifier_header) |header_name| {
            // P2-22：identifier_header 模式直接返回客户端可控的头值——
            // 攻击者任意伪造该头即能为每个请求换一个新 identifier，直接绕过限流。
            // 只有在信任上游代理（trust_proxy=true）时才该信这个头；否则跳过，
            // 交给下方 per_ip / global 逻辑处理。
            if (self.config.trust_proxy) {
                if (ctx.request.getHeader(header_name)) |v| {
                    if (v.len > 0) return v;
                }
            } else {
                std.log.debug("rate limiter: identifier_header set but trust_proxy=false, ignoring client-controlled header", .{});
            }
        }
        if (self.config.per_ip) {
            if (self.config.trust_proxy) {
                // 信任代理头的场景：X-Real-IP 由最近一跳可信代理写入。
                if (ctx.request.getHeader("X-Real-IP")) |ip| {
                    if (ip.len > 0) return ip;
                }
                // M8：X-Forwarded-For 是「客户端, 代理1, 代理2, …」链，最左是原始
                // 客户端、最右是最近一跳代理。旧实现取最左值，客户端自报地址即可
                // 每请求生成新键绕过限流——必须从右向左跳过可信代理再取第一个
                // 不可信地址，才是真正的客户端。
                if (ctx.request.getHeader("X-Forwarded-For")) |xff| {
                    // 解析结果可能为空（畸形 XFF，如 "1.2.3.4, " 或纯空白）：
                    // 不能拿空串当 identifier——所有这类请求会挤进同一个桶，
                    // 一个畸形头就能让全站互踢。空则继续回退到对端 IP。
                    const client = proxyChainClient(xff, self.config.trusted_proxies);
                    if (client.len > 0) return client;
                }
                // 没有代理头：退回对端 IP。
            }
            // 非信任代理场景（默认 trust_proxy=false）：不读任何代理头（客户端可
            // 伪造），用内核 accept 得到的对端 IP——这是架构上唯一不可伪造的地址
            // （修复 H3：per_ip 默认配置不再静默失效）。
            if (ctx.peerIpString(buf)) |ip| return ip;
            // 无对端地址（Unix socket / 单元测试手工构造的 Context）：返回 null，
            // process 跳过限流（此时无从识别客户端，全局限流会误伤所有连接）。
            return null;
        }
        return "global";
    }

    /// X-Forwarded-For 从右向左扫描：跳过可信代理集合，返回第一个不可信地址。
    /// 全部地址都在可信集合内（或只有代理一跳）时回退到最右值。无逗号时即整体。
    /// 跳过空 entry（尾随逗号 / 纯空白）；整条链为空时返回 ""，由调用方回退。
    fn proxyChainClient(xff: []const u8, trusted: []const []const u8) []const u8 {
        var fallback: []const u8 = "";
        var end: usize = xff.len;
        while (true) {
            const comma = std.mem.lastIndexOfScalar(u8, xff[0..end], ',');
            const start = if (comma) |c| c + 1 else 0;
            const entry = std.mem.trim(u8, xff[start..end], " \t");
            if (entry.len == 0) {
                if (comma == null) break;
                end = comma.?;
                continue;
            }
            if (fallback.len == 0) fallback = entry;
            var is_trusted = false;
            for (trusted) |t| {
                if (std.mem.eql(u8, t, entry)) {
                    is_trusted = true;
                    break;
                }
            }
            if (!is_trusted) return entry;
            if (comma == null) break;
            end = comma.?;
        }
        return fallback;
    }

    fn isRateLimitedLocked(self: *Self, identifier: []const u8, now: i96) bool {
        const window_ns = @as(i96, self.config.window_seconds) * 1_000_000_000;
        if (self.records.get(identifier)) |record| {
            if (now - record.window_start < window_ns) {
                return record.count >= self.config.max_requests;
            }
        }
        return false;
    }

    fn updateRecordLocked(self: *Self, identifier: []const u8, now: i96) !void {
        const window_ns = @as(i96, self.config.window_seconds) * 1_000_000_000;

        if (self.records.getPtr(identifier)) |record| {
            if (now - record.window_start >= window_ns) {
                record.* = .{ .count = 1, .window_start = now };
            } else {
                record.count += 1;
            }
        } else {
            // M-23：满员时采样驱逐一条旧记录（优先已过期者，否则取遍历到的
            // 前若干条中最旧的），避免 records 随唯一 identifier 无限增长。
            if (self.config.max_records != 0 and self.records.count() >= self.config.max_records) {
                var best_key: ?[]const u8 = null;
                var best_start: i96 = std.math.maxInt(i96);
                var scanned: usize = 0;
                var it = self.records.iterator();
                while (it.next()) |entry| {
                    const start = entry.value_ptr.window_start;
                    if (start < best_start) {
                        best_start = start;
                        best_key = entry.key_ptr.*;
                    }
                    scanned += 1;
                    if (scanned >= 32) break;
                }
                if (best_key) |k| {
                    if (self.records.fetchRemove(k)) |kv| self.allocator.free(kv.key);
                }
            }
            const key_dup = try self.allocator.dupe(u8, identifier);
            errdefer self.allocator.free(key_dup);
            try self.records.put(self.allocator, key_dup, .{
                .count = 1,
                .window_start = now,
            });
        }
    }
};

/// 写 X-RateLimit-* 响应头。**锁外**调用（入参是锁内取好的快照）。
/// 用 `setHeader` 而非 `header`：后者是追加语义，同一响应上跑两次限流器
/// （中间件链里注册重复 / 嵌套 dispatch）会写出两组同名头。
fn writeRateLimitHeaders(res: *Response, snap: RateLimiter.Snapshot) !void {
    var buf: [24]u8 = undefined;
    _ = try res.setHeader("X-RateLimit-Limit", std.fmt.bufPrint(&buf, "{d}", .{snap.limit}) catch "0");
    var buf2: [24]u8 = undefined;
    _ = try res.setHeader("X-RateLimit-Remaining", std.fmt.bufPrint(&buf2, "{d}", .{snap.remaining}) catch "0");
    var buf3: [24]u8 = undefined;
    _ = try res.setHeader("X-RateLimit-Reset", std.fmt.bufPrint(&buf3, "{d}", .{snap.reset_unix_sec}) catch "0");
}

// ===========================================================================
// Tests
// ===========================================================================

test "RateLimiter within limit not rate-limited" {
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 60,
        .max_requests = 5,
        .per_ip = false,
    });
    defer rl.deinit();

    // 模拟 3 次请求
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        try rl.updateRecordLocked("global", std.Io.Timestamp.now(std.testing.io, .real).nanoseconds);
    }

    const now = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
    try std.testing.expect(!rl.isRateLimitedLocked("global", now));
}

test "RateLimiter exceeding limit is rate-limited" {
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 60,
        .max_requests = 3,
        .per_ip = false,
    });
    defer rl.deinit();

    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        try rl.updateRecordLocked("global", std.Io.Timestamp.now(std.testing.io, .real).nanoseconds);
    }

    const now = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
    try std.testing.expect(rl.isRateLimitedLocked("global", now));
}

test "RateLimiter window expiry resets limit" {
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 1,
        .max_requests = 2,
        .per_ip = false,
    });
    defer rl.deinit();

    const now = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
    try rl.updateRecordLocked("global", now);
    try rl.updateRecordLocked("global", now);
    try std.testing.expect(rl.isRateLimitedLocked("global", now));

    // 窗口过期后（模拟 2 秒后的时间戳）
    const future_ns = now + @as(i96, 2) * 1_000_000_000;
    try std.testing.expect(!rl.isRateLimitedLocked("global", future_ns));
}

test "RateLimiter multiple identifiers are independent" {
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 60,
        .max_requests = 2,
        .per_ip = false,
    });
    defer rl.deinit();

    const now = std.Io.Timestamp.now(std.testing.io, .real).nanoseconds;
    try rl.updateRecordLocked("client_a", now);
    try rl.updateRecordLocked("client_a", now);
    try std.testing.expect(rl.isRateLimitedLocked("client_a", now));

    // client_b 不受影响
    try std.testing.expect(!rl.isRateLimitedLocked("client_b", now));
}

test {
    std.testing.refAllDecls(@This());
}

// ── trust_proxy 闸门测试（fix.md §二.7）────────────────────────

/// 构建带指定 head_bytes 的 Request，用于 getIdentifier 测试。
fn makeRateReq(head_bytes: []const u8) http_protocol.Request {
    return .{
        .method = .GET,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = head_bytes,
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
}

/// 构建最小 Context，用于 RateLimiter.getIdentifier 测试。
/// state / config 分配在 arena 上，生命周期随 arena。
fn makeRateCtx(arena: std.mem.Allocator, req: *http_protocol.Request, peer_ip: ?std.Io.net.IpAddress) Context {
    const state_ptr = arena.create(http_app.RequestState) catch unreachable;
    state_ptr.* = .{ .arena = arena };
    const cfg_ptr = arena.create(http_app.RequestConfig) catch unreachable;
    cfg_ptr.* = .{};
    return .{
        .request = req,
        .state = state_ptr,
        .config = cfg_ptr,
        .arena = arena,
        .io = std.testing.io,
        .peer_ip = peer_ip,
    };
}

const v4 = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 203, 0, 113, 195 }, .port = 4321 } };

test "trust_proxy=true: X-Real-IP 优先于 X-Forwarded-For" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Real-IP: 10.0.0.1\r\nX-Forwarded-For: 192.168.0.1, 10.0.0.2\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{ .per_ip = true, .trust_proxy = true });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("10.0.0.1", id.?);
}

test "M8: X-Forwarded-For 从右向左取（不再取最左易伪造值）" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Forwarded-For: 192.168.0.1, 10.0.0.2\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{ .per_ip = true, .trust_proxy = true });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    // 无可信代理列表：取最右值（最近一跳代理写入的唯一可信地址）
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("10.0.0.2", id.?);
}

test "M8: X-Forwarded-For 跳过可信代理取真正客户端" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Forwarded-For: 192.168.0.1, 203.0.113.10, 10.0.0.2\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .per_ip = true,
        .trust_proxy = true,
        .trusted_proxies = &.{"10.0.0.2"},
    });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    // 从右向左：10.0.0.2 可信跳过，203.0.113.10 不可信 -> 真正的客户端
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("203.0.113.10", id.?);
}

test "proxyChainClient 全部可信时回退最右值" {
    // 模拟客户端、两级代理都在可信集合内（内网最简部署）
    try std.testing.expectEqualStrings("10.0.0.2", RateLimiter.proxyChainClient("10.0.0.1, 10.0.0.2", &.{ "10.0.0.1", "10.0.0.2" }));
}

test "H3: trust_proxy=false 且带内核 peer_ip 时按对端 IP 限流" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Forwarded-For: 192.168.0.1\r\nX-Real-IP: 10.0.0.1\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, v4);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{ .per_ip = true, .trust_proxy = false });
    defer rl.deinit();
    // 不信任代理头 → 不用 X-Real-IP/Forwarded-For，用内核 accept 的对端 IP（H3 修复）
    var buf: [64]u8 = undefined;
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("203.0.113.195", id.?);
}

test "trust_proxy=false 且无对端地址：返回 null（跳过限流）" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Forwarded-For: 192.168.0.1\r\nX-Real-IP: 10.0.0.1\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{ .per_ip = true, .trust_proxy = false });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    try std.testing.expect(rl.getIdentifier(&ctx, &buf) == null);
}

test "per_ip=false: 返回 global 标识" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Forwarded-For: 192.168.0.1\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{ .per_ip = false, .trust_proxy = false });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("global", id.?);
}

test "P2-22: identifier_header 在 trust_proxy=false 时被忽略（防伪造绕过）" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Client-Id: attacker-rotating-value\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    // identifier_header 设了，但 trust_proxy=false → 不信客户端头，回退到 global
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .identifier_header = "X-Client-Id",
        .per_ip = false,
        .trust_proxy = false,
    });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("global", id.?);
}

test "P2-22: identifier_header 在 trust_proxy=true 时生效" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var req = makeRateReq("GET / HTTP/1.1\r\nX-Client-Id: tenant-42\r\n\r\n");
    var ctx = makeRateCtx(arena.allocator(), &req, null);
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .identifier_header = "X-Client-Id",
        .per_ip = false,
        .trust_proxy = true,
    });
    defer rl.deinit();
    var buf: [64]u8 = undefined;
    const id = rl.getIdentifier(&ctx, &buf);
    try std.testing.expect(id != null);
    try std.testing.expectEqualStrings("tenant-42", id.?);
}

test "畸形 X-Forwarded-For 不产生空 identifier（回退对端 IP）" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 纯空白 / 只剩逗号：解析结果为空串。空串当 key 会让所有畸形请求挤进
    // 同一个桶，一个畸形头就能让全站互踢——必须回退到对端 IP。
    for ([_][]const u8{
        "GET / HTTP/1.1\r\nX-Forwarded-For:    \r\n\r\n",
        "GET / HTTP/1.1\r\nX-Forwarded-For: ,  \r\n\r\n",
    }) |raw| {
        var req = makeRateReq(raw);
        var ctx = makeRateCtx(arena.allocator(), &req, v4);
        var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
            .per_ip = true,
            .trust_proxy = true,
        });
        defer rl.deinit();
        var buf: [64]u8 = undefined;
        const id = rl.getIdentifier(&ctx, &buf);
        try std.testing.expect(id != null);
        try std.testing.expectEqualStrings("203.0.113.195", id.?);
    }
}

// ── F-13：按路径前缀豁免 ───────────────────────────────────────────

fn makeExcludedReq(path: []const u8) http_protocol.Request {
    return .{
        .method = .GET,
        .target = path,
        .path = path,
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "GET / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
}

/// 跑一次完整的 `process`，返回响应文本（状态行 + 头 + body）。
fn runProcess(
    rl: *RateLimiter,
    arena: std.mem.Allocator,
    path: []const u8,
    buf: []u8,
) ![]const u8 {
    var req = makeExcludedReq(path);
    var ctx = makeRateCtx(arena, &req, null);
    var writer = std.Io.Writer.fixed(buf);
    var res = Response.init(arena, http_protocol.Sink.testSink(&writer));
    defer res.deinit();
    const next = Next.root(&.{}, Handler.fromFn(struct {
        fn h(_: *Context, r: *Response) !void {
            try r.text("ok");
        }
    }.h));
    try rl.process(&ctx, &res, next);
    return buf[0..writer.end];
}

test "F-13: exclude_paths 命中的路径完全跳过限流" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // max_requests=1：第二个非豁免请求就该 429。
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 60,
        .max_requests = 1,
        .per_ip = false,
        .exclude_paths = &.{"/health"},
    });
    defer rl.deinit();

    var buf: [512]u8 = undefined;
    // 豁免路径连打 3 次都不限流，也不写 X-RateLimit-* 头
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const r = try runProcess(&rl, arena.allocator(), "/health", &buf);
        try std.testing.expect(std.mem.indexOf(u8, r, "200") != null);
        try std.testing.expect(std.mem.indexOf(u8, r, "X-RateLimit-Limit") == null);
    }

    // 非豁免路径：第 1 次放过，第 2 次 429
    const ok = try runProcess(&rl, arena.allocator(), "/api/users", &buf);
    try std.testing.expect(std.mem.indexOf(u8, ok, "200") != null);
    const limited = try runProcess(&rl, arena.allocator(), "/api/users", &buf);
    try std.testing.expect(std.mem.indexOf(u8, limited, "429") != null);

    // 限流触发后，豁免路径依然畅通（没有被挤进同一个桶）
    const still_ok = try runProcess(&rl, arena.allocator(), "/health", &buf);
    try std.testing.expect(std.mem.indexOf(u8, still_ok, "200") != null);
}

test "F-13: 豁免前缀按段对齐（/health 不豁免 /healthz）" {
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 60,
        .max_requests = 1,
        .per_ip = false,
        .exclude_paths = &.{ "/health", "/api/v1/auth/login" },
    });
    defer rl.deinit();

    try std.testing.expect(rl.isExcluded("/health"));
    try std.testing.expect(rl.isExcluded("/health/live"));
    try std.testing.expect(rl.isExcluded("/api/v1/auth/login"));
    // 段不对齐的话，/healthz 会白拿豁免——一个拼写相近的 URL 就绕过了限流
    try std.testing.expect(!rl.isExcluded("/healthz"));
    try std.testing.expect(!rl.isExcluded("/api/v1/users"));
}

test "F-13: exclude_paths 为空时全部限流（默认行为不变）" {
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{
        .window_seconds = 60,
        .max_requests = 1,
        .per_ip = false,
    });
    defer rl.deinit();
    try std.testing.expect(!rl.isExcluded("/health"));
    try std.testing.expect(!rl.isExcluded("/"));
}

test "空 entry 被跳过，取左侧真正客户端" {
    // 尾随逗号/空白：最右 entry 为空，应继续往左找到 198.51.100.7
    try std.testing.expectEqualStrings(
        "198.51.100.7",
        RateLimiter.proxyChainClient("198.51.100.7, 203.0.113.10,   ", &.{"203.0.113.10"}),
    );
}

test "init 拒绝 window_seconds=0 / max_requests=0（回归：ReleaseFast 下 assert 被编译掉、限流静默失效）" {
    try std.testing.expectError(error.InvalidConfig, RateLimiter.init(std.testing.allocator, std.testing.io, .{ .window_seconds = 0, .max_requests = 10 }));
    try std.testing.expectError(error.InvalidConfig, RateLimiter.init(std.testing.allocator, std.testing.io, .{ .window_seconds = 60, .max_requests = 0 }));
    var rl = try RateLimiter.init(std.testing.allocator, std.testing.io, .{ .window_seconds = 1, .max_requests = 1, .per_ip = false });
    rl.deinit();
}
