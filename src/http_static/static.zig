//! 静态文件服务 — 迁移到新架构
//!
//! 修复 bug.md Part 2 P2：
//! - 路径遍历防护：检查 full_path[root_dir.len] == '/'
//!   （旧代码只用 startsWith，root="/foo" 能匹配 "/foobar/../../etc/passwd"）
//! - 大文件流式响应：用 res.stream() 而非整体读入内存

const std = @import("std");
const builtin = @import("builtin");

const http_app = @import("http_app");
const Context = http_app.Context;
const http_compress = @import("http_compress");
const http_protocol = @import("http_protocol");
const Response = http_protocol.Response;










/// 最大允许整体读入内存的文件大小（超过此大小则流式响应）
const MAX_BUFFERED_SIZE = 1 * 1024 * 1024; // 1 MB

pub const StaticFileServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    url_prefix: []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        root_dir: []const u8,
        url_prefix: []const u8,
    ) StaticFileServer {
        var normalized_prefix = url_prefix;
        if (normalized_prefix.len > 1 and normalized_prefix[normalized_prefix.len - 1] == '/') {
            normalized_prefix = normalized_prefix[0 .. normalized_prefix.len - 1];
        }
        // 修复 D5：去掉 root_dir 尾部 '/'，否则 isPathWithinRoot 的
        // full_path[root_dir.len]=='/' 检查会落到真实文件名字符上。
        var normalized_root = root_dir;
        // 修复 P2-14：Windows 下 root_dir 常写成 "F:\www\"，尾部剥离必须同时认
        // 反斜杠，否则 isPathWithinRoot 的边界字符检查会错位。
        while (normalized_root.len > 1) {
            const last = normalized_root[normalized_root.len - 1];
            if (last != '/' and last != '\\') break;
            normalized_root = normalized_root[0 .. normalized_root.len - 1];
        }
        return .{
            .allocator = allocator,
            .io = io,
            .root_dir = normalized_root,
            .url_prefix = normalized_prefix,
        };
    }

    /// 静态文件 handler
    pub fn handle(self: *const StaticFileServer, ctx: *Context, res: *Response) !void {
        const relative_path = if (ctx.param("*")) |p| p else (self.stripPrefix(ctx.request.path) orelse {
            _ = res.statusCode(.bad_request);
            try res.text("Invalid static path");
            return;
        });

        const raw_target = if (relative_path.len == 0) "index.html" else relative_path;

        // P2-9：先做 percent-decode，让带空格 / 中文 / 任意 %xx 的文件名可访问。
        // 顺序至关重要——必须「先 decode 再做 .. 与前缀校验」，反了 `%2e%2e`
        // 就能绕过 ".." 检查造成路径穿越。
        const target = percentDecode(ctx.arena, raw_target) catch {
            _ = res.statusCode(.bad_request);
            try res.text("Invalid static path");
            return;
        };

        // P2-10：按「路径段」判断 ".."，而不是整串 indexOf("..")。
        // 后者会误杀 my..file.txt / v1..2.tar.gz 这类合法文件名。
        // 顺带拒绝内嵌 NUL（%00）——部分平台会在 NUL 处截断路径造成穿越。
        if (hasDotDotSegment(target) or std.mem.indexOfScalar(u8, target, 0) != null) {
            _ = res.statusCode(.forbidden);
            try res.text("Access denied");
            return;
        }

        const full_path = try std.fs.path.join(ctx.arena, &.{ self.root_dir, target });

        // 修复 P2：路径遍历防护加强
        // 旧代码只用 startsWith(root_dir)，root="/foo" 能匹配 "/foobar/../../etc/passwd"
        // 修复：检查 full_path 紧跟 root_dir 之后的是 '/' 或 exactly root_dir
        if (!isPathWithinRoot(full_path, self.root_dir)) {
            _ = res.statusCode(.forbidden);
            try res.text("Access denied");
            return;
        }

        // 获取文件元数据。重要：用 ctx.io（当前连接协程的 io），不能用
        // 启动时捕获的 self.io——zio 的 io 绑定协程上下文，跨协程用会挂死。
        var stat = std.Io.Dir.cwd().statFile(ctx.io, full_path, .{}) catch |err| {
            switch (err) {
                error.FileNotFound => {
                    _ = res.statusCode(.not_found);
                    try res.text("File not found");
                },
                error.AccessDenied => {
                    _ = res.statusCode(.forbidden);
                    try res.text("Access denied");
                },
                // L-27：`/existing-file/` 之类路径的 stat 结果是 NotDir，语义是
                // 资源不存在；旧实现落入 else 回 500 并刷 err 日志（可被零成本刷屏）。
                error.NotDir => {
                    _ = res.statusCode(.not_found);
                    try res.text("File not found");
                },
                error.SymLinkLoop => {
                    _ = res.statusCode(.not_found);
                    try res.text("File not found");
                },
                else => {
                    // 修复低优先级表：不把实现细节（错误名）泄露给客户端，进日志。
                    std.log.err("static: statFile failed for '{s}': {s}", .{ full_path, @errorName(err) });
                    _ = res.statusCode(.internal_server_error);
                    try res.text("internal error");
                },
            }
            return;
        };

        // 目录请求：无尾斜杠 → 重定向补 "/"，有尾斜杠 → 直接 serve index.html。
        // （修复低优先级表：直接 serve index.html 会让 /dir/index.html 里的相对链接
        // 相对根解析而非相对 /dir/ 解析，基准错位；先重定向到带尾斜杠的位置。）
        var resolved_path = full_path;
        var resolved_ct = getContentType(full_path);
        if (stat.kind == .directory) {
            if (!std.mem.endsWith(u8, ctx.request.path, "/")) {
                const loc = try std.fs.path.join(ctx.arena, &.{ ctx.request.path, "/" });
                // L-28：目录重定向保留 query string（nginx 等实现的行为）。
                const final_loc = if (ctx.request.query.len > 0)
                    try std.fmt.allocPrint(ctx.arena, "{s}?{s}", .{ loc, ctx.request.query })
                else
                    loc;
                _ = try res.redirect(final_loc, false);
                return;
            }
            resolved_path = try std.fs.path.join(ctx.arena, &.{ full_path, "index.html" });
            resolved_ct = getContentType(resolved_path);
            stat = std.Io.Dir.cwd().statFile(ctx.io, resolved_path, .{}) catch {
                _ = res.statusCode(.not_found);
                try res.text("File not found");
                return;
            };
        }
        const content_type = resolved_ct;

        // 修复 D4：符号链接逃逸防护。
        // isPathWithinRoot 只做词法校验，根目录内指向 /etc/passwd 的 symlink
        // 仍会被当作根内文件返回。这里在文件确认存在后，用 realPath 解析真实
        // 路径（跟随所有 symlink），再校验真实路径仍在真实根目录内。
        if (!self.isResolvedPathWithinRoot(ctx.io, resolved_path)) {
            _ = res.statusCode(.forbidden);
            try res.text("Access denied");
            return;
        }

        // M-12：上面的路径校验之后，攻击者仍可在 open 前把符号链接换成指向
        // 根外的文件（TOCTOU）。这里只打开一次，并对**已打开的 fd** 再校验
        // 落点；metadata 也取自该 fd，后续所有读取复用它，不再按路径重开。
        const vf = self.openVerified(ctx, resolved_path) catch |err| {
            switch (err) {
                error.AccessDenied => {
                    _ = res.statusCode(.forbidden);
                    try res.text("Access denied");
                },
                error.FileNotFound => {
                    _ = res.statusCode(.not_found);
                    try res.text("File not found");
                },
                else => {
                    std.log.err("static: open verified file failed for '{s}': {s}", .{ resolved_path, @errorName(err) });
                    _ = res.statusCode(.internal_server_error);
                    try res.text("internal error");
                },
            }
            return;
        };
        defer vf.file.close(ctx.io);
        stat = vf.stat;

        // ETag —— 叠入 size + mtime（弱验证器已够）
        var etag_buf: [80]u8 = undefined;
        const etag = std.fmt.bufPrint(&etag_buf, "\"{d}-{d}\"", .{
            stat.size,
            stat.mtime.nanoseconds,
        }) catch "\"0\"";

        // Last-Modified（HTTP-date）
        var lm_buf: [40]u8 = undefined;
        const last_modified: ?[]const u8 = formatHttpDate(&lm_buf, stat.mtime.nanoseconds);

        // 条件请求：If-None-Match 优先于 If-Modified-Since。
        const inm_header = ctx.request.getHeader("If-None-Match");
        const inm_match = if (inm_header) |inm| ifNoneMatch(inm, etag) else false;
        // P2-12：If-Modified-Since 按语义（时间点）比较，而非字符串精确相等。
        // 客户端可能发送与我们生成格式不同、但语义上 >= mtime 的日期（如带前导零
        // 差异、或复用其它来源的 Last-Modified），字符串比较会漏掉合法 304。
        // 解析失败时回退到原字符串比较，保证不会误判为已修改。
        // L-24（RFC 9110 §13.2.2）：只要 If-None-Match 存在就不评估 IMS，
        // 即使 INM 不匹配——旧条件 `!inm_match` 会误把本应 200 的请求回 304。
        const ims_match = if (inm_header == null)
            (if (ctx.request.getHeader("If-Modified-Since")) |ims|
                ifModifiedSinceMatch(ims, stat.mtime.nanoseconds, last_modified)
            else
                false)
        else
            false;

        if (inm_match or ims_match) {
            // 304 仍应携带验证器（RFC 7232 §4.1）。
            _ = try res.header("ETag", etag);
            if (last_modified) |lm| _ = try res.header("Last-Modified", lm);
            _ = try res.header("Cache-Control", "public, max-age=3600");
            _ = res.statusCode(.not_modified);
            try res.text("");
            return;
        }

        _ = try res.header("ETag", etag);
        if (last_modified) |lm| _ = try res.header("Last-Modified", lm);
        _ = try res.header("Cache-Control", "public, max-age=3600");
        _ = try res.header("Accept-Ranges", "bytes");
        // L-29：所有静态响应统一 nosniff（若根目录承载用户上传，只挡 SVG 不够；
        // nosniff 对静态服务无副作用）。
        _ = try res.header("X-Content-Type-Options", "nosniff");

        // P2-11：SVG 可含脚本，内联访问用户上传目录下的 SVG 就是存储型 XSS
        // （nosniff 挡不住 image/svg+xml）。强制 attachment 下载，避免浏览器内联渲染执行脚本。
        if (std.mem.startsWith(u8, content_type, "image/svg+xml")) {
            _ = try res.header("Content-Disposition", "attachment");
        }

        // 协商是否 gzip 压缩（仅大文件 >MAX_BUFFERED_SIZE）。HEAD 分支也共用此逻辑，
        // 保证 HEAD 与同 URL 的压缩 GET 的 Vary / Content-Length 语义一致，避免污染共享缓存。
        // Range 与 gzip 不同时做（范围针对 identity 表示），因此 use_gzip 仅用于非 Range 分支。
        const accept_encoding = ctx.request.getHeader("accept-encoding") orelse "";
        const can_compress = stat.size > MAX_BUFFERED_SIZE and
            http_compress.shouldCompressContentType(content_type, http_compress.default_skip_types);
        const use_gzip = can_compress and
            http_compress.chooseEncoding(accept_encoding, &.{.gzip}) == .gzip;
        if (can_compress) _ = try res.header("Vary", "Accept-Encoding");

        // Range 请求（RFC 9110 §14.2）：仅支持单一 `bytes=a-b` 区间。
        //
        // 修复 bug.md §7：本块必须排在 HEAD 分支之前。RFC 9110 §9.3.2 要求
        // HEAD 的响应头与同请求的 GET 完全一致（HEAD+Range 同样应得 206 +
        // Content-Range）；旧顺序下 HEAD 先短路返回 200 + 全量 Content-Length，
        // 断点续传/分片下载客户端拿 HEAD 探测区间时会得到错误结果。
        if (ctx.request.getHeader("Range")) |range_hdr| {
            // 修复 P2-15：If-Range（RFC 9110 §14.6，MUST）。验证器不匹配时必须
            // 忽略 Range 回 200 全量，否则客户端缓存会把旧区间片段和新全量
            // 拼接成损坏文件。
            const if_range_ok = if (ctx.request.getHeader("If-Range")) |ir|
                ifRangeMatch(ir, etag, stat.mtime.nanoseconds)
            else
                true;
            if (if_range_ok) switch (parseByteRange(range_hdr, stat.size)) {
                .range => |rng| {
                    // HEAD + Range：头部与 GET 的 206 完全一致但不读文件。
                    if (ctx.request.method == .HEAD) {
                        return self.headRange(res, stat.size, content_type, rng);
                    }
                    return self.serveRange(ctx, res, vf.file, stat.size, content_type, rng);
                },
                .unsatisfiable => {
                    // 不可满足的范围 → 416 + Content-Range: bytes */size。
                    // HEAD 共用本分支：res.text 是单次写入，Content-Length 只写
                    // 一次（body 由 std 对 HEAD 自动省略），不会出现双 Content-Length。
                    var cr_buf: [48]u8 = undefined;
                    const cr = std.fmt.bufPrint(&cr_buf, "bytes */{d}", .{stat.size}) catch "bytes */0";
                    _ = try res.header("Content-Range", cr);
                    _ = res.statusCode(.range_not_satisfiable);
                    try res.text("Range Not Satisfiable");
                    return;
                },
                // 多区间 / 不可识别 unit：RFC 9110 §14.2 要求忽略该 Range，回 200 全量
                // （含 HEAD：落到下面的 HEAD-200 分支）。
                .ignore => {},
            };
        }

        // HEAD：只发头，不发 body（RFC 9110 §9.3.2）。
        //
        // 不能手写 Content-Length 再 res.text("")：std 的 respond() 会按 body.len
        // 另写一个 `content-length: 0`，wire 上出现两个不一致的 Content-Length。
        // RFC 9110 §8.6 要求接收方视为不可恢复错误，放在反代/CDN 后面就是请求走私原语
        // （已实测：HEAD /static/test.html 同时返回 content-length: 0 与 Content-Length: 34）。
        // 走 stream + 声明长度：std 对 HEAD 请求自动设 elide 标志，只发头不发 body，
        // 而 Stream.end() 已经处理了 eliding 下把 content_length 归零的情况。
        // 压缩命中时与 GET 一致走 content_length=null（压缩后长度未知）；否则声明 stat.size。
        if (ctx.request.method == .HEAD) {
            _ = res.statusCode(.ok);
            var head_buf: [64]u8 = undefined;
            var head_stream = try res.stream(&head_buf, .{
                .content_length = if (use_gzip) null else stat.size,
                .content_type = content_type,
            });
            try head_stream.end();
            return;
        }

        // 修复 fix.md 架构缺陷 #2：流式响应绕过缓冲中间件 → 压缩失效。
        // 在 StaticFileServer 内部检测 Accept-Encoding，对可压缩的大文件
        // 直接用 gzip 流式编码。P2-13：仅在大文件分支（>MAX_BUFFERED_SIZE）需要，
        // 小文件不走 gzip（旧代码在每个小文件请求都白跑一次 chooseEncoding），
        // 因此把协商推迟到这里；use_gzip 已在上方与 HEAD 分支共享计算。
        // 大文件流式响应
        if (stat.size > MAX_BUFFERED_SIZE) {
            // 大文件流式响应。use_gzip / can_compress / accept_encoding 已在上方
            // （HEAD 分支之前）协商并共享计算，这里直接复用。
            // M-12：复用上面已校验的 fd，不再按路径重开（否则校验与读取之间
            // 仍有 TOCTOU 窗口）。
            const file = vf.file;

            if (use_gzip) {
                // gzip 流式压缩：Content-Length 未知（压缩后大小不确定）
                _ = try res.header("Content-Encoding", "gzip");
                // 修复 P2-16：Vary: Accept-Encoding 已在上方 can_compress 分支追加，
                // use_gzip 蕴含 can_compress，这里再加会产生重复响应头。
                var stream_buf: [8192]u8 = undefined;
                var stream = try res.stream(&stream_buf, .{
                    .content_length = null,
                    .content_type = content_type,
                });

                // flate.Compress 是 ~224KB 的巨型 struct，hist_buf 64KB，都必须堆分配：
                // 放在 zio 协程栈上会溢出 guard page 崩溃（与 compress() 同根因）。
                const hist_buf = try ctx.arena.alloc(u8, std.compress.flate.max_window_len);
                const encoder = try ctx.arena.create(std.compress.flate.Compress);
                // 修复低优先级表：编码器 init 失败绝不能以 `Content-Encoding: gzip` + 空/残缺
                // body 结束响应（那会被当成一个看似完整实则非法的 gzip 流）。init 失败直接
                // 向上抛错 → 连接被关闭，客户端不会把残缺响应当作完整 gzip 解析。
                try http_compress.initStreamingEncoder(
                    encoder,
                    stream.writer(),
                    hist_buf,
                    .gzip,
                    .default,
                );

                var file_read_buf: [16 * 1024]u8 = undefined;
                var offset: u64 = 0;
                while (offset < stat.size) {
                    const to_read = @min(file_read_buf.len, stat.size - offset);
                    const bufs: []const []u8 = &.{file_read_buf[0..to_read]};
                    // 读错直接传播，不静默截断（否则 Content-Length 不符 / 连接错帧）。
                    const n = try file.readPositional(ctx.io, bufs, offset);
                    // 修复 P2-17：n==0 说明文件在 stat 之后被并发截断。gzip 分帧虽
                    // 不会坏，但静默 break 等于无错交付半截内容——必须报错终止。
                    if (n == 0) return error.UnexpectedEof;
                    try encoder.writer.writeAll(file_read_buf[0..n]);
                    try stream.flush();
                    offset += n;
                }
                try encoder.finish();
                try stream.end();
            } else {
                // 不压缩的直接流式。
                // 修复 D6：旧代码用 stat.size 作 content_length，但文件可能在 stat 之后
                // 被并发截断，短读 break 后发送字节少于声明→content-length 不符
                // → keep-alive 连接错帧（Debug 下还会触 endUnflushed 的 len==0 断言）。
                // 改用 chunked（content_length=null），无论实际读到多少都能正确成帧。
                var stream_buf: [8192]u8 = undefined;
                var stream = try res.stream(&stream_buf, .{
                    .content_length = null,
                    .content_type = content_type,
                });

                var file_read_buf: [16 * 1024]u8 = undefined;
                var offset: u64 = 0;
                while (offset < stat.size) {
                    const to_read = @min(file_read_buf.len, stat.size - offset);
                    const bufs: []const []u8 = &.{file_read_buf[0..to_read]};
                    const n = try file.readPositional(ctx.io, bufs, offset);
                    // 修复 P2-17：同上（本分支是 chunked，不会撞 BodyWriter 断言，
                    // 但同样不能无错交付半截文件）。
                    if (n == 0) return error.UnexpectedEof;
                    try stream.writeAll(file_read_buf[0..n]);
                    offset += n;
                }
                try stream.end();
            }
        } else {
            // 小文件：从已校验的 fd 整体读入内存（M-12）。
            const file_content = self.readVerifiedFile(ctx, vf) catch |err| {
                switch (err) {
                    error.StreamTooLong => {
                        // 修复低优先级表：stat 后文件增大导致读取超限，语义是服务器侧问题，
                        // 不是请求体过大——改回 500 而非 413。
                        std.log.err("static: file grew past limit while reading '{s}'", .{resolved_path});
                        _ = res.statusCode(.internal_server_error);
                        try res.text("internal error");
                    },
                    else => {
                        std.log.err("static: readFileAlloc failed for '{s}': {s}", .{ resolved_path, @errorName(err) });
                        _ = res.statusCode(.internal_server_error);
                        try res.text("internal error");
                    },
                }
                return;
            };

            try res.statusCode(.ok).raw(file_content, content_type);
        }
    }

    /// 已解析的字节区间（包含 start..end）。
    const ByteRange = struct { start: u64, end: u64 };

    /// 响应单一字节区间：206 + Content-Range，流式发范围内字节。
    fn serveRange(
        self: *const StaticFileServer,
        ctx: *Context,
        res: *Response,
        file: std.Io.File,
        total: u64,
        content_type: []const u8,
        rng: ByteRange,
    ) !void {
        _ = self;
        const len = rng.end - rng.start + 1;

        var cr_buf: [64]u8 = undefined;
        const cr = std.fmt.bufPrint(&cr_buf, "bytes {d}-{d}/{d}", .{ rng.start, rng.end, total }) catch "";
        _ = try res.header("Content-Range", cr);

        // M-12：file 由调用方从已校验的 fd 传入，不再按路径重开。
        _ = res.statusCode(.partial_content);
        var stream_buf: [8192]u8 = undefined;
        var stream = try res.stream(&stream_buf, .{
            .content_length = len,
            .content_type = content_type,
        });

        var file_read_buf: [16 * 1024]u8 = undefined;
        var offset: u64 = rng.start;
        var remaining: u64 = len;
        while (remaining > 0) {
            const to_read = @min(file_read_buf.len, remaining);
            const bufs: []const []u8 = &.{file_read_buf[0..to_read]};
            const n = try file.readPositional(ctx.io, bufs, offset);
            // 这里已经声明了 content_length = len。少写字节会撞上 std
            // BodyWriter.endUnflushed 的 `assert(len == 0)` → 进程级 panic。
            // 文件在 stat 之后被并发截断（日志轮转、部署替换）即触发。
            // 必须以错误终止（连接会被关闭），不能像旧代码那样 break。
            if (n == 0) return error.UnexpectedEof;
            try stream.writeAll(file_read_buf[0..n]);
            offset += n;
            remaining -= n;
        }
        try stream.end();
    }

    /// 响应 HEAD + Range：状态行与头部（206 + Content-Range + 区间长度）与
    /// serveRange 完全一致，但不打开文件、不读任何字节；body 由 std 对 HEAD
    /// 自动 elide。走 stream + 声明长度（同 HEAD-200 分支），避免手写
    /// Content-Length 造成双头。修复 bug.md §7。
    fn headRange(
        self: *const StaticFileServer,
        res: *Response,
        total: u64,
        content_type: []const u8,
        rng: ByteRange,
    ) !void {
        _ = self;
        const len = rng.end - rng.start + 1;

        var cr_buf: [64]u8 = undefined;
        const cr = std.fmt.bufPrint(&cr_buf, "bytes {d}-{d}/{d}", .{ rng.start, rng.end, total }) catch "";
        _ = try res.header("Content-Range", cr);

        _ = res.statusCode(.partial_content);
        var head_buf: [64]u8 = undefined;
        var head_stream = try res.stream(&head_buf, .{
            .content_length = len,
            .content_type = content_type,
        });
        try head_stream.end();
    }

    fn stripPrefix(self: *const StaticFileServer, path: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, self.url_prefix)) return null;
        var rest = path[self.url_prefix.len..];
        // 修复 M13：url_prefix="/static" 不能匹配 "/staticevil/x"——紧随前缀之后
        // 必须是段分隔符 '/' 或已到结尾，否则视为未命中（与 isPathWithinRoot 同构）。
        if (rest.len > 0 and rest[0] != '/') return null;
        if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        return rest;
    }

    /// 修复 D4：解析后的真实路径（跟随 symlink）必须仍在真实根目录内。
    /// 用 realPathFile 解析 root 与目标文件，再做词法前缀校验。
    /// 解析失败（如平台不支持）保守拒绝（返回 false）。
    fn isResolvedPathWithinRoot(self: *const StaticFileServer, io: std.Io, path: []const u8) bool {
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        var file_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_n = std.Io.Dir.cwd().realPathFile(io, self.root_dir, &root_buf) catch return false;
        const file_n = std.Io.Dir.cwd().realPathFile(io, path, &file_buf) catch return false;
        return isPathWithinRoot(file_buf[0..file_n], root_buf[0..root_n]);
    }

    /// M-12：TOCTOU 修复——先打开 fd，再对**已打开的 fd** 校验真实路径仍落在
    /// 根目录内；metadata 也来自同一个 fd（而不是再次按路径 stat/open）。
    /// macOS 用 F_GETPATH，Linux 用 /proc/self/fd/<fd>，其它平台退回路径校验。
    fn isOpenedFileWithinRoot(self: *const StaticFileServer, io: std.Io, file: std.Io.File, path: []const u8) bool {
        var fd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const fd_len: usize = switch (builtin.os.tag) {
            .macos, .ios, .tvos, .watchos => blk: {
                @memset(&fd_buf, 0);
                switch (std.posix.errno(std.posix.system.fcntl(file.handle, std.posix.F.GETPATH, &fd_buf))) {
                    .SUCCESS => break :blk std.mem.indexOfScalar(u8, &fd_buf, 0) orelse fd_buf.len,
                    else => return false,
                }
            },
            .linux => blk: {
                var link_buf: [64]u8 = undefined;
                const link = std.fmt.bufPrint(&link_buf, "/proc/self/fd/{d}", .{file.handle}) catch return false;
                break :blk std.Io.Dir.cwd().readLink(io, link, &fd_buf) catch return false;
            },
            // 修复：旧代码用 `self.root_dir` 自比，isResolvedPathWithinRoot 恒返回
            // true（TOCTOU 防护在非 mac/linux 平台上完全失效）。改用实际打开路径。
            else => return self.isResolvedPathWithinRoot(io, path),
        };
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_n = std.Io.Dir.cwd().realPathFile(io, self.root_dir, &root_buf) catch return false;
        // fd_buf 已经是内核解析后的绝对路径；比较它是否在 root 内。
        return isPathWithinRoot(fd_buf[0..fd_len], root_buf[0..root_n]);
    }

    /// 打开一次并校验 fd 的落点；返回 fd 与其权威 metadata。
    fn openVerified(self: *const StaticFileServer, ctx: *Context, path: []const u8) !VerifiedFile {
        const file = try std.Io.Dir.cwd().openFile(ctx.io, path, .{});
        errdefer file.close(ctx.io);
        const stat = try file.stat(ctx.io);
        if (!self.isOpenedFileWithinRoot(ctx.io, file, path)) return error.AccessDenied;
        return .{ .file = file, .stat = stat };
    }

    const VerifiedFile = struct { file: std.Io.File, stat: std.Io.File.Stat };

    /// 从已校验的 fd 读取整个小文件（不再按路径二次打开）。
    fn readVerifiedFile(self: *const StaticFileServer, ctx: *Context, vf: VerifiedFile) ![]const u8 {
        _ = self;
        if (vf.stat.size > MAX_BUFFERED_SIZE) return error.StreamTooLong;
        const buf = try ctx.arena.alloc(u8, @intCast(vf.stat.size));
        var offset: u64 = 0;
        while (offset < vf.stat.size) {
            const n = try vf.file.readPositional(ctx.io, &.{buf[@intCast(offset)..]}, offset);
            if (n == 0) return error.UnexpectedEof;
            offset += n;
        }
        return buf;
    }
};

