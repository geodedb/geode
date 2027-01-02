// Task 10 of the LSP permission-aware completion plan.
//
// Parses the `initializeOptions.geode.*` block that geode-ui (or any
// LSP client) ships with the JSON-RPC `initialize` request. The shape
// it accepts is:
//
//     {
//       "geode": {
//         "authToken": "<JWT or PAT-style bearer>",
//         "graph":     "<active graph name, optional>",
//         "tenant":    "<tenant id, optional>"
//       }
//     }
//
// `verify()` (server-side JWT validation) lands in Task 11. This file
// only owns the parse + ownership-transfer step: every returned slice
// is a fresh allocator dupe and `deinit` releases all of them.
//
// `Role` defaults to `.ReadOnly` so a not-yet-verified AuthState can
// never be mistaken for an admin session. Task 11 overwrites this once
// the token has been validated.

const std = @import("std");

// Module-diamond escape hatch (matches Task 5 / 6 / 9 wiring): we reach
// user_management.zig through the `geode` named module rather than a
// relative import. A relative path tripped Zig 0.16's
//   "import of file outside module path"
// error because this file is consumed by `src/cli/lsp/auth_test.zig`
// which is registered as a standalone root module in build.zig — the
// security/ tree is outside that module's source root. The build.zig
// wiring for `auth_mod` / `auth_test_mod` adds the named `geode`
// import so this resolves at compile time.
const geode = @import("geode");
const user_management = geode.user_management;

/// Verifier vtable: the LSP server passes one of these into
/// `AuthState.verify`. The opaque-pointer + function-pointer pair lets
/// the LSP code stay decoupled from the concrete `AuthProvider` type
/// in `security/authn.zig` — useful for tests (in-process stubs, no
/// need to spin up an entire AuthProvider) and for keeping the LSP
/// build graph independent of every authn dependency.  Production
/// callers use `verifierFromAuthProvider` (below) to wrap a real
/// `*AuthProvider`; tests in this file install a fake.
///
/// `verifyFn` returns an `Outcome.ok` on success, populating the username
/// and an optional role string (which the caller maps through
/// `user_management.Role.fromString`). It returns `Outcome.invalid` when
/// the token was checked and is not valid, and `Outcome.err` when the
/// check could not run (out of memory, ...): SONNY-6600, every error was
/// `.invalid`, so a server-side fault told the client its token was bad.
pub const Verifier = struct {
    ctx: *anyopaque,
    verifyFn: *const fn (ctx: *anyopaque, token: []const u8) Outcome,
    /// SONNY-6589 (3): checks `initializationOptions.geode.username` /
    /// `.password`, the credentials a QUIC HELLO carries. Null: a verifier
    /// that takes no password (every such `initialize` is refused).
    verifyCredentialsFn: ?*const fn (ctx: *anyopaque, username: []const u8, password: []const u8, totp: ?[]const u8, recovery: ?[]const u8) Outcome = null,

    pub const Outcome = union(enum) {
        ok: struct {
            username: []const u8,
            role: ?[]const u8 = null,
            // When set, `username`/`role` are owned allocations the consumer
            // (AuthState.verify) frees with this allocator after copying them.
            // Stub verifiers leave it null (borrowed literals).
            free_with: ?std.mem.Allocator = null,
        },
        invalid,
        /// The check could not run (SONNY-6600): not a verdict on the token.
        err: anyerror,
    };
};

const log = std.log.scoped(.lsp_auth);

pub const AuthError = error{
    MissingToken,
    InvalidToken,
    ExpiredToken,
    BadFormat,
    OutOfMemory,
    /// SONNY-6600: the token could not be checked (a server-side error).
    AuthUnavailable,
};

