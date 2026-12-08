//! Allocators whose blocks never grow in place.
//!
//! std's containers (`std.ArrayList`, `std.Io.Writer.Allocating`) and
//! `std.heap.ArenaAllocator` ask their backing allocator to grow a block in
//! place when they need more room. Whether that succeeds depends on the heap
//! layout, so the same code can perform a different number of allocations on
//! two otherwise identical runs. An allocation-failure sweep
//! (`std.testing.checkAllAllocationFailures`) then reaches a different number
//! of failure points per run and reports `error.NondeterministicMemoryUsage`:
//! the callback succeeded without reaching its nominated failed allocation.
//!
//! `NoGrow` forwards allocation and free but declines every optional in-place
//! growth, and `Arena` is an arena that asks for a fresh node instead of
//! growing one. With them the allocation sequence is a function of the input
//! alone.
//!
//! Two ways to use `NoGrow`:
//!
//! - A wrapper on the stack, for a body whose blocks are used again only
//!   while the wrapper is alive. The blocks belong to the child allocator all
//!   the same, so the caller frees them with it.
//! - A wrapper on the heap, for a body that keeps the allocator it was given.
//!   An arena keeps the allocator it was built on, so a wrapper on the stack
//!   would dangle by the time the arena is freed. The owner frees the
//!   wrapper when the arena is done.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Forwards alloc/free, declines in-place growth.
pub const NoGrow = struct {
    child: Allocator,

    pub fn init(child: Allocator) NoGrow {
        return .{ .child = child };
    }

    /// The wrapped allocator. The `NoGrow` must outlive every use of it, and
    /// every block it hands out is freed through `child`.
    pub fn allocator(self: *NoGrow) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *NoGrow = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *NoGrow = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// An arena whose blocks never grow in place.
///
/// `std.heap.ArenaAllocator` grows its current node in place when a block
/// does not fit, and whether that succeeds depends on the heap layout. This
/// arena asks the backing allocator for a fresh node instead, so the number of
/// allocations a parse performs is a function of the parsed bytes alone.
///
/// The arena owns the `NoGrow` it is built on, so it can be moved and stored
/// like any other value; free it with `deinit`.
pub const Arena = struct {
    wrapper: *NoGrow,
    arena: std.heap.ArenaAllocator,

    pub fn init(parent: Allocator) Allocator.Error!Arena {
        const wrapper = try parent.create(NoGrow);
        errdefer parent.destroy(wrapper);
        wrapper.* = NoGrow.init(parent);
        return .{ .wrapper = wrapper, .arena = std.heap.ArenaAllocator.init(wrapper.allocator()) };
    }

    pub fn allocator(self: *Arena) Allocator {
        return self.arena.allocator();
    }

    pub fn deinit(self: *Arena) void {
        self.arena.deinit();
        self.wrapper.child.destroy(self.wrapper);
    }
};
