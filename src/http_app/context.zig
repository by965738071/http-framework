//! 请求上下文 — 拆分 God Object（回应 bug.md §4）
//!
//! 原来的 RequestContext 一个 struct 持有 24 个字段、4 种所有权模型。
//! 现在拆成三个对象：
//!
//! - `Request`（不可变）：解析结果，从 http_protocol 层 re-export
//! - `RequestState`（可变）：路由输出 + 中间件通讯槽 + 连接状态
//! - `RequestConfig`（只读共享指针）：配置注入
//!
//! Context 是 handler / middleware 看到的完整类型，组合了这三者。
//! deinit 只需释放 RequestState，不需要 4 种所有权规则的 if-else 链。

const std = @import("std");

const http_protocol = @import("http_protocol");
pub const Request = http_protocol.Request;

const error_mod = @import("error.zig");
pub const AppError = error_mod.AppError;
const Services = @import("services.zig").Services;

/// 连接劫持钩子（如 WebSocket 升级）。
///
/// handler 通过 `ctx.hijack(...)` 注册后，ConnectionRunner 在 dispatch 结束、
/// **不发送常规响应**的前提下，把裸 `*std.Io.Reader` / `*std.Io.Writer`
/// 交给 `run` 回调；回调负责写协议切换响应并接管连接（跑帧循环等）。
/// 回调返回即视为连接结束，keep-alive 循环随之退出。
///
/// 这是**协议无关**的原语：http_app 不依赖 http_websocket（避免循环依赖），
/// WebSocket 只是它的一个使用者。
pub const Hijack = struct {
    /// 用户上下文（回调实现自行 @ptrCast 回具体类型）。
    ctx: *anyopaque,
    /// 接管裸连接。allocator 是连接级 gpa（非 arena），回调内分配需自行释放。
    run: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        allocator: std.mem.Allocator,
    ) anyerror!void,
};

/// 路径参数存储 —— 小型内联数组（性能优化）。
///
/// REST 路由参数通常 0-2 个，极少超过几个。HashMap 的哈希+桶分配在这个
/// 绝对热路径上得不偿失，改用固定容量内联数组：get/put 就是几次 eql 比较，
/// 零分配（key/value 切片指向 trie/arena，本结构只存指针）。
/// 容量 16 足够——router 已限制路径段数 ≤64，参数数 ≤ 段数，实际远小于 16。
pub const PathParams = struct {
    pub const CAP = 16;
    keys: [CAP][]const u8 = undefined,
    values: [CAP][]const u8 = undefined,
    len: usize = 0,

    pub fn put(self: *PathParams, key: []const u8, value: []const u8) !void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (std.mem.eql(u8, self.keys[i], key)) {
                self.values[i] = value;
                return;
            }
        }
        // 问题：溢出时旧代码返回无信息的 error.TooManyPathParams，trie 匹配处的
        // `catch continue` 会把它洗成「放弃分支 → 静默 404」，真正的病因
        // （不变量被破坏）永远看不到。
        // 原因：溢出是「不该发生」的不变量违反——注册期已拒绝参数数超过 CAP 的
        // pattern（trie.zig 的 MAX_PATTERN_PARAMS == CAP，validatePattern 里
        // `n == names.len` 直接 error.InvalidRoute），单次匹配的 put 次数不可能
        // 超过 CAP；且 Zig 错误集不能带 payload，错误号天然带不了实际参数数。
        // 修法：显式 panic 并带实际参数数与 CAP，对齐 zio_server.zig 配对校验的
        // panic 风格。保留 `!void` 签名不变：调用方（trie 的 catch continue、
        // 测试的 try）无需任何改动，该错误分支实际已不可达。
        if (self.len >= CAP) std.debug.panic(
            "PathParams.put: 第 {d} 个路径参数超出容量上限 CAP={d}" ++
                "（不变量违反：注册期已拒绝参数数超过 CAP 的 pattern，见 trie.zig MAX_PATTERN_PARAMS）",
            .{ self.len + 1, CAP },
        );
        self.keys[self.len] = key;
        self.values[self.len] = value;
        self.len += 1;
    }

    pub fn get(self: *const PathParams, key: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (std.mem.eql(u8, self.keys[i], key)) return self.values[i];
        }
        return null;
    }

    /// 移除某个 key（swap-remove，顺序无关）。返回是否移除到。
    /// 供 trie 匹配回溯时撤销 param 绑定。
    pub fn remove(self: *PathParams, key: []const u8) bool {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (std.mem.eql(u8, self.keys[i], key)) {
                self.len -= 1;
                self.keys[i] = self.keys[self.len];
                self.values[i] = self.values[self.len];
                return true;
            }
        }
        return false;
    }

    pub fn deinit(self: *PathParams) void {
        self.len = 0;
    }

    /// 清空所有绑定（保留容量）。供 router 在 HEAD→GET 回退前撤销上一轮残留参数（P2-6）。
    pub fn clear(self: *PathParams) void {
        self.len = 0;
    }
};

