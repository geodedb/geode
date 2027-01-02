//! SONNY-6496 item 1: binding-variable scope after a projection.
//!
//! ISO/IEC 39075:2024 20.12 <binding variable reference> SR 8: the incoming
//! working record of a reference shall have a field of its name. A WITH (and
//! the RETURN before a NEXT, which Geode runs as a WITH chain, 9.2 GR 4)
//! replaces the working record by the one it projects, so after it only its
//! items are in scope. A statement that names any other variable there
//! violates a Syntax Rule, which 4.7.3 4) e) answers with "syntax error or
//! access rule violation" (42000) before anything runs. The executors read
//! such a variable as NULL instead: `MATCH (n) WITH n.k AS k RETURN n.t`
//! answered NULL rows and `... WITH n.k AS k WHERE n.t = 'a'` no rows.
//!
//! Checked once, on the parsed statement, by the walk every transport and
//! entry point runs before executing (`param_check.checkStatement`), so
//! every executor and session refuses the same statements.
//!
//! What is in scope after a projection: its item names (an alias, or the
//! variable an item passes on; `*` passes every variable on); then what each
//! later clause binds: a MATCH, CREATE or MERGE pattern's variables, a
//! FOR's, a CALL ... YIELD's, an inline LET's, the columns a
//! CALL { } returns; within an expression, a list comprehension's or
//! quantifier's variable and a pattern comprehension's, EXISTS's or COUNT's
//! pattern variables. ORDER BY after a RETURN reads the RETURN's names and
//! the variables before it (14.10 SR 4 c) i) 2) A) III) 1)). Parameters are
//! never variables. SONNY-6525 item 2: a statement starts with nothing in
//! scope (`checkStatement`), so the same rule holds before the first
//! projection: `MATCH (n) RETURN m` is refused (it read m as NULL). Where
//! the scope coming in is not known (a CTE body, the statement after
//! VALUES, the columns of a CALL with no YIELD or of an unnamed item), the
//! references there are not checked. Wherever the parser keeps one field for clauses on both sides of
//! a projection, the field is checked against both scopes together, so no
//! statement is refused for a name one of them binds.
//!
//! CANARY: REQ=REQ-SONNY-6496-WITH-SCOPE; FEATURE="LinearComposition"; ASPECT=ProjectionScope; STATUS=TESTED; TEST=tests/test_sonny6496_with_scope.zig; OWNER=engine; UPDATED=2026-11-13

const std = @import("std");
const result_utils = @import("result_utils.zig");
const ast = @import("../gql/ast.zig");
const execution_helpers = @import("execution_helpers.zig");
const procedure_registry = @import("procedure_registry.zig");
const grouped_having = @import("grouped_having.zig");
const function_arity = @import("../eval/function_arity.zig");

pub const Error = error{ VariableNotInScope, VariableAlreadyBound, AggregateInRowFilter, VariableKindConflict, OutOfMemory };

// CANARY: REQ=REQ-SONNY-6637-ARITY-TABLE; FEATURE="BuiltinFunctions"; ASPECT=BindTimeArity; STATUS=TESTED; TEST=tests/test_sonny6637_function_arity.zig; OWNER=engine; UPDATED=2026-11-15
/// SONNY-6637 item 3: a call of a function in the shared arity table
/// (src/eval/function_arity.zig) with another number of operands violates a
/// Syntax Rule: 42000 (`WrongArgumentCount`) before anything runs (ISO/IEC
/// 39075:2024 4.7.3 step 4 e). Checked on every call expression of the
/// statement by the walk `param_check.checkStatement` runs; a call that no
/// row reaches is refused too (the dispatch alone refused only an evaluated
/// one, and an aggregate's never). A procedure a CALL names is not a
/// function call (its caller skips it).
pub fn checkCallArity(e: *const ast.Expr) error{WrongArgumentCount}!void {
    const call = switch (e.*) {
        .Call => |c| c,
        else => return,
    };
    var buf: [256]u8 = undefined;
    const name = function_arity.calleeName(call.callee, &buf) orelse return;
    try function_arity.check(name, call.args.len);
}

