//! 托管式 HashMap 兼容层 — 跨 Zig std 快照维持旧 API。
//!
//! Zig 0.18-dev.1936 移除了 `std.StringHashMap` / `std.AutoHashMap` 的
//! `init(allocator)`，并把 allocator 参数下沉到 `put`/`deinit`/扩容方法；
//! 而 `*HashMapUnmanaged` 在旧/新快照里接口稳定（项目里 rate_limiter、
//! multipart 已在用）。本模块在其上补回「构造时绑定 allocator」的旧接口，
//! 让 session / orm 不需要为单一快照分叉两套代码。
//!
//! 只封装实际用到的操作，避免把未验证的 std 内部细节引入兼容层。

const std = @import("std");

pub fn Managed(comptime K: type, comptime V: type, comptime Unmanaged: type) type {
    return struct {
        allocator: std.mem.Allocator = undefined,
        map: Unmanaged = .empty,

        const Self = @This();

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.map.deinit(self.allocator);
        }

        pub fn count(self: *const Self) usize {
            return self.map.count();
        }

        pub fn get(self: *const Self, key: anytype) ?V {
            return self.map.get(key);
        }

        pub fn getPtr(self: *const Self, key: anytype) ?*V {
            return self.map.getPtr(key);
        }

        pub fn contains(self: *const Self, key: anytype) bool {
            return self.map.contains(key);
        }

        pub fn put(self: *Self, key: K, value: V) !void {
            try self.map.put(self.allocator, key, value);
        }

        pub fn getOrPut(self: *Self, key: K) !Unmanaged.GetOrPutResult {
            return try self.map.getOrPut(self.allocator, key);
        }

        pub fn putAssumeCapacity(self: *Self, key: K, value: V) void {
            self.map.putAssumeCapacity(key, value);
        }

        pub fn remove(self: *Self, key: anytype) bool {
            return self.map.remove(key);
        }

        pub fn fetchRemove(self: *Self, key: anytype) ?Unmanaged.KV {
            return self.map.fetchRemove(key);
        }

        pub fn iterator(self: *const Self) Unmanaged.Iterator {
            return self.map.iterator();
        }

        pub fn keyIterator(self: *const Self) Unmanaged.KeyIterator {
            return self.map.keyIterator();
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.map.clearRetainingCapacity();
        }

        pub fn ensureTotalCapacity(self: *Self, new_size: Unmanaged.Size) !void {
            try self.map.ensureTotalCapacity(self.allocator, new_size);
        }

        pub fn ensureUnusedCapacity(self: *Self, additional_size: Unmanaged.Size) !void {
            try self.map.ensureUnusedCapacity(self.allocator, additional_size);
        }
    };
}

pub fn ManagedStringHashMap(comptime V: type) type {
    return Managed([]const u8, V, std.StringHashMapUnmanaged(V));
}

pub fn ManagedAutoHashMap(comptime K: type, comptime V: type) type {
    return Managed(K, V, std.AutoHashMapUnmanaged(K, V));
}