/// 请求级可变状态（每个请求一个实例）。
pub const RequestState = struct {
    /// 请求级分配器（生产上是连接复用的 request arena；测试里可为任意 allocator）。
    /// setUserData 用它分配链表节点；节点随 arena reset 统一回收，不单独 free。
    arena: std.mem.Allocator,
    path_params: PathParams = .{},
    user_data: ?*UserData = null,
    route_pattern: ?[]const u8 = null,
    /// 405 时的 Allow 头值（逗号分隔的方法名）。由 router 在方法不匹配时填充，
    /// methodNotAllowedHandler 读取并写入响应头（修复 F4：405 缺 Allow）。
    allow_header: ?[]const u8 = null,
    /// 已缓冲的请求体（fix.md §四.7：Request 不可变，body 缓存移到 State）。
    /// readBody 首次调用后缓存于此，后续调用直接返回。
    body_buffer: ?[]const u8 = null,
    /// H-6：readBody 是否已尝试过（成功或失败都算）。成功时 body_buffer 非
    /// null、失败时 body_read_error 缓存首个错误——readBody 入口据此短路
    /// 二次调用，不再进入 readBodyInto（std 的 streaming reader 只能构造
    /// 一次，重入 = std 断言 panic / 内存级 UB，远程一条请求即可触发）。
    body_read_attempted: bool = false,
    /// H-6：readBody 首次失败的错误缓存。与 body_read_attempted 同时置位；
    /// 二次调用直接返回它（同型错误，调用方已有的 catch 分支语义不变）。
    body_read_error: ?anyerror = null,
    /// readBody 遇到 BodyTooLarge 时置位。ConnectionRunner 在 flush 前检查
    /// 此 flag，自动置 res.keep_alive=false——避免使用者忘记关连接导致
    /// chunked 残留字节污染下一个请求（请求走私）。
    body_too_large: bool = false,
    /// 连接劫持钩子（WebSocket 升级等）。handler 设置后 ConnectionRunner
    /// 跳过常规响应并把裸连接交给 hijack.run。
    hijack: ?Hijack = null,

    pub fn deinit(self: *RequestState) void {
        // path_params: 内联数组，key/value 切片指向 trie/arena，无需释放内存。
        self.path_params.deinit();

        // user_data: 节点由 self.arena 分配、这里用同一个 self.arena 释放，
        // 不存在分配/释放 allocator 不匹配的风险。arena 分配器下 destroy 是 no-op
        // （随 arena reset 统一回收）；裸 allocator（如测试）下正常释放节点。
        // 注：ud.ptr 指向的数据由调用方拥有（通常是 arena），不在此释放。
        var node = self.user_data;
        self.user_data = null;
        while (node) |ud| {
            const next = ud.next;
            self.arena.destroy(ud);
            node = next;
        }
    }

    /// 复用同一个 State 结构（连接层 keep-alive 热路径）：先释放上一轮的
    /// user_data 链表，再重置为干净的初始状态并绑定新的请求 arena。
    /// `deinit` + 覆写比逐字段清零更可靠——新增字段自动获得正确默认值。
    pub fn reset(self: *RequestState, arena: std.mem.Allocator) void {
        self.deinit();
        self.* = .{ .arena = arena };
    }

    /// 按类型索引的中间件通讯槽。
    pub fn getUserData(self: *const RequestState, comptime T: type) ?*T {
        var node = self.user_data;
        while (node) |ud| {
            if (std.mem.eql(u8, ud.key, @typeName(T))) {
                return @ptrCast(@alignCast(ud.ptr));
            }
            node = ud.next;
        }
        return null;
    }

    /// 设置中间件通讯槽（按类型索引，不覆盖其它类型的槽）。
    /// 同类型重复设置时原地更新 ptr，不产生孤儿节点（与 PathParams.put 对齐）。
    /// 链表节点用 self.arena 分配，随 arena 统一回收。
    pub fn setUserData(self: *RequestState, comptime T: type, ptr: *T) !void {
        const key = @typeName(T);
        var node = self.user_data;
        while (node) |ud| {
            if (std.mem.eql(u8, ud.key, key)) {
                ud.ptr = @ptrCast(ptr);
                return;
            }
            node = ud.next;
        }
        const new_node = try self.arena.create(UserData);
        new_node.* = .{
            .key = key,
            .ptr = @ptrCast(ptr),
            .next = self.user_data,
        };
        self.user_data = new_node;
    }

    /// 推荐入口：取得类型 T 的请求级载体；不存在时在请求 arena 上分配（零值初始化）
    /// 并挂链，同类型永远返回同一指针（幂等）。相比手写 create+set，
    /// payload 由框架分配在 arena 上，消除「挂栈上临时变量」的悬垂风险。
    pub fn slot(self: *RequestState, comptime T: type) !*T {
        if (self.getUserData(T)) |existing| return existing;
        const fresh = try self.arena.create(T);
        fresh.* = std.mem.zeroes(T);
        errdefer self.arena.destroy(fresh);
        try self.setUserData(T, fresh);
        return fresh;
    }
};