/// Range 解析结果：区分「可满足、不可满足（416）、忽略（200 全量）」三类。
const RangeResult = union(enum) {
    /// 可满足的单区间 → 206。
    range: StaticFileServer.ByteRange,
    /// 不可满足（start>=size / bytes=-0 / 语法非法）→ 416。
    unsatisfiable,
    /// 多区间或不可识别 unit：RFC 9110 §14.2 要求忽略该 Range，回 200 全量。
    ignore,
};

/// 解析 `Range: bytes=a-b` 头（单一区间），返回包含区间 [start, end]。
/// 支持：`bytes=0-499`、`bytes=500-`（到末尾）、`bytes=-500`（最后 500 字节）。
/// 返回语义：
///  - `.range`：可满足的单区间，调用方回 206。
///  - `.unsatisfiable`：start>=size / bytes=-0 / 语法非法，调用方回 416。
///  - `.ignore`：多区间或不可识别的 range-unit，调用方应忽略 Range 回 200 全量。
fn parseByteRange(header: []const u8, size: u64) RangeResult {
    const prefix = "bytes=";
    // 不可识别的 range-unit（非 bytes=）→ 忽略，回 200 全量（RFC 9110 §14.2）。
    if (!std.mem.startsWith(u8, header, prefix)) return .ignore;
    const spec = header[prefix.len..];
    // 多区间（含 `,`）：不支持 → 忽略，回 200 全量。
    if (std.mem.indexOfScalar(u8, spec, ',') != null) return .ignore;
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return .unsatisfiable;
    const start_str = std.mem.trim(u8, spec[0..dash], " \t");
    const end_str = std.mem.trim(u8, spec[dash + 1 ..], " \t");

    if (size == 0) return .unsatisfiable;

    if (start_str.len == 0) {
        // 后缀形式 `-N`：最后 N 字节。
        const n = std.fmt.parseInt(u64, end_str, 10) catch return .unsatisfiable;
        if (n == 0) return .unsatisfiable; // bytes=-0 → 416
        const start = if (n >= size) 0 else size - n;
        return .{ .range = .{ .start = start, .end = size - 1 } };
    }

    const start = std.fmt.parseInt(u64, start_str, 10) catch return .unsatisfiable;
    if (start >= size) return .unsatisfiable; // 起点越界 → 416
    const end = if (end_str.len == 0)
        size - 1
    else blk: {
        const e = std.fmt.parseInt(u64, end_str, 10) catch return .unsatisfiable;
        break :blk @min(e, size - 1);
    };
    if (end < start) return .unsatisfiable;
    return .{ .range = .{ .start = start, .end = end } };
}

