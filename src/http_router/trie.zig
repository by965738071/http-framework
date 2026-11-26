//! Radix trie 路由（回应 bug.md §5）
//!
//! 原来用 `ArrayList(Route)` 线性扫描，每请求 2 次 matchPattern，
//! HEAD 还要再扫一遍。路由数量成为性能硬约束。
//!
//! 现在用 radix trie：O(路径段数) 匹配、前缀共享、注册时静态冲突检测。

const std = @import("std");
const http = std.http;
const Handler = @import("http_app").Handler;
const RequestState = @import("http_app").RequestState;
const PathParams = @import("http_app").PathParams;

/// 路由分组的标识 = `Router.groups` 里的下标。
///
/// trie 只存 id、**不存中间件切片**：中间件是注册期可变的东西（组级 `use`
/// 可以在 `route()` 之后追加，见 router.zig），在 insert 时快照就等于把
/// 「注册顺序」写进语义里。存 id 让中间件链推迟到 dispatch 时才解析，
/// 从而做到顺序无关。
pub const GroupId = u32;

/// 不属于任何分组（直接用 `Router.route` 注册）。
pub const NO_GROUP: GroupId = std.math.maxInt(GroupId);

/// 一条已注册的路由：handler + 它所属分组的 id。
pub const Route = struct {
    handler: Handler,
    group: GroupId = NO_GROUP,
};

/// 单个 pattern 里参数段（`:param` / `*catch_all`）的个数上限。
/// 必须等于 PathParams.CAP：参数槽装不下时匹配只会 `put` 失败 → 放弃分支
/// → 永久 404。若上限比 CAP 大，17~64 个参数的 pattern 能注册成功却永远
/// 匹配不到——正是下面 insert 注释里「与其匹配时静默丢参数，不如注册时
/// 直接拒绝」要防的情形，所以直接绑定到 CAP 这个单一事实来源。
const MAX_PATTERN_PARAMS = PathParams.CAP;

/// 路径段数硬上限。trie 按段递归（matchNode 非尾递归），段数过多会击穿
/// 协程栈（zio 协程栈池化、容量有限）。正常 REST 路径极少超过几十段，
/// 64 留足余量。常量与检查放在 Trie 本身（L-13）：Trie 经 root.zig 公开
/// 导出，绕过 Router 直接调 `Trie.match` 时防护必须依然成立，不能依赖
/// 调用方先做检查。
pub const MAX_PATH_SEGMENTS = 64;

/// 判断路径段数是否超限（连续 `/` 也计入，与 trie 递归行为一致）。
pub fn tooManyPathSegments(path: []const u8) bool {
    var count: usize = 0;
    for (path) |c| {
        if (c == '/') {
            count += 1;
            if (count > MAX_PATH_SEGMENTS) return true;
        }
    }
    return false;
}

const Node = struct {
    segment: []const u8 = "",
    param_name: ?[]const u8 = null,
    catch_all_name: ?[]const u8 = null,
    children: std.ArrayList(*Node) = .empty,
    // 按 method 索引的 route 映射
    handlers: std.enums.EnumMap(http.Method, Route) = .{},
    has_any_handler: bool = false,
    // 完整路由 pattern（插入时记录，匹配时直接复制）
    pattern: []const u8 = "",
    arena: std.mem.Allocator,

    fn init(arena: std.mem.Allocator) !*Node {
        const node = try arena.create(Node);
        node.* = .{ .arena = arena };
        return node;
    }
};