/// 用户数据槽位 — 按类型索引的不透明指针。
/// 键用 @typeName 字符串比较：同形状的匿名类型在编译器层就是同一类型实体，
/// 不存在冲突；指针式键（`&T`）在本编译器上 comptime 地址不保证运行时唯一，已否决。
pub const UserData = struct {
    key: []const u8,
    ptr: *anyopaque,
    next: ?*UserData = null,
};

/// 配置视图（全局共享，不可变）。
/// 回应 bug.md §4：配置不再平铺到每个请求。
pub const RequestConfig = struct {
    /// 全局 body 上限（字节）。`Context.readBody(0)`（未显式传 limit）时取
    /// 此值——M-19 修复前它是没有任何读取方的死配置，现在由 readBody 消费。
    /// 生产路径由 ConnectionRunner 从 `Config.body.size_limit` 注入
    /// （`Config.validate` 保证后者非 0）；缺省 0 = 裸测试 Context 下回退到
    /// readBodyInto 的 HARD_BODY_CAP。
    body_size_limit: u64 = 0,
};

/// 完整上下文 — handler / middleware 看到的类型。
pub const Context = struct {
    /// Request 不可变（fix.md §四.7：解析结果不应被中间件/handler 修改）。
    /// body 缓存由 RequestState.body_buffer 承载，readBody 经 Context 走 State。
    request: *const Request,
    state: *RequestState,
    config: *const RequestConfig,
    arena: std.mem.Allocator,
    io: std.Io,
    /// 应用级服务容器（进程级单例，如 SessionManager/Logger/ORM Store）。
    /// 由 Server 注入；handler 通过 ctx.service(T) 取回，脱离全局变量。
    /// 可能为 null（未注入服务时，如部分单元测试）。
    services: ?*const Services = null,
    /// 对端 IP 地址（内核 accept 时获得，不可伪造）。
    /// 由后端（如 zio_server）注入；单元测试手工构造 Context 时为 null。
    /// per-IP 限流 / 审计日志 / Geofence 必须优先用它，而不是可伪造的代理头（H3/M8）。
    peer_ip: ?std.Io.net.IpAddress = null,

    /// 对端 IP 的稳定字符串形式（不含端口），适合做 per-IP 限流键 / 审计日志：
    ///   - IPv4 → 点分十进制，如 "203.0.113.195"
    ///   - IPv6 → 16 字节大端序的低位十六进制（RFC-5952 压缩省略，但无歧义且稳定）
    /// 无对端地址时为 null；缓冲区不够时返回 null，调用方给足 ≥ 64 字节。
    pub fn peerIpString(self: *const Context, buf: []u8) ?[]const u8 {
        const ip = self.peer_ip orelse return null;
        var w = std.Io.Writer.fixed(buf);
        switch (ip) {
            .ip4 => |a| w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch return null,
            .ip6 => |a| {
                for (a.bytes) |b| w.print("{x:0>2}", .{b}) catch return null;
            },
        }
        return w.buffered();
    }

    /// 取回某类型的应用级服务，未注册或未注入服务容器时返回 null。
    /// 用法：`const sm = ctx.service(SessionManager) orelse return error...;`
    pub fn service(self: *const Context, comptime T: type) ?*T {
        const svc = self.services orelse return null;
        return svc.get(T);
    }

    /// 读取请求体。首次调用从 streaming body 读取并存入 state.body_buffer；
    /// 后续调用直接返回缓存的 buffer。handler/中间件应通过此方法读 body，
    /// 而非 ctx.request.readBody()（Request 已不可变，不再提供 readBody）。
    ///
    /// **签名变更（M-20）**：不再接受 allocator 参数，内部固定用请求 arena
    /// （`self.arena`）。迁移：`ctx.readBody(ctx.arena, N)` → `ctx.readBody(N)`。
    /// 缓冲随请求 arena 生命周期回收（请求结束 arena reset 统一归还，不单独
    /// free）——旧签名允许传 gpa，而 buffer 与 4 KiB transfer buffer 都挂在该
    /// allocator 上永不释放，每请求必泄漏；现在从签名上杜绝这条路。
    ///
    /// **`limit` 语义（M-19）**：`0` = 未指定 → 默认取全局
    /// `self.config.body_size_limit`（生产路径由 ConnectionRunner 从
    /// `Config.body.size_limit` 注入，`Config.validate` 保证非 0）。显式传值
    /// 可按路由收紧（如登录接口 64 KiB）；框架**不做**「不得越过全局限制」的
    /// 强制钳制——传更大值即绕过全局上限，这是调用方自律契约，需要硬保证时
    /// 在中间件里对照 `config.body_size_limit` 自查。
    ///
    /// **失败后不得重试（H-6）**：首次调用失败时缓存错误并置位
    /// `state.body_read_attempted`，二次调用直接返回缓存的首个错误，不再进入
    /// `readBodyInto`——std 的 streaming reader 只能构造一次，重入会在
    /// `readerExpectContinue` 的 std 断言上 panic（Debug/ReleaseSafe，一条远程
    /// 请求打死整个进程）或退化为内存级 UB（ReleaseFast）。典型触发：中间件
    /// 先 readBody 失败后放行、handler 再读，或 handler catch 413 后换更大
    /// limit 重试。
    pub fn readBody(self: *Context, limit: u64) ![]const u8 {
        if (self.state.body_buffer) |buf| return buf;
        // H-6：首读已失败（attempted 置位、无缓存 buffer）→ 返回缓存的首个
        // 错误并短路。orelse 兜底理论上不可达（两个状态位同时置位），仅防
        // 外部手工构造 State 时字段不一致。
        if (self.state.body_read_attempted) {
            return self.state.body_read_error orelse error.BodyAlreadyRead;
        }
        self.state.body_read_attempted = true;
        // M-19：limit=0 表示「未显式指定」，回退到全局配置上限。
        const effective_limit: u64 = if (limit == 0) self.config.body_size_limit else limit;
        const buf = self.request.readBodyInto(self.arena, effective_limit) catch |err| {
            // 首个失败存档：后续 readBody 一律短路到这里返回的同一错误（H-6）。
            self.state.body_read_error = err;
            // BodyTooLarge 时标记，让 ConnectionRunner 自动关连接——
            // chunked 超限的残留 body std 不排空，复用连接会走私。
            // 使用者无需在每个 handler 里记得 res.keep_alive=false。
            if (err == error.BodyTooLarge) self.state.body_too_large = true;
            return err;
        };
        self.state.body_buffer = buf;
        return buf;
    }

    /// 便捷方法：获取路径参数（原始，未解码）
    pub fn param(self: *const Context, name: []const u8) ?[]const u8 {
        return self.state.path_params.get(name);
    }

    /// 便捷方法：获取路径参数并按 **RFC 3986** 解码（`%XX`→字节，`+` 保持
    /// 字面量，用 ctx.arena）。非法 `%` 序列原样保留（不报错），参数不存在
    /// 返回 null。
    ///
    /// 为什么不用 form 语义（`+`→空格）：那是 `queryDecoded` / `formDecoded`
    /// 的规则，只适用于 application/x-www-form-urlencoded。RFC 3986 把 `+`
    /// 列为 sub-delims，在路径段里就是普通字符——`/files/a+b.txt` 若按 form
    /// 解成 `a b.txt`，这个文件名就永远取不到。
    ///
    /// `param` 保持返回原始值：trie 匹配时把路径段原样塞进 PathParams，改成
    /// 匹配期解码会破坏现有调用方（http_static 依赖原始段做 `..` 与前缀校验，
    /// 且「先校验再解码」正是它防路径穿越的顺序），也会让 match 在热路径上
    /// 为每个请求分配。解码因此推迟到真正要用的这一刻。
    pub fn paramDecoded(self: *const Context, name: []const u8) !?[]const u8 {
        const raw = self.state.path_params.get(name) orelse return null;
        return try http_protocol.urlDecodePath(self.arena, raw);
    }

    /// 便捷方法：获取请求头
    pub fn header(self: *const Context, name: []const u8) ?[]const u8 {
        return self.request.getHeader(name);
    }

    /// 便捷方法：获取 query 参数（原始，未解码）
    pub fn query(self: *const Context, key: []const u8) ?[]const u8 {
        return self.request.getQuery(key);
    }

    /// 便捷方法：获取 query 参数并解码（`+`→空格、`%XX`→字节，用 ctx.arena）。
    pub fn queryDecoded(self: *const Context, key: []const u8) !?[]const u8 {
        return self.request.getQueryDecoded(self.arena, key);
    }

    /// 便捷方法：读 body 后获取表单字段（原始，未解码）。
    /// 读取的 body 缓冲在 state.body_buffer（streaming body 经 readBody 缓冲）。
    /// `limit` 语义同 `readBody`：0 = 用全局 `config.body_size_limit`。
    pub fn form(self: *Context, key: []const u8, limit: u64) !?[]const u8 {
        const body = try self.readBody(limit);
        return Request.getFormFrom(body, key);
    }

    /// 便捷方法：读 body 后获取表单字段并解码（urlencoded）。
    /// `limit` 语义同 `readBody`：0 = 用全局 `config.body_size_limit`。
    pub fn formDecoded(self: *Context, key: []const u8, limit: u64) !?[]const u8 {
        const body = try self.readBody(limit);
        return Request.getFormDecodedFrom(self.arena, body, key);
    }

    /// 当前 Unix 时间毫秒（墙钟，FRICTION F-22 收口）。
    /// 限流等需要单调性的场景用 `std.Io.Timestamp.now(self.io, .awake)`。
    pub fn nowMs(self: *const Context) i64 {
        return @import("util.zig").nowMs(self.io);
    }

    /// 便捷方法：中间件通讯槽
    pub fn getUserData(self: *const Context, comptime T: type) ?*T {
        return self.state.getUserData(T);
    }

    pub fn setUserData(self: *Context, comptime T: type, ptr: *T) !void {
        try self.state.setUserData(T, ptr);
    }

    /// 注册连接劫持钩子（WebSocket 升级等）——底层入口。
    /// 用户代码应优先用 `hijackWith`：本入口要手传 `*anyopaque`，
    /// 指针类型与回调内 `@ptrCast` 不一致就是运行时 UAF，编译器拦不住（F-20）。
    /// handler 调用后应直接 return：ConnectionRunner 会跳过常规响应，
    /// 在 dispatch 结束后把裸 reader/writer 交给 `run` 回调。
    /// 注意：劫持后该请求不再经过 Response，不要再写响应体。
    pub fn hijack(self: *Context, hijack_ctx: *anyopaque, run: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        allocator: std.mem.Allocator,
    ) anyerror!void) !void {
        // 重复注册 = bug：先注册的回调会被静默丢弃，永远得不到执行。
        // 旧实现用 std.debug.assert（ReleaseFast 下变成 no-op、静默丢弃第一个
        // 回调，后续流程实际悬在半劫持状态）；改为硬错误，调用方 try 即可知。
        if (self.state.hijack != null) return error.AlreadyHijacked;
        self.state.hijack = .{ .ctx = hijack_ctx, .run = run };
    }

    /// 类型安全的劫持入口（推荐，替代 `hijack` 的 `*anyopaque`，F-20）。
    /// `run` 首参直接是 `*T`，类型在调用点由编译器校验；传错类型是编译错误，
    /// 不再是运行时 `@ptrCast` 崩溃。
    ///
    /// **生命周期不变量**：`ptr` 必须在连接存活期内有效。合法来源：
    ///   1. 进程级稳定地址（singleton handler、模块级变量）；
    ///   2. 请求 arena 内存——请求 arena 在 `run` 执行前不会 reset
    ///      （run 在本请求 keep-alive 迭代内、endRequest 之前被调用），
    ///      run 返回后 arena 即 reset，指针失效。
    /// 传 handler 栈上地址 = UAF，不变量 1/2 都不满足。
    pub fn hijackWith(
        self: *Context,
        comptime T: type,
        ptr: *T,
        comptime run: fn (
            ptr: *T,
            io: std.Io,
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
            allocator: std.mem.Allocator,
        ) anyerror!void,
    ) !void {
        const Erased = struct {
            fn erased(
                hctx: *anyopaque,
                io: std.Io,
                reader: *std.Io.Reader,
                writer: *std.Io.Writer,
                allocator: std.mem.Allocator,
            ) anyerror!void {
                const typed: *T = @ptrCast(@alignCast(hctx));
                return run(typed, io, reader, writer, allocator);
            }
        };
        try self.hijack(ptr, &Erased.erased);
    }

    /// 便捷方法：发送错误响应（状态码 + 消息文本）。
    /// 直接写响应，handler 应直接 return。
    /// 注意：这种方式不经过 ErrorRenderer，丢失了错误细节结构化。
    /// 推荐用 `failWith` 让 ErrorRenderer 统一渲染。
    pub fn fail(self: *Context, res: *http_protocol.Response, status: std.http.Status, message: []const u8) !void {
        _ = self;
        _ = res.statusCode(status);
        try res.text(message);
    }

    /// 推荐：返回结构化应用错误。把 AppError 存进 ctx.state.user_data，
    /// 返回 `error.AppError`。ErrorRenderer 会 catch 到这个 error，
    /// 取出 AppError 并用 `toResponse` 渲染（fix.md §一.3）。
    ///
    /// handler 用法：
    ///   try ctx.failWith(AppError.unauthorized("bad token"));
    ///   return;  // failWith 返回 error.AppError，会自动 return
    pub fn failWith(self: *Context, app_err: AppError) !void {
        // 在请求 arena 上分配 AppError 实例，存进 user_data 槽。
        // 连接结束 arena 回收，无需手动 free。
        const slot = try self.arena.create(AppError);
        slot.* = app_err;
        try self.state.setUserData(AppError, slot);
        return error.AppError;
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "RequestState.setUserData / getUserData by type" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var state = RequestState{ .arena = arena_alloc };
    defer state.deinit();

    const AuthInfo = struct { user_id: u32 };
    const Session = struct { session_id: []const u8 };

    var auth = AuthInfo{ .user_id = 42 };
    var session = Session{ .session_id = "abc123" };

    try state.setUserData(AuthInfo, &auth);
    try state.setUserData(Session, &session);

    try std.testing.expectEqual(@as(u32, 42), state.getUserData(AuthInfo).?.user_id);
    try std.testing.expectEqualStrings("abc123", state.getUserData(Session).?.session_id);
    try std.testing.expect(state.getUserData(struct { missing: void }) == null);
}

