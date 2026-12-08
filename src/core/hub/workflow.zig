//! Shared workflow spelling contract. Membership grants no execution authority.
const std = @import("std");
const hubnames = @import("../names.zig");
pub const Name = enum {
    supervisor_submit,
    supervisor_status,
    supervisor_results,
    supervisor_list,
    supervisor_cancel,
    supervisor_resume,
    supervisor_config,
    supervisor_resolve,
    supervisor_configure,
    context_read,
    model_limits,
    audit_calls,
    subagent_spawn,
    subagent_batch,
    subagent_status,
    subagent_results,
    subagent_send,
    subagent_cancel,
    subagent_wait,
    subagent_stats,
};

pub fn fromRemote(name: []const u8) ?Name {
    return std.meta.stringToEnum(Name, name);
}

pub fn remoteName(name: Name) []const u8 {
    return @tagName(name);
}

pub fn publicName(comptime name: Name) []const u8 {
    return "hub_" ++ @tagName(name);
}

pub fn genericName(comptime name: Name) []const u8 {
    return "mcp__hub__" ++ @tagName(name);
}

/// Resolves exact public/generic aliases only; bare wire names use fromRemote.
/// The prefixes are the hub's names (`names.zig`).
pub fn resolve(name: []const u8) ?Name {
    const public = hubnames.real("hub_");
    if (std.mem.startsWith(u8, name, public)) return fromRemote(name[public.len..]);
    const generic = hubnames.real("mcp__hub__");
    if (std.mem.startsWith(u8, name, generic)) return fromRemote(name[generic.len..]);
    return null;
}
