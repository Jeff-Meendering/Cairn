//! Parallel-for worker pool with per-worker `keep` (pool lifetime) and `scratch` (per-task) arenas.
const std = @import("std");

const batch_threshold = 4096;
const batch_size = 8;
const scratch_retain_limit = 256 * 1024;

pub const Worker = struct {
    keep: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,
    index: usize,
};

pub const Pool = struct {
    workers: []Worker,
    backing: std.mem.Allocator,

    /// `backing` must be thread-safe; `thread_count == 0` uses one worker per CPU (max 32).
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

    fn defaultThreadCount() usize {
        const cpus = std.Thread.getCpuCount() catch 1;
        return @max(1, @min(cpus, 32));
    }

    pub fn run(
        self: *Pool,
        io: std.Io,
        count: usize,
        ctx: anytype,
        comptime task: fn (@TypeOf(ctx), usize, *Worker) void,
    ) void {
        self.runLimited(io, count, self.workers.len, ctx, task);
    }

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
                const batch: usize = if (shared.count >= batch_threshold) batch_size else 1;
                while (true) {
                    const start = shared.next.fetchAdd(batch, .monotonic);
                    if (start >= shared.count) break;
                    const end = @min(start + batch, shared.count);
                    for (start..end) |i| {
                        task(shared.ctx, i, worker);
                        _ = worker.scratch.reset(.{ .retain_with_limit = scratch_retain_limit });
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
        group.await(io) catch group.cancel(io);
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