test "RequestState.slot auto-allocates on arena and is idempotent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();

    const SlotTarget = struct { hits: u32 = 0, name: []const u8 = "" };

    const a = try state.slot(SlotTarget);
    a.hits = 3;
    a.name = "warm";

    // 幂等：同类型永远同一槽位的同一指针，写入对后续 get/slot 可见
    const b = try state.slot(SlotTarget);
    try std.testing.expect(a == b);
    try std.testing.expectEqual(@as(u32, 3), state.getUserData(SlotTarget).?.hits);
    try std.testing.expectEqualStrings("warm", b.name);

    // 新类型零值初始化
    const Other = struct { n: u32 };
    const c = try state.slot(Other);
    try std.testing.expectEqual(@as(u32, 0), c.n);
    try std.testing.expect(state.getUserData(Other) == c);
}

test "Context.param delegates to state.path_params" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();
    try state.path_params.put("id", "123");

    var req = Request{
        .method = .GET,
        .target = "/users/123",
        .path = "/users/123",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "GET / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
    const cfg = RequestConfig{};
    const ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    try std.testing.expectEqualStrings("123", ctx.param("id").?);
}

test "Context.paramDecoded 解码路径参数，param 保持原始值" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();
    try state.path_params.put("id", "%41");

    var req = Request{
        .method = .GET,
        .target = "/users/%41",
        .path = "/users/%41",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "GET /users/%41 HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
    const cfg = RequestConfig{};
    const ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    // param 必须继续返回原始段（http_static 依赖它做遍历校验）
    try std.testing.expectEqualStrings("%41", ctx.param("id").?);
    try std.testing.expectEqualStrings("A", (try ctx.paramDecoded("id")).?);

    // 空参数值：解码结果仍是空串，不是 null
    try state.path_params.put("empty", "");
    try std.testing.expectEqualStrings("", (try ctx.paramDecoded("empty")).?);
}