pub const AuthState = struct {
    token: []const u8,
    user: []const u8 = "",
    role: user_management.Role = .ReadOnly,
    graph: ?[]const u8 = null,
    tenant_id: ?[]const u8 = null,
    verified: bool = false,
    /// SONNY-6589 (3): `initializationOptions.geode.username` / `.password`
    /// (owned; the password is zeroed when freed). The password is released
    /// as soon as `verify` has checked it.
    login_user: ?[]const u8 = null,
    totp_code: ?[]u8 = null,
    recovery_code: ?[]u8 = null,
    login_password: ?[]u8 = null,

    /// GAP-0818 follow-up: a derived, non-reversible session handle exposed
    /// to `LspContext.session_id`. It is the lowercase hex of a 64-bit
    /// Wyhash of the bearer token, NOT the raw token — so the session id we
    /// hand to feature providers (and any future logging/telemetry) never
    /// carries the secret. Owned inline; no heap, freed with the struct.
    /// Computed once via `deriveSessionHandle` after `token` is set.
    session_handle_buf: [16]u8 = [_]u8{0} ** 16,
    session_handle_len: usize = 0,

    /// Fill `session_handle_buf` with the hex of Wyhash(token). A no-op for
    /// an empty token (stdio default keeps `session_handle_len == 0`, which
    /// `sessionHandle` reports as null). Idempotent.
    pub fn deriveSessionHandle(self: *AuthState) void {
        if (self.token.len == 0) {
            self.session_handle_len = 0;
            return;
        }
        const h = std.hash.Wyhash.hash(0, self.token);
        // 16 lowercase hex chars for a u64 — exactly fills the buffer.
        _ = std.fmt.bufPrint(&self.session_handle_buf, "{x:0>16}", .{h}) catch unreachable;
        self.session_handle_len = 16;
    }

    /// The derived session handle slice, or null when none was derived
    /// (empty/stdio token). Borrows the inline buffer — valid for the
    /// lifetime of the AuthState.
    pub fn sessionHandle(self: *const AuthState) ?[]const u8 {
        if (self.session_handle_len == 0) return null;
        return self.session_handle_buf[0..self.session_handle_len];
    }

    /// Parse `params.geode.{authToken,graph,tenant}` out of an
    /// `initialize` request's `initializationOptions`. Every owned
    /// slice is freshly duped; release them all via `deinit`.
    ///
    /// SONNY-6589 (3): instead of `authToken`, `username` and `password`
    /// (both strings, the credentials of a QUIC HELLO); `verify` checks them
    /// through `Verifier.verifyCredentialsFn`. A token wins when both are
    /// given.
    ///
    /// Errors:
    ///   - `MissingToken` — no `geode` block, or neither `geode.authToken`
    ///     nor both `geode.username` and `geode.password`.
    ///   - `BadFormat`    — `params` / `geode` / `authToken` / `username` /
    ///     `password` wrong JSON kind.
    pub fn fromInitializeOptions(
        allocator: std.mem.Allocator,
        params: std.json.Value,
    ) AuthError!AuthState {
        if (params != .object) return AuthError.BadFormat;
        const geode_obj = params.object.get("geode") orelse return AuthError.MissingToken;
        if (geode_obj != .object) return AuthError.BadFormat;
        var s: AuthState = if (geode_obj.object.get("authToken")) |tok| blk: {
            if (tok != .string) return AuthError.BadFormat;
            break :blk .{ .token = try allocator.dupe(u8, tok.string) };
        } else blk: {
            const user = geode_obj.object.get("username") orelse return AuthError.MissingToken;
            const password = geode_obj.object.get("password") orelse return AuthError.MissingToken;
            if (user != .string or password != .string) return AuthError.BadFormat;
            const token = try allocator.dupe(u8, "");
            errdefer allocator.free(token);
            const login_user = try allocator.dupe(u8, user.string);
            errdefer allocator.free(login_user);
            break :blk .{ .token = token, .login_user = login_user, .login_password = try allocator.dupe(u8, password.string) };
        };
        errdefer allocator.free(s.token);
        errdefer if (s.login_user) |u| allocator.free(u);
        errdefer s.releasePassword(allocator);
        const totp = geode_obj.object.get("totpCode");
        const recovery = geode_obj.object.get("recoveryCode");
        if (totp != null and recovery != null) return AuthError.BadFormat;
        if (totp orelse recovery) |proof| {
            if (s.login_user == null or proof != .string or proof.string.len == 0 or proof.string.len > 128) return AuthError.BadFormat;
            const owned = try allocator.dupe(u8, proof.string);
            if (totp != null) s.totp_code = owned else s.recovery_code = owned;
        }

        if (geode_obj.object.get("graph")) |g| {
            if (g == .string) s.graph = try allocator.dupe(u8, g.string);
        }
        errdefer if (s.graph) |g| allocator.free(g);

        if (geode_obj.object.get("tenant")) |t| {
            if (t == .string) s.tenant_id = try allocator.dupe(u8, t.string);
        }

        s.deriveSessionHandle();
        return s;
    }

    pub fn deinit(self: AuthState, allocator: std.mem.Allocator) void {
        allocator.free(self.token);
        if (self.graph) |g| allocator.free(g);
        if (self.tenant_id) |t| allocator.free(t);
        if (self.user.len > 0) allocator.free(self.user);
        if (self.login_user) |u| allocator.free(u);
        var owned = self;
        owned.releasePassword(allocator);
    }

    /// Erase password and second factor on verification, parse failure or teardown.
    fn releasePassword(self: *AuthState, allocator: std.mem.Allocator) void {
        for ([_]*?[]u8{ &self.login_password, &self.totp_code, &self.recovery_code }) |field| {
            const p = field.* orelse continue;
            std.crypto.secureZero(u8, p);
            allocator.free(p);
            field.* = null;
        }
    }

    /// Validate the bearer token bound at construction time. On
    /// success, populate `self.user` / `self.role` and set
    /// `self.verified = true`.
    ///
    /// **Verifier semantics.** The canonical validator is
    /// `security/authn.zig:AuthProvider.authenticate()`.  The LSP
    /// server reaches it through a small `Verifier` vtable (so the
    /// LSP code does not have to take a direct dependency on the
    /// `authn` module). `verifierFromAuthProvider` below is the
    /// adapter the embedded-TCP listener (`geode serve`) installs: it
    /// wraps a real `*AuthProvider` and tries
    /// `authenticate({.bearer_token=…})` first, then
    /// `authenticate({.session_token=…})` — the same in-order chain
    /// the QUIC handler enforces (authn.zig:261-306).  Stdio LSP keeps
    /// `verifier = null` (fail-closed) unless launched with
    /// `--no-auth`.
    ///
    /// When `verifier` is `null` we cannot authenticate; every
    /// non-empty token returns `InvalidToken`. This is the fail-closed
    /// stdio-LSP path until Task 13 lands `--no-auth` and Task 28
    /// plumbs the live verifier through `geode serve`.
    ///
    /// **Ownership.** On success we dupe the username and (optional)
    /// role-name slices so they survive the verifier releasing its
    /// borrowed copies. The dupe is owned by `self` and freed in
    /// `deinit`.
    ///
    /// Errors:
    ///   - `MissingToken` — `self.token` is empty.
    ///   - `InvalidToken` — verifier rejected the token, or `verifier`
    ///     was `null` and the token is non-empty.
    pub fn verify(
        self: *AuthState,
        allocator: std.mem.Allocator,
        verifier: ?Verifier,
    ) AuthError!void {
        // SONNY-6589 (3): a user name and password, checked as a HELLO's.
        const outcome: Verifier.Outcome = if (self.login_user) |login_user| blk: {
            defer self.releasePassword(allocator);
            const password = self.login_password orelse return AuthError.MissingToken;
            if (login_user.len == 0 or password.len == 0) return AuthError.MissingToken;
            const v = verifier orelse return AuthError.InvalidToken;
            const check = v.verifyCredentialsFn orelse return AuthError.InvalidToken;
            break :blk check(v.ctx, login_user, password, self.totp_code, self.recovery_code);
        } else blk: {
            if (self.token.len == 0) return AuthError.MissingToken;
            const v = verifier orelse return AuthError.InvalidToken;
            break :blk v.verifyFn(v.ctx, self.token);
        };

        switch (outcome) {
            .invalid => return AuthError.InvalidToken,
            // CANARY: REQ=REQ-SONNY-6600-LSP-AUTH-ERROR-OUTCOME; FEATURE="LspPermissionAwareCompletion"; ASPECT=VerifierErrorOutcome; STATUS=TESTED; TEST=tests/test_sonny6600_auth_outcomes.zig; OWNER=security; UPDATED=2026-11-15
            .err => |e| {
                log.warn("LSP token check could not run (a server-side error, not an invalid token); session not bound: {s}", .{@errorName(e)});
                return AuthError.AuthUnavailable;
            },
            .ok => |ok| {
                // Release owned outcome strings once copied (api-key path);
                // borrowed-literal outcomes (stub verifiers) set free_with=null.
                defer if (ok.free_with) |fa| {
                    fa.free(ok.username);
                    if (ok.role) |r| fa.free(r);
                };
                self.user = try allocator.dupe(u8, ok.username);
                // SONNY-6589 (3): a role this build does not assign
                // ("none": a user with no stored role, which `fromString`
                // refuses on purpose) is no role, not the `.ReadOnly`
                // default. SONNY-6606 (6): and so is no role at all (an API
                // key with no scopes): it kept `.ReadOnly`, a read grant on
                // every graph nobody gave.
                // CANARY: REQ=REQ-SONNY-6606-LSP-ROLE-DEFAULT; FEATURE="Embedded LSP"; ASPECT=NoRoleIsNone; STATUS=TESTED; TEST=tests/test_sonny6606_lsp_role_default.zig; OWNER=lsp; UPDATED=2026-11-15
                self.role = if (ok.role) |role_name| user_management.Role.fromString(role_name) orelse .None else .None;
                self.verified = true;
            },
        }
    }
};

