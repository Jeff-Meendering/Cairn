//! Minimal parallel-for helper built on `std.Io.Group`.
//!
//! Every worker owns two arenas so hot paths never contend on a shared
//! allocator:
//!   * `keep`    – lives until the pool is destroyed (results handed to the build)
//!   * `scratch` – reset after every task (parser/renderer temporaries)
const std = @import("std");

pub const Worker = struct {
    keep: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,
    index: usize,
};

pub const Pool = struct {
    workers: []Worker,
    backing: std.mem.Allocator,

    /// `thread_count == 0` selects one worker per CPU (capped).
    pub fn init(backing: std.mem.Allocator, thread_count: usize) !Pool {
        const count = if (thread_count > 0) thread_count else defaultThreadCount();
        const workers = try backing.alloc(Worker, count);
        for (workers, 0..) |*w, i| {
            w.* = .{
                .keep = std.heap.ArenaAllocator.init(backing),
                .scratch = std.heap.ArenaAllocator.init(backing),
                .index = i,
            };
        }
        return .{ .workers = workers, .backing = backing };
    }

    pub fn deinit(self: *Pool) void {
        for (self.workers) |*w| {
            w.keep.deinit();
            w.scratch.deinit();
        }
        self.backing.free(self.workers);
        self.* = undefined;
    }

    pub fn defaultThreadCount() usize {
        const cpus = std.Thread.getCpuCount() catch 1;
        return @max(1, @min(cpus, 32));
    }

    /// Run `task(ctx, index, worker)` for every index in `0..count`, spreading
    /// the work across the pool. Blocks until every task has finished.
    /// Tasks must record their own failures in `ctx`; they cannot return errors.
    pub fn run(
        self: *Pool,
        io: std.Io,
        count: usize,
        ctx: anytype,
        comptime task: fn (@TypeOf(ctx), usize, *Worker) void,
    ) void {
        self.runLimited(io, count, self.workers.len, ctx, task);
    }

    /// Like `run`, with at most `max_workers` tasks in flight (for memory-hungry work).
    pub fn runLimited(
        self: *Pool,
        io: std.Io,
        count: usize,
        max_workers: usize,
        ctx: anytype,
        comptime task: fn (@TypeOf(ctx), usize, *Worker) void,
    ) void {
        if (count == 0) return;
        const Ctx = @TypeOf(ctx);

        const Shared = struct {
            next: std.atomic.Value(usize) = .init(0),
            count: usize,
            ctx: Ctx,

            fn loop(shared: *@This(), worker: *Worker) void {
                // Small batches keep the atomic counter out of the hot path
                // without starving workers near the end of the queue.
                const batch: usize = if (shared.count >= 4096) 8 else 1;
                while (true) {
                    const start = shared.next.fetchAdd(batch, .monotonic);
                    if (start >= shared.count) break;
                    const end = @min(start + batch, shared.count);
                    for (start..end) |i| {
                        task(shared.ctx, i, worker);
                        _ = worker.scratch.reset(.retain_capacity);
                    }
                }
            }
        };

        var shared = Shared{ .count = count, .ctx = ctx };
        const helpers = @min(@min(self.workers.len, @max(max_workers, 1)), count) - 1;

        var group: std.Io.Group = .init;
        var spawned: usize = 0;
        while (spawned < helpers) : (spawned += 1) {
            group.concurrent(io, Shared.loop, .{ &shared, &self.workers[spawned + 1] }) catch break;
        }
        Shared.loop(&shared, &self.workers[0]);
        group.await(io) catch {};
    }
};

test "pool runs every index exactly once" {
    var pool = try Pool.init(std.testing.allocator, 4);
    defer pool.deinit();

    const Ctx = struct { hits: []std.atomic.Value(u32) };
    var hits: [1000]std.atomic.Value(u32) = undefined;
    for (&hits) |*h| h.* = .init(0);
    const ctx = Ctx{ .hits = &hits };

    pool.run(std.testing.io, hits.len, &ctx, struct {
        fn task(c: *const Ctx, i: usize, worker: *Worker) void {
            _ = worker.scratch.allocator().alloc(u8, 64) catch {};
            _ = c.hits[i].fetchAdd(1, .monotonic);
        }
    }.task);

    for (&hits) |*h| try std.testing.expectEqual(@as(u32, 1), h.load(.monotonic));
}