test "Context.paramDecoded 按 RFC 3986 解码：多字节 UTF-8、%20、加号字面量" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();
    try state.path_params.put("name", "%E4%B8%AD%E6%96%87");
    try state.path_params.put("q", "a+b");
    try state.path_params.put("sp", "%20x");

    var req = Request{
        .method = .GET,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "GET / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
    const cfg = RequestConfig{};
    const ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    try std.testing.expectEqualStrings("中文", (try ctx.paramDecoded("name")).?);
    try std.testing.expectEqualStrings(" x", (try ctx.paramDecoded("sp")).?);
    // 路径按 RFC 3986：`+` 是字面量（form 语义的 '+'→空格 只属于 query/表单）。
    try std.testing.expectEqualStrings("a+b", (try ctx.paramDecoded("q")).?);

    // `/files/a+b.txt`：解出来必须还是 a+b.txt，否则这个文件名永远取不到。
    try state.path_params.put("file", "a+b.txt");
    try std.testing.expectEqualStrings("a+b.txt", (try ctx.paramDecoded("file")).?);
    // %20 照常解成空格
    try state.path_params.put("sp2", "a%20b.txt");
    try std.testing.expectEqualStrings("a b.txt", (try ctx.paramDecoded("sp2")).?);
}

test "Context.paramDecoded 对非法 % 序列与 queryDecoded 同口径：原样保留" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();
    try state.path_params.put("bad", "%zz");
    try state.path_params.put("trunc", "abc%2");
    try state.path_params.put("tail", "100%");

    var req = Request{
        .method = .GET,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "GET / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
    const cfg = RequestConfig{};
    const ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    // urlDecode 不把非法序列当错误，原样吐回（queryDecoded 已经是这个行为）。
    try std.testing.expectEqualStrings("%zz", (try ctx.paramDecoded("bad")).?);
    try std.testing.expectEqualStrings("abc%2", (try ctx.paramDecoded("trunc")).?);
    try std.testing.expectEqualStrings("100%", (try ctx.paramDecoded("tail")).?);
    // 不存在的参数 → null（不是 error）
    try std.testing.expect(try ctx.paramDecoded("nope") == null);
}

