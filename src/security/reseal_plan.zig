// CANARY: REQ=REQ-AUDIT-SECWC-RESEAL-UNCONFIRMED; FEATURE="AuthDDLPersistence"; ASPECT=ResealFailsClosed; STATUS=TESTED; TEST=tests/test_audit_reseal_unconfirmed.zig; OWNER=security; UPDATED=2026-12-24
//! What a recovery reseal puts into force. A record that comes back (a user
//! dropped on 0.8.23, whose deleted flag was in a lost page tail) has a valid
//! HMAC of its own, so a reseal of the records "as they are" let that user log
//! in again. Here every record the old seal does not confirm is named and
//! stays out of force until the operator confirms it by name: a user comes
//! back disabled, a grant not in force, and a policy, which can allow or deny,
//! must be decided first, as must a role record that is not as it was signed:
//! users have the right of the built-in role it names.
const std = @import("std");
const geode = @import("geode");
const agm = @import("auth_graph_manager.zig");
const AuthGraphManager = agm.AuthGraphManager;

pub const Kind = enum {
    user,
    grant,
    @"fle-role",
    policy,
    /// A record that names a built-in role and is not as it was signed.
    role,
    /// Other role records, permission and MFA records: they give no right of
    /// their own.
    other,
};

const Reason = enum {
    never_signed,
    not_as_signed,
    surplus,
    cannot_tell,
    no_key,

    fn text(self: Reason) []const u8 {
        return switch (self) {
            .never_signed => "never signed",
            .not_as_signed => "not as it was signed, or signed with another key",
            .surplus => "not in the old seal: added after it, or deleted before it and back",
            .cannot_tell => "the old seal cannot tell whether it belongs",
            .no_key => "cannot be checked without the key",
        };
    }
};

pub const Item = struct {
    kind: Kind,
    id: u64,
    node_id: u64,
    /// What `--confirm` takes, `user:alice`.
    entry: []const u8,
    reason: Reason,
    /// Without a kind and not as signed: --accept-legacy-policy or
    /// --drop-legacy-policy decide it (SONNY-2791).
    legacy: bool = false,
    decision: enum { none, confirmed, dropped } = .none,
};