/// The variables in scope at a point: every name (`open`: not known, so
/// every name), and the expression-local ones around it.
const Scope = struct {
    open: bool,
    names: []const []const u8 = &.{},

    const any: Scope = .{ .open = true };

    fn has(s: Scope, name: []const u8) bool {
        if (s.open) return true;
        // Variable names are case sensitive (docs/GQL_COMPLIANCE.md), here as
        // where they are read: a name compared without case passed, and read
        // as NULL.
        for (s.names) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    fn otherCase(s: Scope, name: []const u8) ?[]const u8 {
        for (s.names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return n;
        return null;
    }
};

threadlocal var message_buf: [768]u8 = undefined;
threadlocal var message_len: usize = 0;

const rule = "; bind or project it, or write a parameter as $name (ISO/IEC 39075 20.12 SR 8)";

/// What the last `VariableNotInScope` on this thread was about.
pub fn notInScopeMessage() []const u8 {
    if (message_len == 0) return "Variable not in scope: a reference names a variable nothing before it binds (a MATCH, FOR, CALL ... YIELD or LET of the statement), or one a WITH (or NEXT) does not project" ++ rule;
    return message_buf[0..message_len];
}

/// Sets the message of the `VariableNotInScope` about to be raised: `other` is
/// a name in scope that differs from `name` only in case.
pub fn describe(name: []const u8, other: ?[]const u8) void {
    // Longer names are left out rather than cut inside a character.
    const fits = name.len <= 128 and std.unicode.utf8ValidateSlice(name);
    message_len = 0;
    if (!fits) return;
    var w = std.Io.Writer.fixed(&message_buf);
    const written = if (other) |o|
        w.print("Variable not in scope: '{s}' is not bound here, but '{s}' is; variable names are case sensitive", .{ name, o })
    else
        w.print("Variable not in scope: nothing before this reference binds '{s}' (a MATCH, FOR, CALL ... YIELD or LET of the statement), or a WITH (or NEXT) does not project it" ++ rule, .{name});
    written catch return;
    message_len = w.end;
}

/// An expression-local variable (a comprehension's, a pattern's inside an
/// expression), linked to the ones around it.
const Local = struct { name: []const u8, parent: ?*const Local };

pub const Checker = struct {
    arena: std.heap.ArenaAllocator,
    /// The queries already checked as part of a chain or a subquery (each
    /// is walked once, in the scope it is reached in).
    covered: std.AutoHashMapUnmanaged(*const ast.Query, void) = .empty,
    /// Statements whose scope coming in is not known (after VALUES).
    open_statements: std.AutoHashMapUnmanaged(*const ast.Statement, void) = .empty,
    failed: bool = false,
    /// SONNY-6525 item 8: inside a restricted sort key, the scope an
    /// aggregate function's arguments read (the incoming record, 14.10 SR 4
    /// c) i) 2) A) IV)).
    agg_scope: ?Scope = null,
    /// There too: the grouping keys, each readable as a whole.
    group_keys: []const ast.Expr = &.{},
    /// The statement's CTEs: readable in every part, past any projection.
    ctes: []const []const u8 = &.{},

    pub fn init(backing: std.mem.Allocator) Checker {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    pub fn deinit(c: *Checker) void {
        c.arena.deinit();
    }

    fn alloc(c: *Checker) std.mem.Allocator {
        return c.arena.allocator();
    }

    /// Check the query `q` reaches the statement walk with, unless a chain
    /// or a subquery walk checked it already. Its scope coming in is not
    /// known here (a statement's own query, or one it holds outside a
    /// projection).
    pub fn checkQuery(c: *Checker, q: *const ast.Query) Error!void {
        if (c.covered.contains(q)) return;
        _ = try c.chain(q, Scope.any);
    }

    // CANARY: REQ=REQ-SONNY-6525-STATEMENT-SCOPE; FEATURE="LinearComposition"; ASPECT=StatementScope; STATUS=TESTED; TEST=tests/test_sonny6525_statement_scope.zig; OWNER=engine; UPDATED=2026-11-13
    /// SONNY-6525 item 2: the queries of statement `s` start with nothing in
    /// scope (a statement's incoming working record is empty, 14.1), so a
    /// reference to a name nothing before it binds is refused in every
    /// clause, not only after a projection. `MATCH (n) RETURN m` read m as
    /// NULL. The statements that hold their own clauses (CREATE, INSERT,
    /// MERGE, DELETE, FOR) are checked here too; any other kind is walked
    /// as before, its queries with an unknown scope.
    pub fn checkStatement(c: *Checker, s: *const ast.Statement) Error!void {
        if (c.open_statements.contains(s)) return;
        switch (s.*) {
            // CANARY: REQ=REQ-AUDIT-LET-SCOPE; FEATURE="ValuesStatement"; ASPECT=ColumnsInScope; STATUS=TESTED; TEST=tests/test_audit_let_scope.zig; OWNER=engine; UPDATED=2026-12-24
            // The statement after VALUES reads its columns, and nothing else.
            .Values => |*v| {
                for (v.rows) |row| for (row) |*e| try c.expr(e, empty);
                const next = v.next_statement orelse return;
                try c.open_statements.put(c.alloc(), next, {});
                if (next.* == .Query) _ = try c.chain(&next.Query, .{ .open = false, .names = v.column_names });
            },
            .Query => |*q| _ = try c.chain(q, empty),
            .Union => |*u| {
                _ = try c.chain(&u.first, empty);
                for (u.tails) |*t| _ = try c.chain(&t.query, empty);
                // A parenthesised group's sort keys read the columns it makes.
                for (u.inner_windows) |window| if (window.order_by) |ob| {
                    const columns = try c.project(u.first.ret.items, empty);
                    for (ob.keys) |*k| try c.expr(&k.expr, columns);
                };
            },
            .For => |*f| try c.forStatement(f, empty),
            .Create => |*cs| try c.patternStatement(cs.pattern, cs.return_clause),
            .Insert => |*is| try c.patternStatement(is.pattern, is.return_clause),
            .Merge => |*m| {
                const sc = try c.bindPattern(m.pattern, empty);
                try c.patternExprs(m.pattern, sc);
                for (m.on_create) |*set| try c.setClause(set, sc);
                for (m.on_match) |*set| try c.setClause(set, sc);
            },
            .Delete => |*d| {
                const sc = if (d.match_clause) |p| try c.bindPattern(p, empty) else empty;
                if (d.match_clause) |p| try c.patternExprs(p, sc);
                if (d.where_clause) |*w| try c.expr(w, sc);
                for (d.items) |item| switch (item) {
                    inline else => |name| try c.ref(name, sc, null),
                };
                if (d.return_clause) |rc| try c.returnItems(rc, sc);
            },
            // A statement-level CALL: its RETURN and FILTER read what the
            // CALL adds, and nothing else.
            .Call => |*call| switch (call.*) {
                .Procedure => |*p| {
                    try c.callArgs(&p.procedure, empty);
                    try c.afterCall(p, try c.yielded(&p.procedure, p.yield_items, empty));
                },
                .Subquery => |*sub| if (sub.statement.* == .Query) {
                    const body = &sub.statement.Query;
                    _ = try c.chain(body, empty);
                    if (sub.return_clause) |rc| try c.returnItems(rc, try c.returned(body, empty));
                },
            },
            else => {},
        }
    }

    const empty: Scope = .{ .open = false };

    /// A CREATE or INSERT statement: its pattern binds, its property maps
    /// and RETURN read what it binds.
    fn patternStatement(c: *Checker, p: ast.GraphPattern, ret: ?ast.ReturnClause) Error!void {
        const sc = try c.bindPattern(p, empty);
        try c.patternExprs(p, sc);
        if (ret) |rc| try c.returnItems(rc, sc);
    }

    /// The clauses of a statement-level CALL that read its columns, `post`.
    fn afterCall(c: *Checker, p: *const ast.CallProcedure, post: Scope) Error!void {
        if (p.filter) |f| try c.expr(f, post);
        var out = post;
        if (p.return_clause) |rc| {
            try c.returnItems(rc, post);
            out = try c.merged(post, try c.names(rc.items, post));
        }
        if (p.group_by) |g| for (g.keys) |*k| try c.expr(k, out);
        if (p.having) |h| try c.expr(h, out);
        if (p.order_by) |ob| for (ob.keys) |*k| try c.expr(&k.expr, out);
    }

    fn returnItems(c: *Checker, rc: ast.ReturnClause, s: Scope) Error!void {
        // SONNY-6645: an item reads the incoming record, not a sibling
        // item's alias (as a WITH's, `projection`).
        for (rc.items) |*item| try c.expr(&item.expr, s);
    }

    /// `q` and the parts chained after it, `in` in scope before `q`.
    /// Returns the scope after the last part.
    fn chain(c: *Checker, head: *const ast.Query, in: Scope) Error!Scope {
        // Its CTEs are its own: a later branch of a UNION read them as NULL.
        const ctes = c.ctes;
        defer c.ctes = ctes;
        var scope = in;
        var part: ?*const ast.Query = head;
        while (part) |q| {
            try c.covered.put(c.alloc(), q, {});
            scope = try c.checkPart(q, scope, q == head);
            part = q.next_query;
        }
        return scope;
    }

    fn addCte(c: *Checker, name: []const u8) Error!void {
        c.ctes = (try c.with(.{ .open = false, .names = c.ctes }, name)).names;
    }

    /// One query part with `in` in scope; returns the scope its next part
    /// starts with.
    fn checkPart(c: *Checker, q: *const ast.Query, in: Scope, at_head: bool) Error!Scope {
        // CANARY: REQ=REQ-AUDIT-LET-SCOPE; FEATURE="CommonTableExpression"; ASPECT=NamesInScope; STATUS=TESTED; TEST=tests/test_audit_let_scope.zig; OWNER=engine; UPDATED=2026-12-24
        // A CTE reads the ones before it, and itself when it is recursive.
        if (q.cte_list) |list| for (list.ctes) |cte| switch (cte.body) {
            .simple => |body| {
                _ = try c.chain(body, in);
                try c.addCte(cte.name);
            },
            .recursive => |r| {
                try c.addCte(cte.name);
                _ = try c.chain(r.anchor, in);
                _ = try c.chain(r.recursive_term, in);
            },
        };
        var s = in;
        for (q.let_bindings) |*b| {
            try c.expr(&b.value, s);
            if (grouped_having.containsAggregate(b.value)) return error.AggregateInRowFilter;
        }
        // A WITH before the part's MATCH projects first.
        const initial: ?ast.WithClause = q.initial_with orelse if (q.is_initial_with) q.with_clause else null;
        if (initial) |iw| {
            try c.projection(iw, s, null);
            const incoming = s;
            s = try c.project(iw.items, s);
            // A SELECT's items stand here and its other clauses in the
            // part's; they read what came in and what it projects.
            if (q.select_projection) {
                const both = try c.merged(incoming, s);
                if (q.group_by) |g| for (g.keys) |*k| try c.expr(k, both);
                if (q.having) |*h| try c.expr(h, both);
                if (q.order_by) |ob| try c.orderKeys(ob, iw.items, q.ret.distinct, q.group_by, both);
            }
            if (q.initial_where) |*w| try c.expr(w, s);
        }
        if (q.initial_call_subquery) |sub| {
            // An inline CALL { } sees the incoming variables, and adds the
            // columns it returns.
            _ = try c.chain(sub, s);
            try c.newForReturned(sub, s);
            s = try c.returned(sub, s);
        }
        // The pattern variables of the part's MATCH, CREATE and MERGE.
        s = try c.bindPattern(q.match, s);
        if (q.path_variable) |p| s = try c.with(s, p);
        if (q.create_pattern) |cp| s = try c.bindPattern(cp, s);
        if (q.merge_statement) |m| s = try c.bindPattern(m.pattern, s);
        try c.patternExprs(q.match, s);
        if (q.create_pattern) |cp| try c.patternExprs(cp, s);
        if (q.merge_statement) |m| try c.patternExprs(m.pattern, s);
        // The WHERE and the FILTER of the pattern come before the LET.
        const matched = s;
        for (q.inline_let_bindings) |*b| {
            try c.expr(&b.value, s);
            // It is evaluated for one row, where an aggregate is NULL.
            if (grouped_having.containsAggregate(b.value)) return error.AggregateInRowFilter;
            if (c.bound(b.variable, s)) return c.alreadyBound();
            s = try c.with(s, b.variable);
        }

        const post_with: ?ast.WithClause = if (q.is_initial_with) null else q.with_clause;
        // A part chained by its implicit RETURN (`WITH a WITH b ...`): the
        // RETURN items are the projection, its WHERE filters what they
        // project.
        const ret_projects = post_with == null and q.next_query != null and q.ret.items.len > 0 and !sameItems(q.ret.items, initial);
        var post = s;
        if (post_with) |wc| {
            if (q.pre_with_where) |*w| try c.expr(w, matched);
            if (q.filter_clause) |*f| try c.expr(f, matched);
            try c.projection(wc, s, q.withStageGroupBy());
            post = try c.project(wc.items, s);
            if (q.with_where) |*w| try c.expr(w, post);
            // The WHERE after `CALL { } WITH ..` filters what the WITH makes.
            if (q.initial_call_subquery != null and q.match.chains.len == 0) {
                if (q.where_clause) |*w| try c.expr(w, post);
            }
            if (q.withStageGroupBy()) |g| for (g.keys) |*k| try c.expr(k, try c.merged(s, try c.names(wc.items, post)));
            if (q.withStageHaving()) |*h| try c.expr(h, try c.merged(s, try c.names(wc.items, post)));
            // The CREATE before the WITH (`CREATE ... WITH ... MATCH`)
            // binds for the part after it only through the WITH.
        } else {
            // The WHERE after an initial WITH, or the MATCH's (which
            // replaces it in this field): both read `s`. SONNY-6540: not a
            // projection-only part's, which reads what it projects (below);
            // `WITH x.g AS g, count(*) AS c WHERE c > 1 WITH ...` was
            // refused (VariableNotInScope).
            if (!ret_projects) if (q.where_clause) |*w| try c.expr(w, matched);
            if (q.filter_clause) |*f| try c.expr(f, matched);
        }
        if (ret_projects) {
            for (q.ret.items) |*item| try c.expr(&item.expr, post);
            const out = try c.project(q.ret.items, post);
            const both = try c.merged(post, out);
            if (q.where_clause) |*w| try c.expr(w, both);
            if (q.returnStageGroupBy()) |g| for (g.keys) |*k| try c.expr(k, both);
            if (q.returnStageHaving()) |*h| try c.expr(h, both);
            if (q.order_by) |ob| try c.orderKeys(ob, q.ret.items, q.ret.distinct, q.returnStageGroupBy(), both);
            return out;
        }

        if (q.for_statement) |f| {
            // The WHERE of the WITH before it.
            if (q.initial_where) |*w| try c.expr(w, post);
            // A subquery's FOR (`WITH * FOR ..`, no projection of its own)
            // may name a variable of the row around it.
            if (!at_head or q.cte_list != null or projectsNames(post_with) or projectsNames(initial)) try c.newForNames(f, post);
            try c.forStatement(f, post);
            return Scope.any;
        }
        if (q.merge_statement) |m| {
            for (m.on_create) |*sc| try c.setClause(sc, post);
            for (m.on_match) |*sc| try c.setClause(sc, post);
        }
        for (q.set_clauses) |*sc| try c.setClause(sc, post);
        for (q.remove_clauses) |rc| switch (rc) {
            .Property => |p| try c.ref(p.object, post, null),
            .Labels => |l| try c.ref(l.node, post, null),
        };
        for (q.delete_items) |d| switch (d) {
            inline else => |name| try c.ref(name, post, null),
        };
        if (q.call_clause) |*cc| {
            try c.callArgs(&cc.procedure, post);
            if (cc.yield_items) |items| try c.newForItems(items, post);
            post = try c.yielded(&cc.procedure, cc.yield_items, post);
            if (cc.filter) |f| try c.expr(f, post);
        }
        if (q.next_query != null) return post;
        // The RETURN, unless it is the WITH's items standing in for one.
        if (!sameItems(q.ret.items, post_with) and !sameItems(q.ret.items, initial)) {
            // CANARY: REQ=REQ-SONNY-6645-WITH-SIBLING-ALIAS; FEATURE="LinearComposition"; ASPECT=ReturnItemsReadIncoming; STATUS=TESTED; TEST=tests/test_sonny6645_query_followups.zig; OWNER=engine; UPDATED=2026-11-16
            // SONNY-6645: each RETURN item reads the incoming record (ISO/IEC
            // 39075:2024 20.12 SR 8), not a sibling item's alias: `RETURN 1
            // AS a, a + 1 AS b` answered NULL for b. Its GROUP BY, HAVING
            // and ORDER BY read the aliases too.
            for (q.ret.items) |*item| try c.expr(&item.expr, post);
            const with_ret = try c.merged(post, try c.names(q.ret.items, post));
            if (q.returnStageGroupBy()) |g| for (g.keys) |*k| try c.expr(k, with_ret);
            if (q.returnStageHaving()) |*h| try c.expr(h, with_ret);
            if (q.order_by) |ob| try c.orderKeys(ob, q.ret.items, q.ret.distinct, q.returnStageGroupBy(), with_ret);
        }
        return post;
    }

    fn projectsNames(wc: ?ast.WithClause) bool {
        const w = wc orelse return false;
        for (w.items) |item| if (item.expr != .Ident or !std.mem.eql(u8, item.expr.Ident.orig, "*")) return true;
        return false;
    }

    /// A WITH's items, ORDER BY: against `s` and the names it projects (an
    /// item may read an alias before it; its ORDER BY reads both).
    fn projection(c: *Checker, wc: ast.WithClause, s: Scope, group_by: ?ast.GroupBy) Error!void {
        // CANARY: REQ=REQ-SONNY-6645-WITH-SIBLING-ALIAS; FEATURE="LinearComposition"; ASPECT=ProjectionItemsReadIncoming; STATUS=TESTED; TEST=tests/test_sonny6645_query_followups.zig; OWNER=engine; UPDATED=2026-11-16
        // SONNY-6645: each item is evaluated over the incoming record
        // (ISO/IEC 39075:2024 20.12 SR 8), so an item does not read a
        // sibling item's alias: `WITH b AS a, 1 AS b` and `WITH 1 AS a, a +
        // 1 AS b` read a name nothing binds yet (they answered NULL). The
        // ORDER BY reads both.
        for (wc.items) |*item| try c.expr(&item.expr, s);
        const both = try c.merged(s, try c.names(wc.items, s));
        if (wc.order_by) |ob| try c.orderKeys(ob.*, wc.items, wc.distinct, group_by, both);
    }

    // CANARY: REQ=REQ-SONNY-6525-ORDER-BY-SCOPE; FEATURE="LinearComposition"; ASPECT=OrderByAfterAggregation; STATUS=TESTED; TEST=tests/test_sonny6525_order_by_scope.zig; OWNER=engine; UPDATED=2026-11-13
    /// SONNY-6525 item 8: the sort keys of a projection of `items`. ISO/IEC
    /// 39075:2024 14.10 SR 4 c) i) 2) A) III): after a projection that is
    /// DISTINCT or aggregates (with no GROUP BY) a sort key reads only the
    /// names the projection makes (its aliases, and a variable it passes
    /// on); with a GROUP BY, those and the variables of the grouping keys
    /// (III 2, 3). A variable inside an aggregate function of a sort key
    /// reads the incoming record (IV). A sort key that is one of the
    /// projected expressions reads that column. Any other projection's keys
    /// read its names and `full` (III 1). A variable no projected column
    /// holds was accepted, and sorted by whatever the executor left in it.
    fn orderKeys(c: *Checker, ob: ast.OrderBy, items: []const ast.ReturnItem, distinct: bool, group_by: ?ast.GroupBy, full: Scope) Error!void {
        const aggregates = for (items) |item| {
            if (grouped_having.containsAggregate(item.expr)) break true;
        } else false;
        // A sort key may read a column of its own projection by the name the
        // result gives it (`count(*)`, `n.k` beside `m.k`).
        const columns = try result_utils.generateUniqueColumnNames(c.alloc(), items);
        if (!distinct and group_by == null and !aggregates) {
            var with_columns = full;
            for (columns) |column| with_columns = try c.with(with_columns, column);
            for (ob.keys) |*k| try c.expr(&k.expr, with_columns);
            return;
        }
        var allowed: std.ArrayList([]const u8) = .empty;
        try allowed.appendSlice(c.alloc(), columns);
        for (items) |item| {
            if (item.alias) |a| {
                try allowed.append(c.alloc(), a);
                continue;
            }
            switch (item.expr) {
                .Ident => |id| if (std.mem.eql(u8, id.orig, "*")) {
                    // `RETURN DISTINCT * ORDER BY x`: every variable.
                    try allowed.appendSlice(c.alloc(), full.names);
                } else try allowed.append(c.alloc(), id.orig),
                else => {},
            }
        }
        // A key that is an expression may be read as a whole, not its
        // variables: they differ within a group.
        if (group_by) |g| for (g.keys) |k| if (k == .Ident) try allowed.append(c.alloc(), k.Ident.orig);
        const keys_before = c.group_keys;
        c.group_keys = if (group_by) |g| g.keys else &.{};
        defer c.group_keys = keys_before;
        const restricted: Scope = .{ .open = false, .names = allowed.items };
        const prev = c.agg_scope;
        c.agg_scope = full;
        defer c.agg_scope = prev;
        keys: for (ob.keys) |*k| {
            for (items) |item| {
                if (grouped_having.exprEql(item.expr, k.expr)) continue :keys;
            }
            try c.expr(&k.expr, restricted);
        }
    }

    /// The scope a projection of `items` from `s` leaves.
    fn project(c: *Checker, items: []const ast.ReturnItem, s: Scope) Error!Scope {
        var out: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (item.alias) |alias| {
                try out.append(c.alloc(), alias);
                continue;
            }
            switch (item.expr) {
                .Ident => |id| if (std.mem.eql(u8, id.orig, "*")) {
                    if (s.open) return Scope.any;
                    try out.appendSlice(c.alloc(), s.names);
                } else try out.append(c.alloc(), id.orig),
                // The part after reads a property or a call by its property
                // or function name, and any other item as `column`.
                else => {
                    const name = item.boundName();
                    try out.append(c.alloc(), if (std.mem.eql(u8, name, "expr")) "column" else name);
                },
            }
        }
        return .{ .open = false, .names = try out.toOwnedSlice(c.alloc()) };
    }

    /// The aliases `items` define (a closed scope), for a clause that reads
    /// both them and the scope they were projected from. An item with no
    /// alias defines no name: a bare variable must itself be in scope.
    fn names(c: *Checker, items: []const ast.ReturnItem, s: Scope) Error!Scope {
        _ = s;
        var out: std.ArrayList([]const u8) = .empty;
        for (items) |item| if (item.alias) |alias| try out.append(c.alloc(), alias);
        return .{ .open = false, .names = try out.toOwnedSlice(c.alloc()) };
    }

    fn merged(c: *Checker, a: Scope, b: Scope) Error!Scope {
        if (a.open or b.open) return Scope.any;
        const all = try c.alloc().alloc([]const u8, a.names.len + b.names.len);
        @memcpy(all[0..a.names.len], a.names);
        @memcpy(all[a.names.len..], b.names);
        return .{ .open = false, .names = all };
    }

    fn with(c: *Checker, s: Scope, name: []const u8) Error!Scope {
        if (s.open) return s;
        const all = try c.alloc().alloc([]const u8, s.names.len + 1);
        @memcpy(all[0..s.names.len], s.names);
        all[s.names.len] = name;
        return .{ .open = false, .names = all };
    }

    fn bindPattern(c: *Checker, p: ast.GraphPattern, s: Scope) Error!Scope {
        var out = s;
        for (p.chains) |ch| {
            if (ch.name) |n| out = try c.with(out, n);
            if (ch.head) |h| if (h.name) |n| {
                out = try c.with(out, n);
            };
            for (ch.hops) |hop| {
                if (hop.left.name) |n| out = try c.with(out, n);
                if (hop.rel.name) |n| out = try c.with(out, n);
                if (hop.right.name) |n| out = try c.with(out, n);
            }
        }
        return out;
    }

    /// The property values of a pattern's elements.
    fn patternExprs(c: *Checker, p: ast.GraphPattern, s: Scope) Error!void {
        for (p.chains) |ch| {
            if (ch.head) |h| try c.props(h.props, s, null);
            for (ch.hops) |hop| {
                try c.props(hop.left.props, s, null);
                try c.props(hop.rel.props, s, null);
                try c.props(hop.right.props, s, null);
            }
        }
    }

    fn props(c: *Checker, ps: ?[]ast.Property, s: Scope, locals: ?*const Local) Error!void {
        const list = ps orelse return;
        for (list) |p| try c.exprIn(p.value, s, locals);
    }

    /// The columns a CALL { } adds: the names its last part returns.
    fn returned(c: *Checker, sub: *const ast.Query, s: Scope) Error!Scope {
        var last = sub;
        while (last.next_query) |n| last = n;
        if (last.ret.items.len == 0) return Scope.any;
        return c.merged(s, try c.project(last.ret.items, Scope.any));
    }

    // CANARY: REQ=REQ-AUDIT-CALL-REBINDS; FEATURE="CallSubquery"; ASPECT=NewColumnsOnly; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-23
    /// What a CALL returns or yields extends the incoming record (ISO/IEC
    /// 39075:2024 15.1): a name that record holds already would hide one of
    /// the two values.
    fn newForReturned(c: *Checker, sub: *const ast.Query, in: Scope) Error!void {
        var last = sub;
        while (last.next_query) |n| last = n;
        return c.newForItems(last.ret.items, in);
    }

    fn newForItems(c: *Checker, items: []const ast.ReturnItem, in: Scope) Error!void {
        if (in.open) return;
        for (items) |item| {
            const name = item.alias orelse if (item.expr == .Ident) item.expr.Ident.orig else continue;
            if (in.has(name)) return c.alreadyBound();
        }
    }

    fn yielded(c: *Checker, procedure: *const ast.Expr, items: ?[]ast.ReturnItem, s: Scope) Error!Scope {
        // Null: no such procedure, which is refused when it is called.
        const columns = procedure_registry.declaredColumns(c.alloc(), procedure) catch return error.OutOfMemory;
        const list = items orelse {
            const known = columns orelse return Scope.any;
            if (!s.open) for (known) |name| if (s.has(name)) return c.alreadyBound();
            return c.merged(s, .{ .open = false, .names = known });
        };
        if (columns) |known| execution_helpers.requireYieldedColumns(known, list) catch |err| {
            c.failed = true;
            return err;
        };
        var out = s;
        for (list) |item| {
            if (item.alias) |a| {
                out = try c.with(out, a);
                continue;
            }
            switch (item.expr) {
                .Ident => |id| {
                    if (std.mem.eql(u8, id.orig, "*")) return Scope.any;
                    out = try c.with(out, id.orig);
                },
                else => return Scope.any,
            }
        }
        return out;
    }

    /// A procedure call's arguments (its callee is a name, not a variable).
    fn callArgs(c: *Checker, procedure: *const ast.Expr, s: Scope) Error!void {
        switch (procedure.*) {
            .Call => |call| for (call.args) |arg| try c.exprIn(arg, s, null),
            else => try c.expr(procedure, s),
        }
    }

    fn setClause(c: *Checker, sc: *const ast.SetClause, s: Scope) Error!void {
        switch (sc.*) {
            .Property => |*p| {
                try c.ref(p.target.object, s, null);
                try c.expr(&p.value, s);
            },
            .Labels => |l| try c.ref(l.node, s, null),
            .AllProperties => |*a| {
                try c.ref(a.node, s, null);
                try c.expr(&a.properties, s);
            },
        }
    }

    // CANARY: REQ=REQ-AUDIT-FOR-REBINDING; FEATURE="ForStatement"; ASPECT=NewVariables; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
    /// A FOR, and a LET after one, define new variables (14.7, 14.8): not one
    /// the statement binds before it. The parser refuses a name bound twice
    /// among the FORs themselves.
    fn newForNames(c: *Checker, f: *const ast.ForStatement, in: Scope) Error!void {
        const first = ast.ForLoop{ .variable = f.variable, .collection = f.collection, .ordinality_var = f.ordinality_var, .offset_var = f.offset_var, .steps = f.steps };
        for (0..1 + f.nested.len) |i| {
            const loop = if (i == 0) first else f.nested[i - 1];
            for ([_]?[]const u8{ loop.variable, loop.ordinality_var, loop.offset_var }) |maybe| {
                if (maybe) |name| if (c.bound(name, in)) return c.alreadyBound();
            }
            for (loop.steps) |step| if (step == .let and c.bound(step.let.variable, in)) return c.alreadyBound();
        }
    }

    /// Whether something before it binds `name`: a variable of the row, or a
    /// CTE.
    fn bound(c: *const Checker, name: []const u8, in: Scope) bool {
        return (!in.open and in.has(name)) or (Scope{ .open = false, .names = c.ctes }).has(name);
    }

    fn alreadyBound(c: *Checker) Error {
        c.failed = true;
        return error.VariableAlreadyBound;
    }

    fn forStatement(c: *Checker, f: *const ast.ForStatement, in: Scope) Error!void {
        try c.expr(&f.collection, in);
        var s = try c.forSteps(f.steps, try c.forVars(in, f.variable, f.ordinality_var, f.offset_var));
        for (f.nested) |*loop| {
            try c.expr(&loop.collection, s);
            s = try c.forSteps(loop.steps, try c.forVars(s, loop.variable, loop.ordinality_var, loop.offset_var));
        }
        if (f.body) |body| {
            _ = try c.chain(body, s);
            return;
        }
        if (f.return_clause) |rc| {
            // SONNY-6645: as a RETURN item anywhere, the incoming record only.
            for (rc.items) |*item| try c.expr(&item.expr, s);
            const with_ret = try c.merged(s, try c.names(rc.items, s));
            if (f.group_by) |g| for (g.keys) |*k| try c.expr(k, with_ret);
            if (f.order_by) |ob| try c.orderKeys(ob, rc.items, rc.distinct, f.group_by, with_ret);
        }
    }

    fn forSteps(c: *Checker, steps: []const ast.ForStep, in: Scope) Error!Scope {
        var s = in;
        for (steps) |*step| switch (step.*) {
            .filter => |*e| try c.expr(e, s),
            .let => |*b| {
                try c.expr(&b.value, s);
                s = try c.with(s, b.variable);
            },
            .page => for (step.keys()) |*k| try c.expr(&k.expr, s),
        };
        return s;
    }

    fn forVars(c: *Checker, s: Scope, v: []const u8, ord: ?[]const u8, off: ?[]const u8) Error!Scope {
        var out = try c.with(s, v);
        if (ord) |o| out = try c.with(out, o);
        if (off) |o| out = try c.with(out, o);
        return out;
    }

    fn ref(c: *Checker, name: []const u8, s: Scope, locals: ?*const Local) Error!void {
        if (s.open) return;
        // `*` (count(*), RETURN *) and the parser's own name, known by its
        // address: a user may write the same text.
        if (std.mem.eql(u8, name, "*") or name.ptr == ast.pattern_target_name.ptr) return;
        var at = locals;
        while (at) |l| : (at = l.parent) {
            if (std.mem.eql(u8, l.name, name)) return;
        }
        if (s.has(name) or (Scope{ .open = false, .names = c.ctes }).has(name)) return;
        at = locals;
        const other = while (at) |l| : (at = l.parent) {
            if (std.ascii.eqlIgnoreCase(l.name, name)) break l.name;
        } else s.otherCase(name) orelse (Scope{ .open = false, .names = c.ctes }).otherCase(name);
        describe(name, other);
        c.failed = true;
        return error.VariableNotInScope;
    }

    fn expr(c: *Checker, e: *const ast.Expr, s: Scope) Error!void {
        return c.exprIn(e, s, null);
    }

    /// Every reference in `root`, iteratively (an expression may be 4096
    /// links deep, `parser.max_expr_links`).
    fn exprIn(c: *Checker, root: *const ast.Expr, s: Scope, root_locals: ?*const Local) Error!void {
        // In an open scope nothing can be out of scope; a subquery below
        // is reached by the statement walk on its own.
        if (s.open) return;
        const Item = struct { e: *const ast.Expr, locals: ?*const Local };
        var stack: std.ArrayList(Item) = .empty;
        defer stack.deinit(c.alloc());
        try stack.append(c.alloc(), .{ .e = root, .locals = root_locals });
        while (stack.pop()) |item| {
            const locals = item.locals;
            if (for (c.group_keys) |k| {
                if (grouped_having.exprEql(k, item.e.*)) break true;
            } else false) continue;
            switch (item.e.*) {
                .Ident => |id| try c.ref(id.orig, s, locals),
                .PropertyAccess => |p| try c.ref(p.object, s, locals),
                .HasLabel => |h| try c.ref(h.node, s, locals),
                .Call => |call| {
                    // SONNY-6525 item 8: see `orderKeys`.
                    const arg_scope: ?Scope = if (c.agg_scope != null and grouped_having.isAggregateCall(item.e.*)) c.agg_scope else null;
                    for (call.args) |a| {
                        if (arg_scope) |as| try c.exprIn(a, as, locals) else try stack.append(c.alloc(), .{ .e = a, .locals = locals });
                    }
                },
                .ListComprehension => |lc| {
                    try stack.append(c.alloc(), .{ .e = lc.source, .locals = locals });
                    const inner = try c.local(lc.variable, locals);
                    if (lc.filter) |f| try stack.append(c.alloc(), .{ .e = f, .locals = inner });
                    if (lc.map) |m| try stack.append(c.alloc(), .{ .e = m, .locals = inner });
                },
                .PatternComp => |pc| {
                    const inner = try c.patternLocals(pc.pattern.*, s, locals);
                    try c.patternExprsIn(pc.pattern.*, s, inner);
                    if (pc.where) |w| try stack.append(c.alloc(), .{ .e = w, .locals = inner });
                    try stack.append(c.alloc(), .{ .e = pc.map, .locals = inner });
                },
                .Exists => |ex| {
                    const inner = try c.patternLocals(ex.pattern.*, s, locals);
                    try c.patternExprsIn(ex.pattern.*, s, inner);
                    if (ex.where) |w| try stack.append(c.alloc(), .{ .e = w, .locals = inner });
                },
                .PatternCount => |pc| {
                    const inner = try c.patternLocals(pc.pattern.*, s, locals);
                    try c.patternExprsIn(pc.pattern.*, s, inner);
                    if (pc.where) |w| try stack.append(c.alloc(), .{ .e = w, .locals = inner });
                },
                .ShortestPath => |sp| {
                    const inner = try c.patternLocals(sp.pattern.*, s, locals);
                    try c.patternExprsIn(sp.pattern.*, s, inner);
                },
                .InSubquery => |sq| {
                    try stack.append(c.alloc(), .{ .e = sq.value, .locals = locals });
                    _ = try c.chain(sq.subquery, try c.withLocals(s, locals));
                },
                .NotInSubquery => |sq| {
                    try stack.append(c.alloc(), .{ .e = sq.value, .locals = locals });
                    _ = try c.chain(sq.subquery, try c.withLocals(s, locals));
                },
                inline else => |payload| try c.pushChildren(@TypeOf(payload), payload, locals, &stack),
            }
        }
    }

    /// The sub-expressions of a payload with no names of its own.
    fn pushChildren(c: *Checker, comptime T: type, v: T, locals: ?*const Local, stack: anytype) Error!void {
        switch (@typeInfo(T)) {
            .@"struct" => |st| inline for (st.fields) |field| {
                try c.pushChildren(field.type, @field(v, field.name), locals, stack);
            },
            .optional => if (v) |inner| try c.pushChildren(@TypeOf(inner), inner, locals, stack),
            .pointer => |p| {
                if (p.child == ast.Expr) {
                    if (p.size == .one) {
                        try stack.append(c.alloc(), .{ .e = v, .locals = locals });
                        return;
                    }
                    for (v) |*e| try stack.append(c.alloc(), .{ .e = e, .locals = locals });
                    return;
                }
                if (p.size == .slice and p.child != u8) {
                    for (v) |elem| try c.pushChildren(p.child, elem, locals, stack);
                    return;
                }
                if (p.size == .one and p.child != u8) {
                    try c.pushChildren(p.child, v.*, locals, stack);
                    return;
                }
            },
            else => {},
        }
    }

    fn local(c: *Checker, name: []const u8, parent: ?*const Local) Error!*const Local {
        const l = try c.alloc().create(Local);
        l.* = .{ .name = name, .parent = parent };
        return l;
    }

    fn patternLocal(c: *Checker, name: []const u8, s: Scope, around: ?*const Local, parent: ?*const Local) Error!*const Local {
        const shadowed = s.has(name) or blk: {
            var at = around;
            while (at) |l| : (at = l.parent) if (std.mem.eql(u8, l.name, name)) break :blk true;
            break :blk false;
        };
        if (!shadowed and (Scope{ .open = false, .names = c.ctes }).has(name)) {
            c.failed = true;
            return error.VariableKindConflict;
        }
        return c.local(name, parent);
    }

    /// The names a subquery's pattern binds, the innermost first. One it does
    /// not bind is read from around it, so a CTE's name there is that CTE, a
    /// value, and no element.
    fn patternLocals(c: *Checker, p: ast.GraphPattern, s: Scope, parent: ?*const Local) Error!?*const Local {
        var out = parent;
        for (p.chains) |ch| {
            if (ch.name) |n| out = try c.patternLocal(n, s, parent, out);
            if (ch.head) |h| if (h.name) |n| {
                out = try c.patternLocal(n, s, parent, out);
            };
            for (ch.hops) |hop| {
                if (hop.left.name) |n| out = try c.patternLocal(n, s, parent, out);
                if (hop.rel.name) |n| out = try c.patternLocal(n, s, parent, out);
                if (hop.right.name) |n| out = try c.patternLocal(n, s, parent, out);
            }
        }
        return out;
    }

    fn patternExprsIn(c: *Checker, p: ast.GraphPattern, s: Scope, locals: ?*const Local) Error!void {
        for (p.chains) |ch| {
            if (ch.head) |h| try c.props(h.props, s, locals);
            for (ch.hops) |hop| {
                try c.props(hop.left.props, s, locals);
                try c.props(hop.rel.props, s, locals);
                try c.props(hop.right.props, s, locals);
            }
        }
    }

    fn withLocals(c: *Checker, s: Scope, locals: ?*const Local) Error!Scope {
        var out = s;
        var at = locals;
        while (at) |l| : (at = l.parent) out = try c.with(out, l.name);
        return out;
    }
};

/// Whether `items` is the item list of `wc` (a part whose RETURN stands in
/// for its WITH carries the same slice).
fn sameItems(items: []const ast.ReturnItem, wc: ?ast.WithClause) bool {
    const w = wc orelse return false;
    return items.len > 0 and items.ptr == w.items.ptr;
}