test "Context.peerIpString 格式化内核对端 IP（H3  plumbing）" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();

    var req = Request{
        .method = .GET,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "GET / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .none,
    };
    const cfg = RequestConfig{};
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
        .peer_ip = .{ .ip4 = .{ .bytes = .{ 203, 0, 113, 195 }, .port = 8080 } },
    };

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("203.0.113.195", ctx.peerIpString(&buf).?);

    // v6 也能格式化
    // v6 也能格式化（16 字节大端 hex，无歧义）
    ctx.peer_ip = .{ .ip6 = .{ .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = 0 } };
    try std.testing.expectEqualStrings("00000000000000000000000000000001", ctx.peerIpString(&buf).?);

    // 无对端地址 → null
    ctx.peer_ip = null;
    try std.testing.expectEqual(@as(?[]const u8, null), ctx.peerIpString(&buf));
}

test "Context.readBody 超限置 body_too_large（413 自动关连接）" {
    // 模拟 CL 超限：content_length=1000，limit=100。readBodyInto 在建
    // reader 前判出（streaming 指针不解引用），故 undefined 安全。
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();

    var req = Request{
        .method = .POST,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "POST / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = 1000,
        .transfer_encoding = .none,
        .body = .{ .streaming = undefined },
    };
    const cfg = RequestConfig{};
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    // 超限时 readBody 返回 BodyTooLarge
    try std.testing.expectError(error.BodyTooLarge, ctx.readBody(100));
    // state.body_too_large 被置位——ConnectionRunner 据此自动关连接
    try std.testing.expect(state.body_too_large);
}

