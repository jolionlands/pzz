//! Test helper for P3: what a call does when it asks for a lock from a canceled task.
//!
//! `std.Io.Mutex.lock` gives `error.Canceled` to a canceled task that would have to wait. A call
//! that discards the error goes on without the lock: it runs its critical section next to the
//! holder's, and on its way out it releases a lock it never held. The helper holds the lock,
//! runs the call in a task, cancels the task, and says whether the call came back while the lock
//! was still held.
const std = @import("std");
const iog = @import("iog");

/// How long the lock is held after the task was started and its cancellation requested. A call
/// that does not wait comes back within microseconds. A call that waits is still waiting after
/// any time, so a slow machine can make a wrong call look right, never a right call look wrong.
const hold_ms = 100;

/// True when `call(args)`, run in a task that is canceled while this function holds `mu`,
/// returned before the lock was released. `call` returns nothing: wrap a call that returns
/// something, and record in the wrapper what it did.
pub fn returnsWhileHeld(mu: *std.Io.Mutex, comptime call: anytype, args: anytype) !bool {
    const io = iog.get();
    const Run = struct {
        args: @TypeOf(args),
        returned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        future: std.Io.Future(void) = undefined,

        fn task(self: *@This()) void {
            @call(.auto, call, self.args);
            self.returned.store(true, .release);
        }

        /// `Future.cancel` returns when the task has. It is called from a thread of its own, so
        /// that the test thread goes on holding the lock meanwhile.
        fn cancel(self: *@This()) void {
            self.future.cancel(iog.get());
        }
    };
    var run: Run = .{ .args = args };
    mu.lockUncancelable(io);
    run.future = std.Io.concurrent(io, Run.task, .{&run}) catch |err| {
        mu.unlock(io);
        return err;
    };
    const canceller = std.Thread.spawn(.{}, Run.cancel, .{&run}) catch |err| {
        // Let the task take the lock and end, then join it.
        mu.unlock(io);
        run.future.cancel(io);
        return err;
    };
    var waited: usize = 0;
    while (waited < hold_ms and !run.returned.load(.acquire)) : (waited += 1) {
        // The test thread itself is not canceled; if it ever is, stop waiting and clean up.
        iog.sleepNs(std.time.ns_per_ms) catch break;
    }
    const early = run.returned.load(.acquire);
    // A call that went on without the lock released it on its way out. Take it back if so: this
    // thread then releases it exactly once either way.
    _ = mu.tryLock();
    mu.unlock(io);
    canceller.join();
    return early;
}