/// A chain of more records is not searched for the one that is too many.
const max_searched = 20_000;

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    mgr: *AuthGraphManager,
    items: []Item = &.{},
    records: usize = 0,
    /// The old seal tells which records it held.
    seal_known: bool = false,
    /// The whole chain verifies with a key of zeros, which confirms nothing.
    zero_key: bool = false,

    /// Changes nothing. `key` null: it is lost. In place, for the arena.
    pub fn init(self: *Plan, allocator: std.mem.Allocator, mgr: *AuthGraphManager, key: ?*const [32]u8) !void {
        self.* = .{ .arena = .init(allocator), .mgr = mgr };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const hold = try mgr.holdRecordsForRead();
        defer hold.release();

        const no_key = [_]u8{0} ** 32;
        const seen = try mgr.allRecords(a, key orelse &no_key);
        self.records = seen.len;
        // error-policy: A — any error means that this is not that case.
        if (key != null) self.zero_key = if (mgr.verifyChain(&no_key)) |_| seen.len > 0 else |_| false;
        var surplus: ?u64 = null;
        if (key) |k| if (try mgr.storage.loadChainRoot()) |root| {
            const old = Seal{ .mgr = mgr, .key = k, .hash = root.chain_hash[0..root.chain_hash_len], .count = root.record_count };
            switch (try old.search(a, seen)) {
                .unknown => {},
                .all => self.seal_known = true,
                .without => |node| {
                    self.seal_known = true;
                    surplus = node;
                },
            }
        };

        var items: std.ArrayList(Item) = .empty;
        for (seen) |r| {
            const reason: Reason = if (key == null)
                .no_key
            else if (!r.verifies)
                (if (r.stored == null) .never_signed else .not_as_signed)
            else if (surplus == r.node_id)
                .surplus
            else if (!self.seal_known)
                .cannot_tell
            else
                continue;
            try items.append(a, try self.item(r, reason));
        }
        self.items = items.items;
        std.mem.sort(Item, self.items, {}, before);
    }

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
    }

    fn before(_: void, a: Item, b: Item) bool {
        if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        return std.mem.lessThan(u8, a.entry, b.entry);
    }

    fn item(self: *Plan, r: AuthGraphManager.SeenRecord, reason: Reason) !Item {
        const a = self.arena.allocator();
        const s = &self.mgr.storage;
        var out = Item{ .kind = .other, .id = r.id, .node_id = r.node_id, .entry = "", .reason = reason };
        if (std.mem.eql(u8, r.kind, "user")) {
            const u = s.getUser(r.id) orelse return error.UserNotFound;
            out.kind = .user;
            out.entry = try std.fmt.allocPrint(a, "user:{s}", .{u.getUsername()});
        } else if (std.mem.eql(u8, r.kind, "policy")) {
            const p = s.getPolicy(r.id) orelse return error.PolicyNotFound;
            out.kind = .policy;
            out.entry = try std.fmt.allocPrint(a, "policy:{s}", .{p.getName()});
            out.legacy = p.kind == .legacy and !r.verifies;
        } else if (std.mem.eql(u8, r.kind, "graph grant")) {
            out.kind = .grant;
            const action = switch (try self.int(r.node_id, "action")) {
                0 => "READ",
                1 => "WRITE",
                2 => "SCHEMA",
                else => "unknown",
            };
            out.entry = try std.fmt.allocPrint(a, "grant:{s}:{s}:{s}", .{ action, try self.string(r.node_id, "graph_name"), try self.owner(r.node_id) });
        } else if (std.mem.eql(u8, r.kind, "FLE role grant")) {
            out.kind = .@"fle-role";
            out.entry = try std.fmt.allocPrint(a, "fle-role:{s}:{s}", .{ try self.string(r.node_id, "role"), try self.owner(r.node_id) });
        } else if (std.mem.eql(u8, r.kind, "role")) {
            const role = s.getRole(r.id) orelse return error.RoleNotFound;
            const altered = reason == .never_signed or reason == .not_as_signed;
            if (altered and geode.user_management.Role.fromString(role.getName()) != null) out.kind = .role;
            out.entry = try std.fmt.allocPrint(a, "role:{s}", .{role.getName()});
        } else out.entry = try std.fmt.allocPrint(a, "{s} {d}", .{ r.kind, r.id });
        return out;
    }

    fn int(self: *Plan, node_id: u64, name: []const u8) !i64 {
        const v = (try self.mgr.storage.store.getNodePropertyOrError(node_id, name)) orelse return -1;
        return if (v == .Int) v.Int else -1;
    }

    fn string(self: *Plan, node_id: u64, name: []const u8) ![]const u8 {
        const v = (try self.mgr.storage.store.getNodePropertyOrError(node_id, name)) orelse return "";
        return if (v == .String) self.arena.allocator().dupe(u8, v.String) else "";
    }

    fn owner(self: *Plan, node_id: u64) ![]const u8 {
        const id = try self.int(node_id, "user_id");
        const u = if (id < 0) null else self.mgr.storage.getUser(@intCast(id));
        if (u) |*user| return self.arena.allocator().dupe(u8, user.getUsername());
        return std.fmt.allocPrint(self.arena.allocator(), "#{d}", .{id});
    }

    /// Every record listed as `entry`; false when there is none.
    pub fn confirm(self: *Plan, entry: []const u8) bool {
        return self.decide(entry, .confirmed);
    }

    /// Only what must be decided: a policy or a role record.
    pub fn drop(self: *Plan, entry: []const u8) bool {
        return self.decide(entry, .dropped);
    }

    fn decide(self: *Plan, entry: []const u8, decision: @FieldType(Item, "decision")) bool {
        var found = false;
        for (self.items) |*i| if (std.mem.eql(u8, i.entry, entry)) {
            if (decision == .dropped and i.kind != .policy and i.kind != .role) continue;
            // Named both ways it is not decided.
            i.decision = if (i.decision == .none or i.decision == decision) decision else return false;
            found = true;
        };
        return found;
    }

    pub fn confirmAll(self: *Plan) void {
        for (self.items) |*i| if (i.decision == .none) {
            i.decision = .confirmed;
        };
    }

    /// The admin `name`, who proves it with `password`, stays in force.
    /// Not one whose record is not as it was signed: whoever wrote it knows
    /// the password too.
    pub fn confirmAdmin(self: *Plan, allocator: std.mem.Allocator, name: []const u8, password: []const u8) !void {
        const u = self.mgr.storage.getUserByUsername(name) orelse return error.NotAnAdmin;
        if (!u.is_active or !self.isAdmin(u)) return error.NotAnAdmin;
        for (self.items) |i| if (i.kind == .user and i.id == u.id and (i.reason == .never_signed or i.reason == .not_as_signed)) return error.RecordNotAsSigned;
        if (!try geode.user_management.verifyPasswordWith(allocator, password, u.getPasswordHash())) return error.WrongPassword;
        for (self.items) |*i| if (i.kind == .user and i.id == u.id) {
            i.decision = .confirmed;
        };
    }

    fn isAdmin(self: *Plan, u: anytype) bool {
        return geode.security.role_resolver.resolveRoleFromGraph(self.mgr.storage.store, u) == .Admin;
    }

    fn comesBack(self: *const Plan, user_id: u64) bool {
        for (self.items) |i| if (i.kind == .user and i.id == user_id) return i.decision == .confirmed;
        return true;
    }

    /// Can an admin log in after the reseal?
    pub fn leavesAnAdmin(self: *Plan) bool {
        var it = self.mgr.storage.userIterator();
        while (it.next()) |u| if (u.is_active and self.comesBack(u.id) and self.isAdmin(u.*)) return true;
        return false;
    }

    /// A policy or a role record must be confirmed or dropped first.
    pub fn undecided(self: *const Plan) bool {
        for (self.items) |i| if ((i.kind == .policy or i.kind == .role) and !i.legacy and i.decision == .none) return true;
        return false;
    }

    /// Records that stay out of force.
    pub fn held(self: *const Plan) usize {
        var n: usize = 0;
        for (self.items) |i| n += @intFromBool(i.decision == .none and (i.kind == .user or i.kind == .grant or i.kind == .@"fle-role"));
        return n;
    }

    pub fn heldGrants(self: *const Plan) bool {
        for (self.items) |i| if (i.decision == .none and (i.kind == .grant or i.kind == .@"fle-role")) return true;
        return false;
    }

    /// Names come from the store: control characters are shown as '?'.
    pub fn write(self: *const Plan, w: *std.Io.Writer) !void {
        if (self.zero_key) try w.writeAll("Every record is signed with a key of 32 zero bytes. geode 0.5.0 to 0.8.27 did that to a store that was changed after a start with\n" ++
            "GEODE_AUTH_RESEAL_CHAIN=1. Anybody can sign with that key, so it confirms no record: check all of them. If they are right, keep them\n" ++
            "with --accept-unverified --confirm-all; with --admin or --confirm alone everybody else is disabled. Enroll TOTP secrets of that time again.\n");
        if (self.seal_known) {
            try w.print("the old seal confirms {d} of {d} records", .{ self.records - self.items.len, self.records });
            try w.writeAll(if (self.items.len == 0) "\n" else "; it does not confirm these:\n");
        } else try w.writeAll("the old seal confirms no record: it does not match the stored ones, and which were added, changed or lost cannot be told.\n" ++
            "Users, roles, grants and policies can be missing; how many is unknown. Not confirmed:\n");
        for (self.items) |i| {
            try w.writeAll("  ");
            for (i.entry) |c| try w.writeByte(if (std.ascii.isPrint(c)) c else '?');
            try w.print(" ({s}): {s}\n", .{ i.reason.text(), switch (i.decision) {
                .confirmed => "confirmed by the operator, in force",
                .dropped => "deleted by the operator",
                .none => switch (i.kind) {
                    .user => "comes back disabled",
                    .grant, .@"fle-role" => "comes back not in force",
                    .policy => if (i.legacy) "decide it with --accept-legacy-policy or --drop-legacy-policy" else "must be confirmed or dropped first",
                    .role => "users who have it get the right of this name; must be confirmed or dropped first",
                    .other => if (std.mem.startsWith(u8, i.entry, "role:")) "kept; check which users have it" else "kept, gives no right of its own",
                },
            } });
        }
        for (self.items) |i| if (i.kind == .user) {
            try w.writeAll("A user who was deleted earlier can be among them, with the old password and rights.\n");
            break;
        };
    }

    /// Takes what is not confirmed out of force and seals the chain: all of
    /// it or nothing.
    pub fn reseal(self: *Plan, key: *const [32]u8, decisions: AuthGraphManager.LegacyPolicyDecisions) !void {
        if (self.undecided()) return error.RecordNotDecided;
        const mgr = self.mgr;
        var change = try mgr.beginChange();
        defer change.close();
        for (self.items) |i| {
            if (i.decision == .dropped) try if (i.kind == .role) mgr.storage.removeRole(i.id) else mgr.storage.removePolicy(i.id);
            if (i.decision != .none) continue;
            switch (i.kind) {
                .user => try mgr.storage.updateUser(i.id, null, null, false, null, null),
                // Older than its user (`grantInForce`): a GRANT renews it.
                .grant, .@"fle-role" => try mgr.storage.store.setNodeProperty(i.node_id, "granted_at", .{ .Int = -1 }),
                .policy, .role, .other => {},
            }
        }
        try mgr.resealChain(key, decisions);
        try change.commit();
    }
};