pub const Trie = struct {
    root: *Node,
    arena: std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    /// 所有已注册 route handler，按注册顺序记录。
    /// deinit 时逐个 `h.deinit()`：factory handler 的 FactoryCtx 由 GPA 分配，
    /// 不随 trie arena 释放，漏掉会永久泄漏（bug.md §5 router.zig:104-110）。
    /// 登记规则见 insert：factory 按值去重（只释放一次），func/singleton
    /// 一律追加（deinit 是 no-op，重复登记无害）。
    registered: std.ArrayList(Handler) = .empty,

    pub fn init(allocator: std.mem.Allocator) !Trie {
        var arena = std.heap.ArenaAllocator.init(allocator);
        // Node.init 失败时 arena 还没交出去，必须在这里回收，否则整个 arena 泄漏。
        errdefer arena.deinit();
        const root = try Node.init(arena.allocator());
        return .{
            .root = root,
            .arena = arena,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Trie) void {
        for (self.registered.items) |h| h.deinit();
        self.registered.deinit(self.allocator);
        self.arena.deinit();
    }

    /// 注册路由。pattern 用 `:param` / `*catch_all` 语法。
    pub fn insert(self: *Trie, method: http.Method, pattern: []const u8, route: Route) !void {
        // 先整段校验、确认 pattern 合法，再动 trie。校验与建节点交错会把
        // 非法 pattern 的前半段留在树里（见 validatePattern 的说明）。
        try validatePattern(pattern);

        const alloc = self.arena.allocator();

        // L-10：动树之前先做一轮**只查找不创建**的预扫，把这次注册会碰到的
        // 所有冲突（参数歧义、同 method 重复注册）提前检测出来。注册期单线程
        //（见 Router 的线程契约），预扫与实建之间没有并发写入，所以
        // 「预扫无冲突 ⇒ 实建无冲突」：RouteConflict 从半途新建的节点链里
        // 抛出成为不可能，失败路径上可达结构与插入前完全等价。
        {
            var node = self.root;
            var it = std.mem.splitScalar(u8, pattern, '/');
            var first = true;
            var fully_existing = true; // 整条 pattern 都落在既有节点上
            while (it.next()) |seg| {
                if (first) {
                    first = false;
                    if (seg.len == 0) continue; // leading /
                }
                if (seg.len == 0) continue;

                node = (try Trie.findChild(node, seg)) orelse {
                    // 该段需要新建：后续段全是新节点的子节点，不可能再冲突，
                    // 预扫到此为止。
                    fully_existing = false;
                    break;
                };
            }
            if (fully_existing and node.handlers.get(method) != null) return error.RouteConflict;
        }

        var node = self.root;
        var it = std.mem.splitScalar(u8, pattern, '/');
        var first = true;
        while (it.next()) |seg| {
            if (first) {
                first = false;
                if (seg.len == 0) continue; // leading /
            }
            if (seg.len == 0) continue;

            node = try Trie.findOrCreateChild(node, seg, alloc);
        }
        // 预扫已排除 method 冲突（fully_existing 时查过；否则节点是本次新建），
        // 这里是兜底，正常不可达。
        if (node.handlers.get(method) != null) return error.RouteConflict;
        // 先登记到 deinit 列表，再写入 node：登记失败时 insert 返回错误，
        // 而 node.has_any_handler 仍为 false，路由表现为「未注册」，不会出现
        // 「可派发但从不释放」的半注册态。
        //
        // L-11：只对 `.factory` handler 按值去重。deinit 有实际动作的只有
        // factory（释放 FactoryCtx；handler.zig 对 func/singleton 的 deinit
        // 是 no-op），同一个 factory 值被多条路由引用时必须只登记一次，否则
        // deinit 释放两次 = double-free。func/singleton 重复登记无害，跳过
        // 去重让上万路由的注册期从 O(n²) 降回 O(n)。
        var already_registered = false;
        if (route.handler == .factory) {
            for (self.registered.items) |r| {
                if (std.meta.eql(r, route.handler)) {
                    already_registered = true;
                    break;
                }
            }
        }
        // 修复：先做唯一可能失败的分配（pattern dupe），再做不可失败的状态提交。
        // 旧顺序先 append/put 再 dupe，dupe OOM 时路由已进入 handlers/registered
        // 却返回错误——调用方可能释放该 handler，与 registered 里同一值重复释放
        // （double-free），节点还会处于「可派发但已报错」的半注册态。
        // P2-3：只在首次记录 pattern。同一节点上不同方法共享相同路径结构，
        // 但 :param 命名可能写法不同（/users/:id vs /users/:uid）。固定用首次，
        // 避免后续 insert 覆盖导致日志/指标聚合的 route_pattern 串台，并省一次 dupe。
        const new_pattern: ?[]u8 = if (node.pattern.len == 0) try alloc.dupe(u8, pattern) else null;
        errdefer if (new_pattern) |p| alloc.free(p);

        if (!already_registered) {
            try self.registered.append(self.allocator, route.handler);
        }
        // 以下均不可失败：EnumMap.put 不返回错误，pattern 赋值是纯指针写入。
        node.handlers.put(method, route);
        node.has_any_handler = true;
        if (new_pattern) |p| node.pattern = p;
    }

    /// 注册前的 pattern 段校验。
    ///
    /// 必须在动到 trie 之前跑完：如果校验和建节点交错，非法 pattern 的前半段会
    /// 作为孤儿节点留在树里。孤儿节点没有 handler 所以不会误命中，但会污染后续
    /// 注册的冲突检测——`/a/*rest/b` 注册失败后残留的 `*rest`，会让之后合法的
    /// `/a/*other` 报 RouteConflict。
    fn validatePattern(pattern: []const u8) !void {
        var it = std.mem.splitScalar(u8, pattern, '/');
        var first = true;
        var saw_catch_all = false;
        var names: [MAX_PATTERN_PARAMS][]const u8 = undefined;
        var n: usize = 0;
        while (it.next()) |seg| {
            if (first) {
                first = false;
                if (seg.len == 0) continue; // 前导 /
            }
            if (seg.len == 0) continue; // 空段（连续 / 或尾斜杠）

            // catch-all 必须是最后一段，否则后续段永远不可达（回应审查 H3）。
            if (saw_catch_all) return error.InvalidRoute;

            if (seg[0] == '*') {
                saw_catch_all = true;
            } else if (seg[0] == ':') {
                // 只有 ':' 没有名字：空名参数在 PathParams 里是个取不到也删不掉的
                // 键，而且它与任何其它参数名都不相等，冲突检测形同虚设。直接拒绝。
                if (seg.len == 1) return error.InvalidRoute;
            } else {
                continue; // 静态段无需校验
            }

            // 同一 pattern 内参数名不得重复：PathParams 对同名 key 是原地覆盖，
            // 回溯撤销又只能按 key 删除，嵌套同名参数（/:id/x/:id）必然取错值。
            const name = seg[1..];
            for (names[0..n]) |existing| {
                if (std.mem.eql(u8, existing, name)) return error.InvalidRoute;
            }
            if (n == names.len) return error.InvalidRoute;
            names[n] = name;
            n += 1;
        }
    }

    /// 只查找不创建：在 parent 的 children 里找 seg 对应的**既有**子节点。
    /// 冲突判定与创建路径共用同一份逻辑（findOrCreateChild 也走这里）：
    /// 同层不同名 :param / *catch_all 是注册期歧义，返回 RouteConflict。
    /// 返回 null 表示「没有可复用的子节点，需要新建」。
    fn findChild(parent: *Node, seg: []const u8) !?*Node {
        // 检查是否已有匹配的子节点
        for (parent.children.items) |child| {
            if (seg.len > 0 and seg[0] == ':') {
                if (child.param_name != null) {
                    if (std.mem.eql(u8, child.param_name.?, seg[1..])) return child;
                    // 同层已有不同名的 :param → 路由歧义，匹配结果依赖注册顺序（回应审查 H2）。
                    return error.RouteConflict;
                }
                continue;
            }
            if (seg.len > 0 and seg[0] == '*') {
                if (child.catch_all_name != null) {
                    if (std.mem.eql(u8, child.catch_all_name.?, seg[1..])) return child;
                    // 同层已有不同名的 *catch_all → 歧义。
                    return error.RouteConflict;
                }
                continue;
            }
            if (std.mem.eql(u8, child.segment, seg)) return child;
        }

        // 若要新建 param/catch-all，但同层已存在另一个（不同名，上面已返回冲突的除外），
        // 也要拒绝：同层至多一个 param、至多一个 catch-all。
        if (seg.len > 0 and seg[0] == ':') {
            for (parent.children.items) |child| {
                if (child.param_name != null) return error.RouteConflict;
            }
        } else if (seg.len > 0 and seg[0] == '*') {
            for (parent.children.items) |child| {
                if (child.catch_all_name != null) return error.RouteConflict;
            }
        }

        return null;
    }

    fn findOrCreateChild(parent: *Node, seg: []const u8, alloc: std.mem.Allocator) !*Node {
        if (try findChild(parent, seg)) |child| return child;

        // 创建新子节点
        const child = try Node.init(alloc);
        if (seg.len > 0 and seg[0] == ':') {
            child.param_name = try alloc.dupe(u8, seg[1..]);
        } else if (seg.len > 0 and seg[0] == '*') {
            // 裸 "*"（整段只有一个 '*'，如 main.zig 注册的 /static/*）名字取整个
            // 段 "*"：按「去掉 '*' 前缀」的规则会得到空名，空名参数调用方根本
            // 取不到——http_static 正是按 ctx.param("*") 取 catch-all 值的。
            child.catch_all_name = if (seg.len == 1) "*" else try alloc.dupe(u8, seg[1..]);
        } else {
            child.segment = try alloc.dupe(u8, seg);
        }
        try parent.children.append(alloc, child);
        return child;
    }

    /// 匹配路径。命中时提取 path_params 到 state，返回 route（handler + 中间件）。
    pub const MatchResult = struct {
        route: ?Route = null,
        pattern_matched: bool = false,
        pattern: []const u8 = "",
        allowed_methods: [16]?http.Method = @splat(null),
        allowed_count: u8 = 0,
    };

    /// 匹配路径。参数绑定写进 `state.path_params`（内联数组，不分配），
    /// 所以不需要分配器。
    ///
    /// 路径段数超过 `MAX_PATH_SEGMENTS` 时返回 `error.TooManyPathSegments`
    /// 而不是继续递归（L-13）：matchNode 按段非尾递归，超长路径（/a/a/.../a、
    /// //////...）会打穿协程栈。Trie 是公开 API，防护在本层成立——
    /// 调用方决定呈现语义（Router.dispatch 把它归一成 404）。
    pub fn match(self: *const Trie, method: http.Method, path: []const u8, state: *RequestState) error{TooManyPathSegments}!MatchResult {
        if (tooManyPathSegments(path)) return error.TooManyPathSegments;
        var result = MatchResult{};
        self.matchNode(self.root, path, method, state, &result);
        return result;
    }

    fn matchNode(
        self: *const Trie,
        node: *Node,
        remaining: []const u8,
        method: http.Method,
        state: *RequestState,
        result: *MatchResult,
    ) void {
        // 到达路径末尾
        if (remaining.len == 0) {
            if (node.has_any_handler) {
                result.pattern_matched = true;
                result.pattern = node.pattern;
                if (node.handlers.get(method)) |r| {
                    result.route = r;
                } else {
                    // 收集 Allow 头
                    self.collectAllowed(node, result);
                }
            }
            return;
        }

        // 跳过前导 /
        const path = if (remaining[0] == '/') remaining[1..] else remaining;
        const seg_end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
        const seg = path[0..seg_end];

        if (seg.len == 0) {
            // 空段有两种成因，必须分开处理：
            //   path.len > 0 → 连续 '/'（"//a"），跳过错段继续匹配。
            //   path.len == 0 → 路径已到末尾且带尾斜杠（"/static/"），见下。
            if (path.len > 0) {
                self.matchNode(node, path, method, state, result);
                return;
            }
            // 先按「路径结束」在本节点结算（尾斜杠容错：/hello/ 命中 /hello）。
            self.matchNode(node, "", method, state, result);
            if (result.route != null or result.pattern_matched) return;
            // 本节点没命中，再给 *catch_all 一次「空剩余路径」的机会：否则
            // /static/ 会 404 而 /static/x 能命中，与上面的尾斜杠容错自相矛盾。
            for (node.children.items) |child| {
                if (child.catch_all_name) |name| {
                    const saved = state.path_params.len;
                    state.path_params.put(name, "") catch continue;
                    self.matchNode(child, "", method, state, result);
                    if (result.route != null or result.pattern_matched) return;
                    state.path_params.len = saved;
                }
            }
            return;
        }

        // 先匹配静态子节点
        for (node.children.items) |child| {
            if (child.param_name == null and child.catch_all_name == null) {
                if (std.mem.eql(u8, child.segment, seg)) {
                    self.matchNode(child, path[seg_end..], method, state, result);
                    // pattern_matched 也要停：路径已经精确命中一个有 handler 的节点
                    // （只是 method 不对 → 405）。继续往 :param / *catch_all 回落，
                    // 等于让更低优先级的 pattern 抢走本该 405 的请求，
                    // Allow 头和 route_pattern 也会跟着串到那个 pattern 上。
                    if (result.route != null or result.pattern_matched) return;
                }
            }
        }

        // 再匹配 :param 子节点
        for (node.children.items) |child| {
            if (child.param_name) |name| {
                // 用「回滚长度」而不是 remove(key) 撤销绑定：PathParams 是内联数组，
                // put 对同名 key 是原地覆盖、remove 是 swap-remove，遇到嵌套同名
                // 参数时 remove 会误删外层绑定。
                const saved = state.path_params.len;
                // 参数槽满时宁可放弃这条分支（404），也不要静默返回残缺参数。
                state.path_params.put(name, seg) catch continue;
                self.matchNode(child, path[seg_end..], method, state, result);
                if (result.route != null or result.pattern_matched) return;
                state.path_params.len = saved;
            }
        }

        // 最后匹配 *catch_all
        for (node.children.items) |child| {
            if (child.catch_all_name) |name| {
                const saved = state.path_params.len;
                state.path_params.put(name, path) catch continue;
                self.matchNode(child, "", method, state, result);
                if (result.route != null or result.pattern_matched) return;
                state.path_params.len = saved;
            }
        }
    }

    fn collectAllowed(self: *const Trie, node: *Node, result: *MatchResult) void {
        _ = self;
        var it = node.handlers.iterator();
        var has_get = false;
        while (it.next()) |entry| {
            if (entry.key == .GET) has_get = true;
            if (result.allowed_count < 16) {
                result.allowed_methods[result.allowed_count] = entry.key;
                result.allowed_count += 1;
            }
        }
        // P2-5：dispatch 实现了 HEAD→GET 回退，所以只要有 GET 就支持 HEAD。
        // 不把 HEAD 算进 Allow 会让 Allow 头与实际行为矛盾（RFC 9110 §10.2.1）。
        if (has_get and result.allowed_count < 16) {
            var already = false;
            var i: u8 = 0;
            while (i < result.allowed_count) : (i += 1) {
                if (result.allowed_methods[i] == .HEAD) {
                    already = true;
                    break;
                }
            }
            if (!already) {
                result.allowed_methods[result.allowed_count] = .HEAD;
                result.allowed_count += 1;
            }
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

test "Trie matches static route" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const handler = Handler.fromFn(struct {
        fn h(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.h);
    try trie.insert(.GET, "/hello", .{ .handler = handler });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    const result = try trie.match(.GET, "/hello", &state);
    try std.testing.expect(result.route != null);
}

test "Trie extracts path params" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const handler = Handler.fromFn(struct {
        fn h(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.h);
    try trie.insert(.GET, "/users/:id", .{ .handler = handler });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    const result = try trie.match(.GET, "/users/42", &state);
    try std.testing.expect(result.route != null);
    try std.testing.expectEqualStrings("42", state.path_params.get("id").?);
}

test "Trie returns 405 when pattern matches but method doesn't" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const handler = Handler.fromFn(struct {
        fn h(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.h);
    try trie.insert(.GET, "/items", .{ .handler = handler });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    const result = try trie.match(.POST, "/items", &state);
    try std.testing.expect(result.pattern_matched);
    try std.testing.expect(result.route == null);
    try std.testing.expect(result.allowed_count > 0);
    try std.testing.expectEqual(http.Method.GET, result.allowed_methods[0].?);
}

test "Trie catch_all matches remaining path" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const handler = Handler.fromFn(struct {
        fn h(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.h);
    try trie.insert(.GET, "/static/*filepath", .{ .handler = handler });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    const result = try trie.match(.GET, "/static/css/app.css", &state);
    try std.testing.expect(result.route != null);
    try std.testing.expectEqualStrings("css/app.css", state.path_params.get("filepath").?);
}

test "Trie detects route conflicts" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const handler = Handler.fromFn(struct {
        fn h(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.h);
    try trie.insert(.GET, "/users/:id", .{ .handler = handler });
    try std.testing.expectError(error.RouteConflict, trie.insert(.GET, "/users/:id", .{ .handler = handler }));
}

test "Trie deinit frees registered factory handler ctx (bug.md §5)" {
    const allocator = std.testing.allocator;
    const T = struct {
        tag: usize,
        pub fn init(a: std.mem.Allocator) !*@This() {
            const s = try a.create(@This());
            s.* = .{ .tag = 0 };
            return s;
        }
        pub fn handle(_: *@This(), _: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
        pub fn deinit(_: *@This()) void {}
    };

    var trie = try Trie.init(allocator);
    defer trie.deinit();

    // 同一 factory handler 挂多个方法：trie.deinit 应只释放一次 FactoryCtx
    //（去重）。重复释放会 double-free。
    const h = try Handler.initFactory(T, allocator);
    try trie.insert(.GET, "/factory", .{ .handler = h });
    try trie.insert(.POST, "/factory", .{ .handler = h });

    // 另一个独立 factory handler，一并由 trie 托管。
    const h2 = try Handler.initFactory(T, allocator);
    try trie.insert(.GET, "/other", .{ .handler = h2 });

    // 这里不手动调用 h.deinit()：FactoryCtx 由 std.testing.allocator 分配，
    // 若 trie.deinit 漏释放（或释放两次），泄漏/双重释放检测会失败。
}
test "Trie: 精确命中但 method 不匹配时不回落到更低优先级的 :param" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);
    try trie.insert(.POST, "/users/me", .{ .handler = h });
    try trie.insert(.GET, "/users/:id", .{ .handler = h });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    // /users/me 是精确命中，但该节点只有 POST → 应 405。
    // 旧实现会继续回落进 /users/:id，把 GET /users/me 交给 :id 的 handler，
    // 顺带把 route_pattern / Allow 也串成 /users/:id。
    const result = try trie.match(.GET, "/users/me", &state);
    try std.testing.expect(result.route == null);
    try std.testing.expect(result.pattern_matched);
    try std.testing.expectEqualStrings("/users/me", result.pattern);
    try std.testing.expectEqual(@as(u8, 1), result.allowed_count);
    try std.testing.expectEqual(http.Method.POST, result.allowed_methods[0].?);
}

test "Trie: catch_all 匹配带尾斜杠的空剩余路径" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);
    try trie.insert(.GET, "/static/*filepath", .{ .handler = h });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    // 静态路由允许 /hello/ 命中 /hello，catch_all 也必须允许空剩余路径，
    // 否则 /static/ 404 而 /static/x 命中，两套 trailing slash 语义打架。
    const result = try trie.match(.GET, "/static/", &state);
    try std.testing.expect(result.route != null);
    try std.testing.expectEqualStrings("", state.path_params.get("filepath").?);
}

test "Trie: 裸 * 的 catch_all 参数名取 '*'" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);
    // main.zig 就是这么注册静态目录的；http_static 按 ctx.param("*") 取值。
    try trie.insert(.GET, "/static/*", .{ .handler = h });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    const result = try trie.match(.GET, "/static/css/app.css", &state);
    try std.testing.expect(result.route != null);
    try std.testing.expectEqualStrings("css/app.css", state.path_params.get("*").?);
}

test "Trie: 非法 pattern 拒绝注册且不残留幽灵节点" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);
    // catch_all 不在末段
    try std.testing.expectError(error.InvalidRoute, trie.insert(.GET, "/a/*rest/b", .{ .handler = h }));
    // 上面若残留了 *rest 幽灵节点，这条合法注册会误报 RouteConflict
    try trie.insert(.GET, "/a/*other", .{ .handler = h });
    // 空参数名
    try std.testing.expectError(error.InvalidRoute, trie.insert(.GET, "/users/:", .{ .handler = h }));
    // 同一 pattern 内参数名重复
    try std.testing.expectError(error.InvalidRoute, trie.insert(.GET, "/:id/x/:id", .{ .handler = h }));
}

test "Trie: 参数个数超过 PathParams.CAP 注册时直接拒绝（旧行为：注册成功但永远 404）" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);

    // CAP+1 个参数：匹配时第 17 个 put 必失败 → 分支被放弃 → 永久 404，
    // 所以必须在注册时就拒掉。
    const over = comptime blk: {
        var p: []const u8 = "/";
        for (0..PathParams.CAP + 1) |i| p = p ++ std.fmt.comptimePrint(":p{d}/", .{i});
        break :blk p;
    };
    try std.testing.expectError(error.InvalidRoute, trie.insert(.GET, over, .{ .handler = h }));

    // 恰好 CAP 个参数是合法上限，必须能注册。
    const at_cap = comptime blk: {
        var p: []const u8 = "/";
        for (0..PathParams.CAP) |i| p = p ++ std.fmt.comptimePrint(":p{d}/", .{i});
        break :blk p;
    };
    try trie.insert(.GET, at_cap, .{ .handler = h });
}