// ----------------------------------------------------------------------
// AuthProvider → Verifier adapter (Task 28 follow-up).
//
// Wraps a live `geode.security.authn.AuthProvider` so the LSP server's
// vtable-shaped `Verifier` can dispatch through the same authentication
// chain the QUIC handler enforces. The TCP-embedded LSP listener
// constructed by `geode serve` (src/server/main.zig:runLspSession)
// passes the result of `verifierFromAuthProvider` so embedded clients
// can authenticate against the same API-key + session-token store the
// rest of the server already uses.
//
// **Chain.** Bearer token first (API-key path), then session token
// (rotating session path). The two `authenticate` calls are mutually
// exclusive on the input — a token is either a Bearer or a session.
// Both call into the same `AuthProvider`. We don't try mTLS here
// because the LSP `initialize` envelope only carries an opaque token,
// not a client certificate (mTLS belongs at the QUIC accept layer).
//
// **Ownership.** `Verifier.Outcome.ok.username` is a borrowed slice;
// callers (i.e. `AuthState.verify`) immediately `allocator.dupe` it
// before any subsequent provider call can invalidate the backing
// storage. Same lifetime contract the in-test `testVerifierFn` in
// `auth_test.zig` already exercises.
const authn = @import("geode").security.authn;

/// SONNY-6600: the `AuthProvider.authenticate` errors that are a verdict
/// on the token: not an API key at all, no key or session matches, an idle
/// session. Any other error (out of memory, ...) means the check could not
/// run.
fn isTokenVerdict(err: anyerror) bool {
    return err == error.AuthenticationRequired or
        err == error.InvalidApiKeyFormat or
        err == error.SessionIdleTimeout;
}