test "Context.readBody 失败后二次调用返回缓存错误，不重入 readBodyInto（H-6 回归）" {
    // 场景：handler catch 413 后换更大 limit 重试（或中间件先读失败后放行、
    // handler 再读）。首读 limit=100 < CL=1000，在建 reader 前判出（streaming
    // 指针未解引用，undefined 安全）；二读 limit=1000 若无 H-6 守卫会重入
    // readBodyInto → readerExpectContinue 解引用未构造的 streaming reader →
    // std 断言 panic（Debug/ReleaseSafe）或 UB（ReleaseFast）。守卫生效时
    // 二读直接短路到缓存的首个错误，同型返回、绝不 panic。
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();

    var req = Request{
        .method = .POST,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "POST / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = 1000,
        .transfer_encoding = .none,
        .body = .{ .streaming = undefined },
    };
    const cfg = RequestConfig{ .body_size_limit = 1 << 20 };
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    // 首读：CL 前置检查失败（未建 reader）
    try std.testing.expectError(error.BodyTooLarge, ctx.readBody(100));
    try std.testing.expect(state.body_read_attempted);
    try std.testing.expectEqual(@as(?anyerror, error.BodyTooLarge), state.body_read_error);
    // 二读（更大 limit）与三读（limit=0 = 全局限制）都必须短路到同一错误，
    // 不得重入 readBodyInto（那里会解引用 undefined streaming 指针）
    try std.testing.expectError(error.BodyTooLarge, ctx.readBody(1000));
    try std.testing.expectError(error.BodyTooLarge, ctx.readBody(0));
    // body_too_large 保持置位：ConnectionRunner 关连接的依据不受短路影响
    try std.testing.expect(state.body_too_large);
}