// ── L-10：RouteConflict 不留幽灵节点 ──────────────────────────────────

test "Trie: RouteConflict 失败后 Trie 与插入前等价（无幽灵节点）" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);
    try trie.insert(.GET, "/api/users/:id", .{ .handler = h });

    // 冲突一：同层不同名参数（:uid 撞 :id）
    try std.testing.expectError(error.RouteConflict, trie.insert(.GET, "/api/users/:uid/posts", .{ .handler = h }));
    // 冲突二：同 method 重复注册同一 pattern
    try std.testing.expectError(error.RouteConflict, trie.insert(.GET, "/api/users/:id", .{ .handler = h }));

    var state = RequestState{ .arena = allocator };
    defer state.deinit();
    // 冲突插入后原路由仍能匹配、参数正确
    const r1 = try trie.match(.GET, "/api/users/42", &state);
    try std.testing.expect(r1.route != null);
    try std.testing.expectEqualStrings("42", state.path_params.get("id").?);

    var state2 = RequestState{ .arena = allocator };
    defer state2.deinit();
    // 错误路由不存在：冲突注册的深处段没有留下可命中的节点
    const r2 = try trie.match(.GET, "/api/users/42/posts", &state2);
    try std.testing.expect(r2.route == null);
    try std.testing.expect(!r2.pattern_matched);

    // 幽灵检测：若 :uid 以幽灵节点残留在 /api/users 下，这条合法注册
    //（复用 :id 往深处建链）会误报 RouteConflict。
    try trie.insert(.GET, "/api/users/:id/posts", .{ .handler = h });
    var state3 = RequestState{ .arena = allocator };
    defer state3.deinit();
    const r3 = try trie.match(.GET, "/api/users/7/posts", &state3);
    try std.testing.expect(r3.route != null);
    try std.testing.expectEqualStrings("7", state3.path_params.get("id").?);
}

