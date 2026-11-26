//! zio Server —— 所有与 zio 运行时绑定的代码集中于此（高内聚）。
//!
//! 这是 http_server 里唯一 `@import("zio")` 的文件。它负责一切"跟运行时有关"
//! 的事：监听/accept/背压、并发任务派发、信号关机、连接读写（带超时）、
//! 运行时启动。然后把"已建好的 reader/writer"交给后端无关的 ConnectionRunner
//! （connection.zig）跑纯 HTTP 逻辑。
//!
//! 换别的运行时（明天的 xio）：整份复制成 xio_server.zig，按那个库的 API
//! 重写这里的 zio.* 调用即可——ConnectionRunner / router / 中间件
//! 全部复用，一行不改。不需要预先设计"通用契约"（因为我们并不知道下一个库
//! 长什么样）；到真有第二个库时，对比两份 server 再抽公共部分也不迟。

const std = @import("std");
const zio = @import("zio");
const http_app = @import("http_app");
const http_router = @import("http_router");
const ConnectionRunner = @import("connection.zig").ConnectionRunner;

/// 本后端的运行时入口 `run`（即 framework.runZio）是否已在当前进程执行过。
/// 误配护栏：在 std 运行时（runStd）下创建 `ZioServer`，会在 zio 的
/// socket() 里以 WSAENOTINITIALISED + 大段栈转储失败，病因极难定位；
/// 这里改为在 init 入口直接给出明确的配对提示（配对规则见 main.zig 头部）。
var runtime_started: bool = false;

/// 启动 zio 运行时，在其协程上下文中运行 `appFn(io, allocator)`，结束后清理。
/// 入口（main.zig）只需 `try zioServer.run(gpa, appMain)`，无需直接依赖 zio。
pub fn run(
    allocator: std.mem.Allocator,
    comptime appFn: fn (std.Io, std.mem.Allocator) anyerror!void,
) !void {
    runtime_started = true;
    // zio 协程默认只提交 256KB 栈。某些 handler/中间件路径会产生较大的栈临时量，
    // 典型如响应压缩：`flate.Compress` 是 ~224KB 的巨型 struct（std 源码注释：
    // "Allocates statically ~224K"），`try flate.Compress.init(...)` 会在栈上
    // 生成该体积的临时值。叠加其它帧后溢出 256KB 提交栈、踩到 guard page，
    // 在 macOS/kqueue 的栈增长 fault 路径上表现为请求挂起 + WriteFailed/EFAULT。
    // 把提交栈提到 1MB，给这类大栈帧留足空间（虚拟保留上限仍是默认 8MB）。
    const rt = try zio.Runtime.init(allocator, .{
        .stack_pool = .{
            .maximum_size = 8 * 1024 * 1024,
            .committed_size = 1024 * 1024,
        },
    });
    defer rt.deinit();
    var handle = try zio.spawn(appFn, .{ rt.io(), allocator });
    try handle.join();
}

/// TCP 监听器 + 并发连接背压（zio.net.Server + zio.Semaphore）。
const Listener = struct {
    server: zio.net.Server,
    semaphore: zio.Semaphore,

    fn init(config: *const http_app.NetworkConfig) !Listener {
        // 死开关防护：max_connections=0 意味着零许可，semaphore.wait 永远阻塞——
        // 服务能正常启动却永不接受任何连接，且无任何日志。启动时显式报错
        // 好过静默瘫痪。
        if (config.max_connections == 0) return error.MaxConnectionsZero;
        const address = try zio.net.IpAddress.parseIp(config.address, config.port);
        const server = try address.listen(.{
            .kernel_backlog = config.tcp_backlog,
            .reuse_address = config.reuse_address,
        });
        return .{ .server = server, .semaphore = .{ .permits = config.max_connections } };
    }

    fn deinit(self: *Listener) void {
        self.server.close();
    }
};