test "Context.readBody 用请求 arena 缓冲、随 arena 回收，limit=0 走全局上限（M-20/M-19 回归）" {
    // arena 挂在 std.testing.allocator 上，deinit 时自动做泄漏检查——
    // readBody 若还接受任意 allocator 并在其上分配（M-20 修复前的泄漏
    // 路径），签名上已不可能；这里验证新签名下的缓冲生命周期与缓存行为。
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var state = RequestState{ .arena = arena.allocator() };
    defer state.deinit();

    var req = Request{
        .method = .POST,
        .target = "/",
        .path = "/",
        .query = "",
        .version = .@"HTTP/1.1",
        .head_bytes = "POST / HTTP/1.1\r\n\r\n",
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .body = .{ .buffered = "name=zig&lang=zig" },
    };
    const cfg = RequestConfig{ .body_size_limit = 1 << 20 };
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = arena.allocator(),
        .io = undefined,
    };

    // limit=0 = 未指定 → 取全局 config.body_size_limit（M-19 接线）
    const body = try ctx.readBody(0);
    try std.testing.expectEqualStrings("name=zig&lang=zig", body);
    // 二次调用返回同一缓存缓冲（不重复读、不重复分配）
    const again = try ctx.readBody(1 << 20);
    try std.testing.expect(again.ptr == body.ptr);
    try std.testing.expect(state.body_buffer != null);

    // form/formDecoded 内部走同一 readBody 缓存路径（limit=0 同样合法）
    try std.testing.expectEqualStrings("zig", (try ctx.form("lang", 0)).?);
    try std.testing.expectEqualStrings("zig", (try ctx.formDecoded("name", 0)).?);
}

test {
    std.testing.refAllDecls(@This());
}

test "hijack 重复注册 → error.AlreadyHijacked（回归：ReleaseFast 下 assert 被编译掉、首回调被静默丢弃）" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const state_ptr = try arena_alloc.create(RequestState);
    state_ptr.* = .{ .arena = arena_alloc };

    const dummy_request: Request = undefined;
    const req_config = RequestConfig{};
    var ctx = Context{
        .request = &dummy_request,
        .state = state_ptr,
        .config = &req_config,
        .arena = arena_alloc,
        .io = std.testing.io,
    };
    const noop = struct {
        fn run(_: *anyopaque, _: std.Io, _: *std.Io.Reader, _: *std.Io.Writer, _: std.mem.Allocator) anyerror!void {}
    }.run;
    var dummy: u8 = 0;
    try ctx.hijack(&dummy, &noop);
    try std.testing.expectError(error.AlreadyHijacked, ctx.hijack(&dummy, &noop));
}