/// P2-9：对 URL 路径做 percent-decode（`%XX` → 字节）。
/// 不把 `+` 当空格（那是 application/x-www-form-urlencoded 的规则，路径不适用）。
/// 非法 `%XX`（不足两位或非十六进制）返回 error.InvalidPercentEncoding。
fn percentDecode(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '%') {
            if (i + 2 >= s.len) return error.InvalidPercentEncoding;
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch return error.InvalidPercentEncoding;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch return error.InvalidPercentEncoding;
            try out.append(allocator, @as(u8, hi) * 16 + lo);
            i += 3;
        } else {
            try out.append(allocator, c);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// P2-10：按路径段判断是否含 `..`（而不是整串 indexOf）。
/// `/` 与 `\`（Windows）都作为分隔符，这样 "my..file" 合法而 "a/../b" 被拒绝。
fn hasDotDotSegment(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// 修复 P2：路径遍历防护
/// 检查 full_path 要么等于 root_dir，要么紧跟 root_dir 后面是 '/'。
/// 这样 root="/foo" 不会匹配 "/foobar/../../etc/passwd"。
fn isPathWithinRoot(full_path: []const u8, root_dir: []const u8) bool {
    if (full_path.len < root_dir.len) return false;
    if (!std.mem.eql(u8, full_path[0..root_dir.len], root_dir)) return false;
    if (full_path.len == root_dir.len) return true;
    // 紧跟 root_dir 之后必须是路径分隔符。
    // 修复 P2-14：Windows 上 std.fs.path.join 产出原生 '\'（混合分隔符合法），
    // realPathFile 返回全 '\'；只接受 '/' 会让 Windows 下所有静态请求被误拒 403。
    const sep = full_path[root_dir.len];
    return sep == '/' or sep == '\\';
}

/// If-Range 验证器比较（RFC 9110 §14.6 / RFC 7232 §3.2）。
/// 支持的形态：
/// - `*`：恒匹配（无条件应用 Range）；
/// - 强 ETag（`"` 开头）：与当前 ETag 字节全等才算匹配；
/// - 弱 ETag（`W/` 开头）：恒不匹配——弱验证器不能用于 If-Range（RFC 7232 §2.2.2）；
/// - HTTP-date：与 Last-Modified 按语义比较，mtime <= 该时刻算匹配；
/// - 解析失败：保守视为不匹配（忽略 Range，回 200 全量）。
fn ifRangeMatch(header: []const u8, etag: []const u8, mtime_ns: i128) bool {
    const v = std.mem.trim(u8, header, " \t");
    if (v.len == 0) return false;
    if (std.mem.eql(u8, v, "*")) return true;
    if (std.mem.startsWith(u8, v, "W/")) return false;
    if (v[0] == '"') return std.mem.eql(u8, v, etag);
    const dt = parseHttpDate(v) orelse return false;
    const mtime_sec = @divFloor(mtime_ns, std.time.ns_per_s);
    return mtime_sec <= dt;
}

fn getContentType(path: []const u8) []const u8 {
    const ext_raw = std.fs.path.extension(path);
    // 小写化后比较（大小写不敏感：PHOTO.JPG 也能识别）。
    var buf: [16]u8 = undefined;
    if (ext_raw.len == 0 or ext_raw.len > buf.len) return "application/octet-stream";
    // std.ascii.lowerString 原地小写化并返回 void（旧快照返回 []u8）。
    const ext = buf[0..ext_raw.len];
    std.ascii.lowerString(ext, ext_raw);
    const type_map = .{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".htm", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".json", "application/json" },
        .{ ".xml", "application/xml" },
        .{ ".wasm", "application/wasm" },
        .{ ".map", "application/json" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".avif", "image/avif" },
        .{ ".svg", "image/svg+xml; charset=utf-8" },
        .{ ".ico", "image/x-icon" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".pdf", "application/pdf" },
        .{ ".zip", "application/zip" },
        .{ ".mp4", "video/mp4" },
        .{ ".mp3", "audio/mpeg" },
    };
    inline for (type_map) |entry| {
        if (std.mem.eql(u8, ext, entry[0])) return entry[1];
    }
    return "application/octet-stream";
}

/// If-None-Match 匹配：支持 `*`、逗号列表、弱验证器 `W/` 前缀（RFC 7232 §3.2）。
fn ifNoneMatch(header: []const u8, etag: []const u8) bool {
    const trimmed = std.mem.trim(u8, header, " \t");
    if (std.mem.eql(u8, trimmed, "*")) return true;
    var it = std.mem.splitScalar(u8, header, ',');
    while (it.next()) |raw| {
        var t = std.mem.trim(u8, raw, " \t");
        if (std.mem.startsWith(u8, t, "W/")) t = t[2..];
        var e = etag;
        if (std.mem.startsWith(u8, e, "W/")) e = e[2..];
        if (std.mem.eql(u8, t, e)) return true;
    }
    return false;
}

/// 把纳秒级 Unix 时间戳格式化为 HTTP-date（导出供诊断用）。
pub fn formatHttpDateForTest(buf: []u8, mtime_ns: i128) ?[]const u8 {
    return formatHttpDate(buf, mtime_ns);
}

/// 把纳秒级 Unix 时间戳格式化为 HTTP-date（IMF-fixdate，RFC 9110 §5.6.7）。
/// 失败时返回 null（调用方自行省略 Last-Modified）。
fn formatHttpDate(buf: []u8, mtime_ns: i128) ?[]const u8 {
    if (mtime_ns <= 0) return null;
    const secs: u64 = @intCast(@divTrunc(mtime_ns, 1_000_000_000));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const weekday = @mod(ed.day + 4, 7); // 1970-01-01 是周四(4)
    const wdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        wdays[weekday],
        md.day_index + 1,
        months[md.month.numeric() - 1],
        yd.year,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch null;
}

/// P2-12：判断 If-Modified-Since 是否满足「未修改」（即 mtime <= 请求日期）。
/// 先尝试把 IMS 解析成 Unix 秒做语义比较；解析失败时回退到与我们生成的
/// Last-Modified 字符串精确相等（保持旧行为，绝不误判为已修改）。
fn ifModifiedSinceMatch(ims: []const u8, mtime_ns: i128, last_modified: ?[]const u8) bool {
    if (mtime_ns <= 0) return false;
    const mtime_sec: i64 = @intCast(@divTrunc(mtime_ns, 1_000_000_000));
    if (parseHttpDate(ims)) |ims_sec| {
        // 资源最后修改时间 <= 客户端已缓存时间 → 未修改 → 304。
        return mtime_sec <= ims_sec;
    }
    // 无法解析：回退字符串精确比较。
    return last_modified != null and std.mem.eql(u8, std.mem.trim(u8, ims, " "), last_modified.?);
}

/// 解析 HTTP-date 为 Unix 秒。仅支持 RFC 9110 首选的 IMF-fixdate 格式
/// （`Sun, 06 Nov 1994 08:49:37 GMT`），这也是我们自己 formatHttpDate 产出的格式，
/// 覆盖了绝大多数真实客户端。解析失败返回 null。
fn parseHttpDate(s_raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, s_raw, " \t");
    // 形如：Wdy, DD Mon YYYY HH:MM:SS GMT（长度 29）。
    // 逗号后按空白切词，最少需要 6 段：DD Mon YYYY HH:MM:SS [GMT]。
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    var it = std.mem.tokenizeAny(u8, s[comma + 1 ..], " ");
    const day_str = it.next() orelse return null;
    const mon_str = it.next() orelse return null;
    const year_str = it.next() orelse return null;
    const time_str = it.next() orelse return null;

    const day = std.fmt.parseInt(u16, day_str, 10) catch return null;
    const year = std.fmt.parseInt(u16, year_str, 10) catch return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var month: u4 = 0;
    for (months, 0..) |m, i| {
        if (std.mem.eql(u8, m, mon_str)) {
            month = @intCast(i + 1);
            break;
        }
    }
    if (month == 0) return null;
    if (day < 1 or day > 31) return null;
    if (year < 1970) return null;

    var time_it = std.mem.tokenizeScalar(u8, time_str, ':');
    const hh = std.fmt.parseInt(u8, time_it.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(u8, time_it.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(u8, time_it.next() orelse return null, 10) catch return null;
    if (hh > 23 or mm > 59 or ss > 60) return null;

    // 按 Unix 纪元累加天数（含闰年）。
    var days: i64 = 0;
    var y: u16 = 1970;
    while (y < year) : (y += 1) {
        days += if (isLeapYear(y)) 366 else 365;
    }
    const mdays = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var m: u4 = 1;
    while (m < month) : (m += 1) {
        days += mdays[m - 1];
        if (m == 2 and isLeapYear(year)) days += 1;
    }
    days += @as(i64, day) - 1;

    return days * 86400 + @as(i64, hh) * 3600 + @as(i64, mm) * 60 + @as(i64, ss);
}

fn isLeapYear(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

// ===========================================================================
// Tests
// ===========================================================================

test "getContentType" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", getContentType("index.html"));
    try std.testing.expectEqualStrings("text/css; charset=utf-8", getContentType("style.css"));
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", getContentType("app.js"));
    try std.testing.expectEqualStrings("image/png", getContentType("logo.png"));
    try std.testing.expectEqualStrings("application/wasm", getContentType("mod.wasm"));
    try std.testing.expectEqualStrings("application/octet-stream", getContentType("unknown.xyz"));
    // 大小写不敏感
    try std.testing.expectEqualStrings("image/jpeg", getContentType("PHOTO.JPG"));
}

test "ifNoneMatch" {
    try std.testing.expect(ifNoneMatch("*", "\"abc\""));
    try std.testing.expect(ifNoneMatch("\"abc\"", "\"abc\""));
    try std.testing.expect(ifNoneMatch("\"x\", \"abc\"", "\"abc\""));
    try std.testing.expect(ifNoneMatch("W/\"abc\"", "\"abc\""));
    try std.testing.expect(!ifNoneMatch("\"other\"", "\"abc\""));
}

test "isPathWithinRoot - exact match" {
    try std.testing.expect(isPathWithinRoot("/var/www", "/var/www"));
}

test "isPathWithinRoot - valid subpath" {
    try std.testing.expect(isPathWithinRoot("/var/www/index.html", "/var/www"));
    try std.testing.expect(isPathWithinRoot("/var/www/subdir/file.txt", "/var/www"));
}

test "isPathWithinRoot - blocks traversal (prefix match without separator)" {
    // 修复 P2：root="/foo" 不应匹配 "/foobar/../../etc/passwd"
    try std.testing.expect(!isPathWithinRoot("/foobar/../../etc/passwd", "/foo"));
    try std.testing.expect(!isPathWithinRoot("/foobar", "/foo"));
}

test "isPathWithinRoot - shorter path rejected" {
    try std.testing.expect(!isPathWithinRoot("/var", "/var/www"));
}

test "isPathWithinRoot - different root rejected" {
    try std.testing.expect(!isPathWithinRoot("/etc/passwd", "/var/www"));
}

test "stripPrefix - separator boundary (M13)" {
    var s = StaticFileServer{
        .allocator = undefined,
        .io = undefined,
        .root_dir = undefined,
        .url_prefix = "/static",
    };
    // 命中：前缀后紧跟 '/' 或已到结尾
    try std.testing.expectEqualStrings("", s.stripPrefix("/static").?);
    try std.testing.expectEqualStrings("index.html", s.stripPrefix("/static/index.html").?);
    try std.testing.expectEqualStrings("sub/file.txt", s.stripPrefix("/static/sub/file.txt").?);
    // M13：前缀后不是 '/'（如 /staticevil/x）→ 未命中
    try std.testing.expect(s.stripPrefix("/staticevil/x") == null);
    try std.testing.expect(s.stripPrefix("/statician") == null);
    // 完全不同路径 → 未命中
    try std.testing.expect(s.stripPrefix("/other") == null);
}

test "isPathWithinRoot accepts both separators (P2-14 regression)" {
    // Windows：join 产出原生 '\'，且允许混合分隔符（边界 '\'、内层 '/'）
    try std.testing.expect(isPathWithinRoot("F:\\www\\sub\\a.txt", "F:\\www"));
    try std.testing.expect(isPathWithinRoot("F:\\www\\sub/a.txt", "F:\\www"));
    // POSIX
    try std.testing.expect(isPathWithinRoot("/var/www/a.txt", "/var/www"));
    // 恰好等于 root
    try std.testing.expect(isPathWithinRoot("/var/www", "/var/www"));
    // 兄弟目录前缀冲突必须拒绝
    try std.testing.expect(!isPathWithinRoot("F:\\www2\\x", "F:\\www"));
    try std.testing.expect(!isPathWithinRoot("/var/www2/a.txt", "/var/www"));
    // 比 root 短
    try std.testing.expect(!isPathWithinRoot("/var/w", "/var/www"));
}

test "init strips trailing '/' and backslash from root_dir (P2-14 regression)" {
    const a = std.testing.allocator;
    var s = StaticFileServer.init(a, undefined, "F:\\www\\", "/static");
    try std.testing.expectEqualStrings("F:\\www", s.root_dir);
    s = StaticFileServer.init(a, undefined, "/var/www/", "/static");
    try std.testing.expectEqualStrings("/var/www", s.root_dir);
    // 单="/"根不能被剥成空
    s = StaticFileServer.init(a, undefined, "/", "/static");
    try std.testing.expectEqualStrings("/", s.root_dir);
    // url_prefix 尾部 '/' 照旧剥离
    s = StaticFileServer.init(a, undefined, "/var/www", "/static/");
    try std.testing.expectEqualStrings("/static", s.url_prefix);
}

test "ifRangeMatch validator forms (P2-15 regression)" {
    const etag = "\"100-200\"";
    // '*' 恒匹配
    try std.testing.expect(ifRangeMatch("*", etag, 1_000));
    // 强 ETag 必须字节全等
    try std.testing.expect(ifRangeMatch(etag, etag, 1_000));
    try std.testing.expect(!ifRangeMatch("\"100-201\"", etag, 1_000));
    // 弱 ETag 恒不匹配（不能用于 If-Range 条件）
    try std.testing.expect(!ifRangeMatch("W/\"100-200\"", etag, 1_000));
    // HTTP-date：mtime_sec <= 该时刻 → 匹配；晚于 → 不匹配
    try std.testing.expect(ifRangeMatch("Wed, 21 Oct 2015 07:28:00 GMT", etag, 1_000));
    try std.testing.expect(!ifRangeMatch("Wed, 21 Oct 2015 07:28:00 GMT", etag, 2_000_000_000_000_000_000));
    // 无法解析 → 保守视为不匹配（忽略 Range）
    try std.testing.expect(!ifRangeMatch("garbage", etag, 1_000));
}

test "parseByteRange" {
    const R = StaticFileServer.ByteRange;
    const expectRange = struct {
        fn e(hdr: []const u8, size: u64, expected: R) !void {
            switch (parseByteRange(hdr, size)) {
                .range => |r| try std.testing.expectEqual(expected, r),
                else => return error.TestUnexpectedResult,
            }
        }
    }.e;
    const expectTag = struct {
        fn e(hdr: []const u8, size: u64, tag: std.meta.Tag(RangeResult)) !void {
            if (std.meta.activeTag(parseByteRange(hdr, size)) != tag) return error.TestUnexpectedResult;
        }
    }.e;

    // 可满足的单区间 → .range
    try expectRange("bytes=0-499", 1000, R{ .start = 0, .end = 499 });
    // 开放结尾 → 到最后
    try expectRange("bytes=500-", 1000, R{ .start = 500, .end = 999 });
    // 后缀：最后 500 字节
    try expectRange("bytes=-500", 1000, R{ .start = 500, .end = 999 });
    // end 越界 → 截到 size-1
    try expectRange("bytes=0-5000", 1000, R{ .start = 0, .end = 999 });
    // start 越界 → 416
    try expectTag("bytes=1000-", 1000, .unsatisfiable);
    // M12：多区间 → 忽略，回 200 全量（RFC 9110 §14.2）
    try expectTag("bytes=0-1,2-3", 1000, .ignore);
    // 不可识别的 range-unit（非 bytes=）→ 忽略，回 200 全量
    try expectTag("items=0-1", 1000, .ignore);
    // bytes=-0 → 416
    try expectTag("bytes=-0", 1000, .unsatisfiable);
    // 空文件 → 416
    try expectTag("bytes=0-0", 0, .unsatisfiable);
    // 语法非法 → 416
    try expectTag("bytes=abc", 1000, .unsatisfiable);
    try expectTag("bytes=5-abc", 1000, .unsatisfiable);
}

test {
    std.testing.refAllDecls(@This());
}

test "percentDecode - basic" {
    const a = std.testing.allocator;
    const r1 = try percentDecode(a, "%74est.html");
    defer a.free(r1);
    try std.testing.expectEqualStrings("test.html", r1);
    // 中文（UTF-8）%E4%B8%AD
    const r2 = try percentDecode(a, "%E4%B8%AD.txt");
    defer a.free(r2);
    try std.testing.expectEqualStrings("\xe4\xb8\xad.txt", r2);
    // '+' 不当空格（路径语义）
    const r3 = try percentDecode(a, "a+b");
    defer a.free(r3);
    try std.testing.expectEqualStrings("a+b", r3);
}

test "percentDecode - invalid rejected" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecode(a, "%zz"));
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecode(a, "abc%2"));
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecode(a, "%"));
}