fn authProviderVerifyFn(ctx: *anyopaque, token: []const u8) Verifier.Outcome {
    if (token.len == 0) return .invalid;
    const provider: *authn.AuthProvider = @ptrCast(@alignCast(ctx));

    // 1. Try API-key (Bearer) — the common path for programmatic LSP clients.
    if (provider.authenticate(.{ .bearer_token = token })) |result| {
        // The api-key path returns OWNED username/scopes (auth v0.1.7+
        // validateKey). Copy what we need into outcome-owned memory, then
        // release the result; AuthState.verify frees the copies after use.
        defer result.deinit(provider.allocator);
        const role_src: ?[]const u8 = if (result.roles.len > 0) result.roles[0] else null;
        const user_dup = provider.allocator.dupe(u8, result.username) catch |e| return .{ .err = e };
        const role_dup: ?[]const u8 = if (role_src) |rn|
            (provider.allocator.dupe(u8, rn) catch |e| {
                provider.allocator.free(user_dup);
                return .{ .err = e };
            })
        else
            null;
        return .{ .ok = .{ .username = user_dup, .role = role_dup, .free_with = provider.allocator } };
    } else |e| {
        // Not an API key, or no key matches: try it as a session token.
        if (!isTokenVerdict(e)) return .{ .err = e };
    }

    // 2. Try session token — rotating session issued by a prior login.
    if (provider.authenticate(.{ .session_token = token })) |result| {
        const role_name: ?[]const u8 = if (result.roles.len > 0) result.roles[0] else null;
        return .{ .ok = .{ .username = result.username, .role = role_name } };
    } else |e| {
        return if (isTokenVerdict(e)) .invalid else .{ .err = e };
    }
}

/// Build a `Verifier` whose `ctx` borrows `provider` for the lifetime of
/// the returned vtable. The caller (typically `geode serve`'s embedded
/// LSP listener bootstrap) owns the `AuthProvider`; the verifier never
/// mutates it beyond what the in-handler `authenticate` calls already do.
pub fn verifierFromAuthProvider(provider: *authn.AuthProvider) Verifier {
    return Verifier{
        .ctx = @ptrCast(provider),
        .verifyFn = authProviderVerifyFn,
    };
}