// ── L-13：段数防护在 Trie.match 本身 ──────────────────────────────────

/// 测试辅助：构造 "/c/c/c/..."（segments 段），避免依赖已移除的字符串 `**` 运算符。
fn makeSegmentedPath(allocator: std.mem.Allocator, c: u8, segments: usize) ![]u8 {
    const buf = try allocator.alloc(u8, 1 + segments * 2);
    buf[0] = '/';
    for (0..segments) |i| {
        buf[1 + i * 2] = c;
        buf[2 + i * 2] = '/';
    }
    return buf;
}

test "Trie: 超过 MAX_PATH_SEGMENTS 的路径 match 报错不递归（L-13）" {
    const allocator = std.testing.allocator;
    var trie = try Trie.init(allocator);
    defer trie.deinit();

    const h = Handler.fromFn(struct {
        fn f(_: *@import("http_app").Context, _: *@import("http_protocol").Response) !void {}
    }.f);
    try trie.insert(.GET, "/hello", .{ .handler = h });

    var state = RequestState{ .arena = allocator };
    defer state.deinit();

    // 65 个段（66 个 '/'）：防护在 Trie.match 内部，绕过 Router 直用时同样生效
    // 本机 Zig 版本已无字符串 `**` 重复运算符，显式填充缓冲区构造长路径。
    const long_path = try makeSegmentedPath(allocator, 'a', MAX_PATH_SEGMENTS + 1);
    defer allocator.free(long_path);
    try std.testing.expectError(error.TooManyPathSegments, trie.match(.GET, long_path, &state));

    // 恰好 64 段不超限：走完匹配（该路径无路由 → 空结果而非错误）
    const at_limit = try makeSegmentedPath(allocator, 'x', MAX_PATH_SEGMENTS - 1);
    defer allocator.free(at_limit);
    const r = try trie.match(.GET, at_limit, &state);
    try std.testing.expect(r.route == null);

    // 普通路径不受影响
    const ok = try trie.match(.GET, "/hello", &state);
    try std.testing.expect(ok.route != null);
}

test {
    std.testing.refAllDecls(@This());
}