test "hasDotDotSegment" {
    // 合法：内嵌 '..' 但不是独立段
    try std.testing.expect(!hasDotDotSegment("my..file.txt"));
    try std.testing.expect(!hasDotDotSegment("v1..2.tar.gz"));
    try std.testing.expect(!hasDotDotSegment("a/b/c.txt"));
    // 非法：独立 '..' 段
    try std.testing.expect(hasDotDotSegment("../etc/passwd"));
    try std.testing.expect(hasDotDotSegment("a/../b"));
    try std.testing.expect(hasDotDotSegment("a/.."));
    // 反斜杠分隔（Windows）
    try std.testing.expect(hasDotDotSegment("a\\..\\b"));
}

test "parseHttpDate + ifModifiedSinceMatch" {
    // 1994-11-06 08:49:37 GMT 的 Unix 秒 = 784111777
    try std.testing.expectEqual(@as(?i64, 784111777), parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    // 前后多余空白仍可解析
    try std.testing.expectEqual(@as(?i64, 784111777), parseHttpDate("  Sun, 06 Nov 1994 08:49:37 GMT  "));
    // 非法格式 → null
    try std.testing.expectEqual(@as(?i64, null), parseHttpDate("not a date"));
    try std.testing.expectEqual(@as(?i64, null), parseHttpDate("Sun, 06 Foo 1994 08:49:37 GMT"));

    // 语义比较：mtime = 1000秒，IMS = 2000秒（更晚）→ 未修改 → match。
    const mtime_ns: i128 = 1000 * 1_000_000_000;
    // 1970-01-01 00:33:20 GMT = 2000秒
    try std.testing.expect(ifModifiedSinceMatch("Thu, 01 Jan 1970 00:33:20 GMT", mtime_ns, null));
    // IMS = 500秒（更早）→ 已修改 → 不 304。
    // 1970-01-01 00:08:20 GMT = 500秒
    try std.testing.expect(!ifModifiedSinceMatch("Thu, 01 Jan 1970 00:08:20 GMT", mtime_ns, null));
}
