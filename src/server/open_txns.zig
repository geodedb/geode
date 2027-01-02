// CANARY: REQ=REQ-AUDIT-M-4-OPEN-TXN; FEATURE="StatementAuthorization"; ASPECT=OpenTransactions; STATUS=TESTED; TEST=tests/test_audit_access_running.zig; OWNER=security; UPDATED=2026-12-23
//! M-4: the transactions sessions hold open between requests, and their end
//! when the account behind them goes or is disabled.
//!
//! A session learns that its account is gone from its next request. One that
//! sends none kept its transaction, and with it the graph it had changed: no
//! `DROP GRAPH` of it, for as long as the client stayed connected.
//!
//! DROP USER cannot end them itself: it holds `auth_ddl_lock`, and a rollback
//! waits for a graph's write lock. A thread does, within `tick_ms`: it looks at
//! the change counter of the accounts and, only when that moved, asks the
//! listed sessions as their next request would (`ServerState.sessionAuth`).
//!
//! It also undoes the transactions that ended with 40001 because their graph
//! was busy (`ServerState.abandonTransaction`), so that they do not hold it and
//! what they wrote until the client sends something.
//!
//! Lock order: a session's `gate`, then graph locks (as its requests take
//! them), and `mutex` last. The thread takes a gate under `mutex` with
//! `tryLock` only; a session it finds busy asks for itself.

const std = @import("std");
const logging = @import("logging");
const ServerState = @import("server_state.zig").ServerState;
const user_mgmt = @import("../security/user_management.zig");
const graph_store = @import("../graph_store.zig");

const log = logging.scoped("open_txns");
const Attr = logging.Attr;
const tick_ms = 250;
/// While a graph a pass wanted was busy: the lock stays kept for the rollback
/// from one try to the next (`graph_storage_adapter.ManagedGraph.undo_until_ns`).
const busy_tick_ms = 5;
/// How long a pass waits for one graph. One that is busy for longer is left for
/// the next pass, and holds up neither the other sessions nor `stop`.
pub const graph_wait_ns = 20 * std.time.ns_per_ms;

pub const Entry = struct {
    node: std.DoublyLinkedList.Node = .{},
    listed: bool = false,
    /// `txn_undo_owed` of the session: every pass takes it up.
    owed: bool = false,
    /// `authInvalidationEpoch` the session was last asked for.
    asked: u64 = 0,
    /// The pass that last looked at it.
    pass: u64 = 0,
};

var mutex: std.Io.Mutex = .init;
var sessions: std.DoublyLinkedList = .{};
var thread: ?std.Thread = null;
var stopping: std.atomic.Value(bool) = .init(false);

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// List `state`, or take it off the list, as its transaction is open or not.
/// Called with its `gate` held.
pub fn note(state: *ServerState) void {
    const entry = &state.open_txn;
    if (state.in_txn == entry.listed and state.txn_undo_owed == entry.owed) return;
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    entry.owed = state.txn_undo_owed;
    if (state.in_txn == entry.listed) return;
    entry.listed = state.in_txn;
    if (entry.listed) {
        entry.asked = state.authenticated_auth_validation_epoch;
        sessions.append(&entry.node);
    } else {
        sessions.remove(&entry.node);
    }
}

/// `state` is about to be freed or moved.
pub fn forget(state: *ServerState) void {
    const entry = &state.open_txn;
    state.gate.lockUncancelable(io());
    defer state.gate.unlock(io());
    if (!entry.listed) return;
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    sessions.remove(&entry.node);
    entry.listed = false;
    entry.owed = false;
}

/// An idle session `pass` has not looked at, to ask, its gate held.
fn next(epoch: u64, pass: u64) ?*ServerState {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    var it = sessions.first;
    while (it) |node| : (it = node.next) {
        const entry: *Entry = @fieldParentPtr("node", node);
        if ((entry.asked == epoch and !entry.owed) or entry.pass == pass) continue;
        const state: *ServerState = @alignCast(@fieldParentPtr("open_txn", entry));
        if (!state.gate.tryLock()) continue;
        entry.asked = epoch;
        entry.pass = pass;
        return state;
    }
    return null;
}

/// The next pass asks `state` again. Called with its gate held.
fn askLater(state: *ServerState, epoch: u64) void {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    state.open_txn.asked = epoch -% 1;
}

/// Set by the one thread that runs `endOrphans`.
var passes: u64 = 0;
/// The last pass left a rollback undone because its graph was busy.
var graph_busy: bool = false;

/// One pass. Returns how many transactions it rolled back.
pub fn endOrphans(gpa: std.mem.Allocator) usize {
    const epoch = user_mgmt.authInvalidationEpoch();
    var ended: usize = 0;
    passes += 1;
    graph_busy = false;
    while (!stopping.load(.acquire)) {
        const state = next(epoch, passes) orelse break;
        defer state.gate.unlock(io());
        if (state.txn_undo_owed) {
            if (!state.undoAbandoned(graph_store.monoNanosNowPub() + graph_wait_ns)) {
                graph_busy = true;
                continue;
            }
            log.info("undid the changes of a transaction whose graph was busy when it ended", &.{Attr.string("user", state.authenticated_user orelse "")});
            note(state);
            ended += 1;
            continue;
        }
        var checked = state.authenticated_auth_validation_epoch;
        const auth = state.sessionAuth(gpa, &checked) catch |err| {
            askLater(state, epoch);
            log.warn("cannot check the account behind an open transaction", &.{Attr.string("error", @errorName(err))});
            continue;
        };
        if (auth != .invalidated) continue;
        const graph = state.txnLockGraph(state.sessionGraph());
        // Freed with the transaction.
        var name_buf: [256]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}", .{graph}) catch "";
        const deadline = graph_store.monoNanosNowPub() + graph_wait_ns;
        if (!state.rollBackTransactionBefore(graph, deadline)) {
            askLater(state, epoch);
            graph_busy = true;
            continue;
        }
        log.info("rolled back the open transaction of a session whose user lost access", &.{
            Attr.string("user", state.authenticated_user orelse ""),
            Attr.string("graph", name),
        });
        // Until the client ends it: what it sends next is not to run on its own.
        state.txn_aborted = true;
        note(state);
        ended += 1;
    }
    return ended;
}

fn main() void {
    while (!stopping.load(.acquire)) {
        io().sleep(.fromMilliseconds(if (graph_busy) busy_tick_ms else tick_ms), .awake) catch {}; // error-policy: A — an early wake only asks again sooner.
        _ = endOrphans(std.heap.smp_allocator);
    }
}

pub fn start() std.Thread.SpawnError!void {
    if (thread != null) return;
    stopping.store(false, .release);
    thread = try std.Thread.spawn(.{}, main, .{});
}

/// Before the store or the sessions go.
pub fn stop() void {
    const t = thread orelse return;
    stopping.store(true, .release);
    t.join();
    thread = null;
}