const Seal = struct {
    mgr: *AuthGraphManager,
    key: *const [32]u8,
    hash: []const u8,
    count: u64,

    const Answer = union(enum) {
        unknown,
        /// It held every record that has an HMAC, as it was signed.
        all,
        /// The same, without the record on this node.
        without: u64,
    };

    /// The seal hashes the sorted HMACs and their number, so a set of stored
    /// HMACs that gives its hash is the set it held. `seen` is in that order.
    fn search(self: Seal, a: std.mem.Allocator, seen: []const AuthGraphManager.SeenRecord) !Answer {
        var list: std.ArrayList([32]u8) = .empty;
        for (seen) |r| if (r.stored) |h| try list.append(a, h);
        if (list.items.len == self.count and try self.matches(list.items)) return .all;
        list.clearRetainingCapacity();
        for (seen) |r| if (r.verifies) try list.append(a, r.stored.?);
        if (list.items.len == self.count and try self.matches(list.items)) return .all;
        if (list.items.len != self.count + 1 or list.items.len > max_searched) return .unknown;
        const rest = try a.alloc([32]u8, list.items.len - 1);
        @memcpy(rest, list.items[1..]);
        var n: usize = 0;
        for (seen) |left_out| {
            if (!left_out.verifies) continue;
            if (n > 0) rest[n - 1] = list.items[n - 1];
            if (try self.matches(rest)) return .{ .without = left_out.node_id };
            n += 1;
        }
        return .unknown;
    }

    fn matches(self: Seal, hmacs: []const [32]u8) !bool {
        const hash = try self.mgr.chainHash(self.key, hmacs);
        return std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), self.hash);
    }
};