/// Server — zio 版组装器。
pub const Server = struct {
    io: std.Io,
    config: http_app.Config,
    runtime: http_app.RuntimeState,
    /// 监听器在 `setup()` 里创建。用 optional 而不是 `undefined`：
    /// 标准用法是 `init` → `defer deinit()` → `setup()`，若 setup 失败
    /// （端口占用是最常见的启动失败），deinit 会对 undefined 的 fd 调 close()
    /// —— 关掉进程里任意一个句柄，或直接 UB。
    listener: ?Listener = null,
    /// 可变化：`run()` 启动前需调 `router.seal()` 封锁路由表（M-7）。
    router: *http_router.Router,
    lifecycle: http_app.Lifecycle,
    group: zio.Group,
    allocator: std.mem.Allocator,
    services: ?*const http_app.Services = null,

    /// io 必须来自 zio.Runtime.io()（run 需在 zio 协程上下文中运行）。
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        config: http_app.Config,
        router: *http_router.Router,
    ) !Server {
        if (!runtime_started) std.debug.panic(
            "framework.ZioServer (zio backend) must be paired with framework.runZio; " ++
                "配对规则：runZio ↔ ZioServer，runStd ↔ StdServer（见 main.zig 头部两行切换说明）",
            .{},
        );
        return .{
            .io = io,
            .config = config,
            .runtime = .{},
            .router = router,
            .lifecycle = .{},
            .group = .init,
            .allocator = allocator,
        };
    }

    pub fn setup(self: *Server) !void {
        // P2-38：配置校验单点入口——取值越界直接拒绝启动；死开关默认 warn，
        // http.strict_config=true 时升级为启动失败。规则见 Config.validate()。
        try self.config.validate();
        self.listener = try Listener.init(&self.config.network);
    }

    pub fn deinit(self: *Server) void {
        if (self.listener) |*l| l.deinit();
        self.listener = null;
    }

    pub fn setLifecycle(self: *Server, lifecycle: http_app.Lifecycle) void {
        self.lifecycle = lifecycle;
    }

    pub fn setServices(self: *Server, services: *const http_app.Services) void {
        self.services = services;
    }

    pub fn stats(self: *const Server) http_app.ServerStats {
        return .{
            .active_connections = self.runtime.active_connections.load(.monotonic),
            .total_connections = self.runtime.total_connections.load(.monotonic),
            .active_requests = self.runtime.active_requests.load(.monotonic),
            .accept_errors = self.runtime.accept_errors.load(.monotonic),
            .shutting_down = self.runtime.shutting_down.load(.monotonic),
        };
    }

    /// 标记服务器进入关闭状态（新连接会被 ConnectionRunner 拒绝）。
    fn isShuttingDown(self: *const Server) bool {
        return self.runtime.shutting_down.load(.monotonic);
    }

    /// 主运行循环。在 zio 协程里跑：
    /// 1. 把 accept 循环 spawn 为可取消的 group 任务；
    /// 2. 当前协程阻塞等 SIGINT **或 SIGTERM**；
    /// 3. 收到信号：置关机标志、cancel accept（accept 返回 Canceled）；
    /// 4. drain 在途连接（限时），仍未退出的再强制 cancel 并回收。
    pub fn run(self: *Server) !void {
        // setup() 是前置条件：漏调时 acceptLoop 会对 null 解引用 panic
        // （"unable to unwrap null"，病因不自解释）。显式报错好过 panic。
        if (self.listener == null) return error.NotSetup;
        // M-7：监听/接受请求前封锁路由表。此后任何注册 API 在 Debug 下断言失败，
        // 把「serve 后还在注册」这个与多线程 dispatch 数据竞争的编程错误暴露出来。
        self.router.seal();
        var accept_group: zio.Group = .init;
        try accept_group.spawn(acceptLoop, .{self});
        // 无论从哪条路径退出（信号等待失败、wait 报错），在途任务都必须被取消并回收，
        // 否则协程在 Server 析构后仍持有 self/listener 指针。
        errdefer {
            self.runtime.shutting_down.store(true, .monotonic);
            accept_group.cancel();
            accept_group.wait() catch {};
            self.group.cancel();
            self.group.wait() catch {};
        }

        try waitForShutdownSignal(&accept_group);

        self.runtime.shutting_down.store(true, .monotonic);
        accept_group.cancel();
        try accept_group.wait();

        // 优雅关机顺序（修复）：旧代码先 group.cancel() 再 drain()——cancel 会
        // 立刻打断所有在途连接（阻塞中的读写返回 Canceled），轮到最后一条 keep-alive
        // 请求处理中途被掐死；drain 跑到时 active_connections 恒为 0，形同虚设。
        // 新顺序：先 drain 让在途请求自然完成（空闲 keep-alive 连接被 read_timeout
        // 唤醒后检查 shutting_down 退出）；超过上限仍未退出的才 cancel 强制打断。
        self.drain();
        self.group.cancel();
        try self.group.wait();
    }

    /// 等待 SIGINT 或 SIGTERM 之一。
    ///
    /// 必须同时监听 SIGTERM：容器（docker stop）、systemd、k8s 发的都是 SIGTERM，
    /// 只监听 SIGINT 等于「优雅关机在生产环境不生效」——进程被 SIGKILL 强杀，
    /// 在途请求直接断、drain 逻辑白写。
    ///
    /// 修复：旧逻辑只要 SIGINT 注册失败就直接放弃等待信号——哪怕 SIGTERM 可用
    /// （docker stop 会因此失效）。现改为两个信号各自独立注册：都可用则 select，
    /// 只剩其一就只等它，都不可用退化为等 accept 循环（只能外部 kill）。
    fn waitForShutdownSignal(accept_group: *zio.Group) !void {
        var sigint: ?zio.Signal = zio.Signal.init(.interrupt) catch |err| blk: {
            std.log.warn("signal init (SIGINT) failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        var sigterm: ?zio.Signal = zio.Signal.init(.terminate) catch |err| blk: {
            std.log.warn("signal init (SIGTERM) failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        defer if (sigint) |*s| s.deinit();
        defer if (sigterm) |*s| s.deinit();

        if (sigint) |*si| {
            if (sigterm) |*st| {
                switch (try zio.select(.{ .int = si, .term = st })) {
                    .int => std.log.info("shutdown signal received (SIGINT)", .{}),
                    .term => std.log.info("shutdown signal received (SIGTERM)", .{}),
                }
                return;
            }
            try si.wait();
            std.log.info("shutdown signal received (SIGINT)", .{});
            return;
        }
        if (sigterm) |*st| {
            try st.wait();
            std.log.info("shutdown signal received (SIGTERM)", .{});
            return;
        }
        std.log.warn("SIGINT/SIGTERM 均无法注册：优雅关机不可用，进程只能被外部 kill", .{});
        accept_group.wait() catch {};
    }

    /// 等所有活跃连接结束，最多等 config.network.drain_timeout_ns（兜底）。
    fn drain(self: *Server) void {
        const drain_timeout_ns: u64 = self.config.network.drain_timeout_ns;
        // 用单调时钟（.awake）而不是墙钟（.real）：NTP 校正/手工改时间会让
        // 墙钟差值变成负数或巨大值 —— 前者让 drain 卡满 30s，后者让它立刻放弃。
        const start = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        while (true) {
            if (self.runtime.active_connections.load(.monotonic) == 0) return;
            const elapsed = std.Io.Timestamp.now(self.io, .awake).nanoseconds - start;
            if (elapsed >= drain_timeout_ns) {
                std.log.warn("drain timed out with {d} connections still active", .{
                    self.runtime.active_connections.load(.monotonic),
                });
                return;
            }
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
    }

    fn acceptLoop(self: *Server) !void {
        while (true) {
            if (self.isShuttingDown()) break;

            try self.listener.?.semaphore.wait(); // 背压 + Canceled 退出

            const stream = self.listener.?.server.accept(.{}) catch |err| {
                self.listener.?.semaphore.post();
                if (err == error.Canceled) break;
                if (self.isShuttingDown()) break;
                _ = self.runtime.accept_errors.fetchAdd(1, .monotonic);
                std.log.warn("accept error: {s}", .{@errorName(err)});
                // EMFILE/ENOBUFS 一类错误会让 accept 持续失败：不退避就是
                // 「wait→accept→post」全速空转，CPU 打满、日志刷屏。
                // 10ms 退避给错误风暴限频（错误风暴期接受新连接慢 10ms，
                // 换来的是可预测的 CPU/日志开销）。
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
                continue;
            };

            self.spawnConnection(stream) catch |e| {
                // spawnConnection 内部已用 errdefer 回滚（关流/释放/还名额），
                // 这里只记录，accept 循环继续。
                std.log.warn("connection spawn failed: {s}", .{@errorName(e)});
            };
        }
    }

    /// 派发一个连接。返回错误时（分配失败）已回滚全部已认领资源，可安全重试。
    fn spawnConnection(self: *Server, stream: zio.net.Stream) !void {
        // 分界：conn 尚未拥有任何资源，失败只需关流 + 还名额。
        // 返回错误而非静默 return：让 acceptLoop 统一记录（旧写法丢连接无日志，
        // 高并发 OOM 时完全不可观测）。
        const conn = self.allocator.create(Conn) catch {
            stream.close();
            self.listener.?.semaphore.post();
            return error.OutOfMemory;
        };

        // 每个资源在"到手之后"注册自己的 errdefer（LIFO 逆序执行）：
        // 之后的任意错误返回都会回滚已认领的全部资源。注意 errdefer
        // 只在错误返回时触发，无值 return 不会。
        errdefer self.allocator.destroy(conn);
        errdefer stream.close();
        errdefer self.listener.?.semaphore.post();

        const read_buf = try self.allocator.alloc(u8, @max(self.config.http.read_buffer_size, MIN_READ_BUF));
        errdefer self.allocator.free(read_buf);

        const write_buf = try self.allocator.alloc(u8, @max(self.config.http.write_buffer_size, MIN_WRITE_BUF));
        errdefer self.allocator.free(write_buf);

        // 全部就绪后整体提交；提交之后若 spawn 失败返错，armed 的 errdefer
        // 会经本地副本释放缓冲、close 流、destroy conn、归还名额，无需在此
        // 再写显式回滚。
        conn.* = .{
            .server = self,
            .stream = stream,
            .peer_ip = toPeerIp(stream.socket.address),
            .read_buf = read_buf,
            .write_buf = write_buf,
        };

        // 派发失败（几乎没有哪条路径，通常是 OOM）：优先保证 accept 循环
        // 的响应性，丢弃该连接（关流 + 归还名额），而不是阻塞当前协程内联跑。
        try self.group.spawn(connectionTask, .{conn});
    }

    /// 每连接的 zio 侧资源 + 生命周期。持有 zio.net.Stream 与缓冲区，
    /// 建好带超时的 reader/writer 后交给后端无关的 ConnectionRunner。
    const Conn = struct {
        server: *Server,
        stream: zio.net.Stream,
        read_buf: []u8,
        write_buf: []u8,
        /// 对端 IP（accept 时内核提供，不可伪造）。Unix socket 对端为 null。
        peer_ip: ?std.Io.net.IpAddress,

        fn run(self: *Conn) void {
            defer self.stream.close();

            // zio 原生 reader/writer：带 per-operation 超时（防慢攻击）。
            var reader = self.stream.reader(self.read_buf);
            var writer = self.stream.writer(self.write_buf);
            reader.setTimeout(zio.Timeout.fromNanoseconds(self.server.config.network.read_timeout_ns));
            writer.setTimeout(zio.Timeout.fromNanoseconds(self.server.config.network.write_timeout_ns));

            // M-8：请求头阶段用绝对 deadline（而非 per-op duration）——慢速客户端
            // 每次读之间滴 1 字节也无法把头阶段无限拖长。头读完由 on_head_end
            // 恢复 per-op 超时，避免误伤正常的长 body/长响应。
            const HeadCtx = struct {
                r: *@TypeOf(reader),
                cfg: *const @TypeOf(self.server.config),

                fn begin(ctx: ?*anyopaque) void {
                    const c: *@This() = @ptrCast(@alignCast(ctx.?));
                    const deadline = zio.Timestamp.now(.monotonic).addDuration(
                        zio.Duration.fromNanoseconds(c.cfg.network.max_head_duration_ns),
                    );
                    c.r.setTimeout(.{ .deadline = deadline });
                }
                fn end(ctx: ?*anyopaque) void {
                    const c: *@This() = @ptrCast(@alignCast(ctx.?));
                    c.r.setTimeout(zio.Timeout.fromNanoseconds(c.cfg.network.read_timeout_ns));
                }
            };
            var head_ctx = HeadCtx{ .r = &reader, .cfg = &self.server.config };

            // 汇合点：把 std.Io 读写接口交给后端无关的 HTTP 引擎。
            var runner = ConnectionRunner{
                .reader = &reader.interface,
                .writer = &writer.interface,
                .io = self.server.io,
                .router = self.server.router,
                .config = &self.server.config,
                .lifecycle = self.server.lifecycle,
                .stats = &self.server.runtime,
                .allocator = self.server.allocator,
                .services = self.server.services,
                .peer_ip = self.peer_ip,
                .head_timeout_ctx = &head_ctx,
                .on_head_begin = HeadCtx.begin,
                .on_head_end = HeadCtx.end,
            };
            runner.run();
        }

        fn destroy(self: *Conn) void {
            const server = self.server;
            server.allocator.free(self.read_buf);
            server.allocator.free(self.write_buf);
            server.allocator.destroy(self);
            server.listener.?.semaphore.post(); // 归还背压名额
        }
    };

    fn connectionTask(conn: *Conn) void {
        conn.run();
        conn.destroy();
    }
};

const MIN_READ_BUF = 2 * 1024;
const MIN_WRITE_BUF = 512;

/// 把 zio accept 得到的对端地址转成框架的 `std.Io.net.IpAddress`。
/// 地址来自内核 accept（不可伪造），供 per-IP 限流 / 审计日志 / Geofence 使用。
/// Unix socket 无 IP 语义，返回 null。
fn toPeerIp(addr: zio.net.Address) ?std.Io.net.IpAddress {
    return switch (addr.getFamily()) {
        .ipv4 => blk: {
            const sa = addr.ip.in;
            break :blk .{ .ip4 = .{
                .bytes = std.mem.toBytes(sa.addr),
                .port = std.mem.bigToNative(u16, sa.port),
            } };
        },
        .ipv6 => blk: {
            const sa = addr.ip.in6;
            break :blk .{ .ip6 = .{
                .bytes = sa.addr,
                .port = std.mem.bigToNative(u16, sa.port),
            } };
        },
        .unix => null,
    };
}
