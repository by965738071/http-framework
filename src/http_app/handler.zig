//! Handler — union(enum) 替代 vtable 3 语义（回应 bug.md §2）
//!
//! 原来的 Handler VTable 用一个 4 函数 vtable 承担 3 种生命周期语义
//!（纯函数 / 单例 / 请求级），`fromFn` 甚至用 sentinel 指针 hack。
//!
//! 现在用 `union(enum)`，`dispatch` 时 switch 命中分支，每个分支走
//! 自己的快路径：
//! - `.func`：零间接调用、零分配、无 sentinel hack
//! - `.singleton`：指针直接派发到 `T.handle`
//! - `.factory`：每请求 create/destroy
//!
//! `create/destroy` 对 `.func` 来说根本不存在——不再需要空操作函数。

const std = @import("std");

const response = @import("http_protocol").Response;
const Response = response;

const context = @import("context.zig");
const Context = context.Context;

pub const Handler = union(enum) {
    /// 纯函数处理器 — 零分配，编译期已知
    func: *const fn (*Context, *Response) anyerror!void,

    /// 单例处理器 — 指向全局稳定实例
    singleton: Singleton,

    /// 工厂处理器 — 每请求创建实例
    factory: Factory,

    pub const Singleton = struct {
        ptr: *anyopaque,
        call: *const fn (*anyopaque, *Context, *Response) anyerror!void,
    };

    pub const Factory = struct {
        ctx: *anyopaque,
        create: *const fn (*anyopaque) anyerror!*anyopaque,
        handle: *const fn (*anyopaque, *Context, *Response) anyerror!void,
        destroy: *const fn (*anyopaque, *anyopaque) void,
        deinit_ctx: *const fn (*anyopaque) void,
    };

    // ── 工厂函数 ──────────────────────────────────────────

    /// **纯函数处理器** — 零开销，无 sentinel hack
    pub fn fromFn(comptime func: *const fn (*Context, *Response) anyerror!void) Handler {
        return .{ .func = func };
    }

    /// 注册 API 的隐式适配：`Handler` 值原样透传，普通函数/函数指针
    /// （签名与 fromFn 相同）自动包成 `.func`。
    ///
    /// 这样 `router.route(.GET, "/", handler)` 可以直接传函数，不必每次写
    /// `Handler.fromFn(handler)`；运行时派发仍是同一套 union(enum) 快路径。
    pub fn from(value: anytype) Handler {
        const T = @TypeOf(value);
        if (T == Handler) return value;
        const info = @typeInfo(T);
        const is_fn = info == .@"fn";
        const is_fn_ptr = info == .pointer and info.pointer.size == .one and
            @typeInfo(info.pointer.child) == .@"fn";
        if (is_fn or is_fn_ptr) return .{ .func = value };
        @compileError("handler must be a Handler, a function, or a function pointer, got " ++ @typeName(T));
    }

    /// **单例处理器** — ptr 指向全局稳定实例；处理类型从实参指针自动推导
    /// （调用点不再需要把类型写两遍）。T 必须有 `handle(ctx, res)` 方法。
    pub fn initSingleton(ptr: anytype) Handler {
        const Ptr = @TypeOf(ptr);
        const info = @typeInfo(Ptr);
        // 只接受可变的单元素指针：用 `Ptr == *child` 一个判据同时拒绝
        // *const T（会把 const 洗掉）、[*]T/[]T 等非 one 指针、sentinel/
        // align/volatile/allowzero 变体。不用查 attrs.@"const"（0.18-dev 里
        // const 性已从旧版平铺的 is_const 字段挪进该嵌套结构）：只查它
        // 挡不住其余变体，类型相等判据一个条件全覆盖。
        if (info != .pointer or info.pointer.size != .one or Ptr != *info.pointer.child) {
            @compileError("initSingleton expects a mutable single-item pointer (e.g. &handler_instance), got " ++ @typeName(Ptr));
        }
        const T = info.pointer.child;
        const callFn = struct {
            fn call(any: *anyopaque, ctx: *Context, res: *Response) anyerror!void {
                const self: *T = @ptrCast(@alignCast(any));
                return self.handle(ctx, res);
            }
        }.call;
        return .{
            .singleton = .{
                .ptr = @ptrCast(ptr),
                .call = callFn,
            },
        };
    }

    /// **请求级处理器** — 框架自动管理创建和销毁。
    /// T 必须有 `init(allocator) !*T` / `handle(ctx, res) !void` / `deinit() void`
    ///
    /// 所有权：返回的 Handler 持有 `allocator` 分配的 FactoryCtx。一旦把它
    /// 注册进 Router（route/notFoundHandler），释放责任即移交给
    /// `router.deinit()`（对每个唯一值恰好 deinit 一次）；调用方**不得**再对
    /// 注册过的 Handler 调 `deinit()`，否则同一个 FactoryCtx 被 free 两次
    ///（double-free）。只有从未注册进 Router 的 Handler 才由创建方自行
    /// `deinit()`。
    pub fn initFactory(comptime T: type, allocator: std.mem.Allocator) !Handler {
        const FactoryCtx = struct { alloc: std.mem.Allocator };
        const ctx = try allocator.create(FactoryCtx);
        ctx.* = .{ .alloc = allocator };

        const createFn = struct {
            fn create(any: *anyopaque) anyerror!*anyopaque {
                const c: *FactoryCtx = @ptrCast(@alignCast(any));
                return @ptrCast(try T.init(c.alloc));
            }
        }.create;
        const handleFn = struct {
            fn call(any: *anyopaque, ctx2: *Context, res: *Response) anyerror!void {
                const self: *T = @ptrCast(@alignCast(any));
                return self.handle(ctx2, res);
            }
        }.call;
        const destroyFn = struct {
            fn destroy(any: *anyopaque, instance: *anyopaque) void {
                const c: *FactoryCtx = @ptrCast(@alignCast(any));
                const self: *T = @ptrCast(@alignCast(instance));
                self.deinit();
                c.alloc.destroy(self);
            }
        }.destroy;
        const deinitCtxFn = struct {
            fn deinitCtx(any: *anyopaque) void {
                const c: *FactoryCtx = @ptrCast(@alignCast(any));
                c.alloc.destroy(c);
            }
        }.deinitCtx;

        return .{
            .factory = .{
                .ctx = @ptrCast(ctx),
                .create = createFn,
                .handle = handleFn,
                .destroy = destroyFn,
                .deinit_ctx = deinitCtxFn,
            },
        };
    }

    // ── 派发 ──────────────────────────────────────────────

    /// 执行 handler。对 factory 模式，create/destroy 在一次调用内配对。
    pub fn dispatch(self: Handler, ctx: *Context, res: *Response) !void {
        switch (self) {
            .func => |f| return f(ctx, res),
            .singleton => |s| return s.call(s.ptr, ctx, res),
            .factory => |f| {
                const inst = try f.create(f.ctx);
                defer f.destroy(f.ctx, inst);
                return f.handle(inst, ctx, res);
            },
        }
    }

    /// 释放 initFactory 分配的上下文。func/singleton 为 no-op。
    /// 只能由当前持有所有权的一方调用一次：注册进 Router 后所有权归
    /// Router（router.deinit 统一释放），再调一次 = double-free。
    pub fn deinit(self: Handler) void {
        switch (self) {
            .func, .singleton => {},
            .factory => |f| f.deinit_ctx(f.ctx),
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "Handler.fromFn dispatches to pure function (zero alloc)" {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var res = Response.init(std.testing.allocator, @import("http_protocol").Sink.testSink(&writer));
    defer res.deinit();

    var state = @import("context.zig").RequestState{ .arena = std.testing.allocator };
    defer state.deinit();
    const cfg = @import("context.zig").RequestConfig{};
    var req = @import("http_protocol").Request{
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
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = std.testing.allocator,
        .io = undefined,
    };

    const handler = Handler.fromFn(struct {
        fn handle(c: *Context, r: *Response) !void {
            _ = c;
            try r.text("ok");
        }
    }.handle);

    try handler.dispatch(&ctx, &res);
    handler.deinit(); // no-op for func
    try std.testing.expect(std.mem.indexOf(u8, buf[0..writer.end], "ok") != null);
}

test "Handler.initSingleton dispatches to instance handle method" {
    const T = struct {
        counter: u32 = 0,
        pub fn handle(self: *@This(), ctx: *Context, res: *Response) !void {
            _ = ctx;
            self.counter += 1;
            try res.text("singleton");
        }
    };
    var instance = T{};

    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var res = Response.init(std.testing.allocator, @import("http_protocol").Sink.testSink(&writer));
    defer res.deinit();

    var state = @import("context.zig").RequestState{ .arena = std.testing.allocator };
    defer state.deinit();
    const cfg = @import("context.zig").RequestConfig{};
    var req = @import("http_protocol").Request{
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
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = std.testing.allocator,
        .io = undefined,
    };

    const handler = Handler.initSingleton(&instance);
    try handler.dispatch(&ctx, &res);
    handler.deinit();

    try std.testing.expectEqual(@as(u32, 1), instance.counter);
}

test "Handler.initFactory creates and destroys per request" {
    const T = struct {
        id: u32,
        pub fn init(allocator: std.mem.Allocator) !*@This() {
            const self = try allocator.create(@This());
            self.* = .{ .id = 999 };
            return self;
        }
        pub fn handle(self: *@This(), ctx: *Context, res: *Response) !void {
            _ = ctx;
            self.id = 42;
            try res.text("factory");
        }
        pub fn deinit(self: *@This()) void {
            _ = self;
        }
    };

    const handler = try Handler.initFactory(T, std.testing.allocator);
    defer handler.deinit();

    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var res = Response.init(std.testing.allocator, @import("http_protocol").Sink.testSink(&writer));
    defer res.deinit();

    var state = @import("context.zig").RequestState{ .arena = std.testing.allocator };
    defer state.deinit();
    const cfg = @import("context.zig").RequestConfig{};
    var req = @import("http_protocol").Request{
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
    var ctx = Context{
        .request = &req,
        .state = &state,
        .config = &cfg,
        .arena = std.testing.allocator,
        .io = undefined,
    };

    try handler.dispatch(&ctx, &res);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..writer.end], "factory") != null);
}

test {
    std.testing.refAllDecls(@This());
}
