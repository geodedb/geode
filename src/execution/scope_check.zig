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
//! later clause binds: a MATCH, CREATE or MERGE pattern's variables, an
//! UNWIND's, a FOR's, a CALL ... YIELD's, an inline LET's, the columns a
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
const ast = @import("../gql/ast.zig");
const grouped_having = @import("grouped_having.zig");
const name_set = @import("../gql/name_set.zig");
const function_arity = @import("../eval/function_arity.zig");

pub const Error = error{ VariableNotInScope, OutOfMemory };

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

/// The variables in scope at a point.
const Scope = name_set.Scope(name_set.IgnoreCaseOrdered);

/// The positions of the names in `known` that `root` may read, in any case:
/// all of them when a subquery or a pattern is in it. The list is `arena`'s.
pub fn namesRead(arena: std.mem.Allocator, root: *const ast.Expr, known: []const []const u8) Error![]const usize {
    var c = Checker.init(arena);
    var read: std.ArrayList([]const u8) = .empty;
    const nested = try c.collectRefs(root, &read);
    var set: name_set.Map(void) = .empty;
    for (read.items) |name| try set.put(arena, name, {});
    var at: std.ArrayList(usize) = .empty;
    for (known, 0..) |name, i| if (nested or set.contains(name)) try at.append(arena, i);
    return at.items;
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
            // The statement after VALUES reads its columns, which are not
            // variables this check knows.
            .Values => |*v| if (v.next_statement) |next| try c.open_statements.put(c.alloc(), next, {}),
            .Query => |*q| _ = try c.chain(q, empty),
            .Union => |*u| {
                _ = try c.chain(&u.first, empty);
                for (u.tails) |*t| _ = try c.chain(&t.query, empty);
            },
            .Intersect, .Except => |*b| {
                _ = try c.chain(&b.left, empty);
                _ = try c.chain(&b.right, empty);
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
            else => {},
        }
    }

    const empty: Scope = .empty;

    /// A CREATE or INSERT statement: its pattern binds, its property maps
    /// and RETURN read what it binds.
    fn patternStatement(c: *Checker, p: ast.GraphPattern, ret: ?ast.ReturnClause) Error!void {
        const sc = try c.bindPattern(p, empty);
        try c.patternExprs(p, sc);
        if (ret) |rc| try c.returnItems(rc, sc);
    }

    fn returnItems(c: *Checker, rc: ast.ReturnClause, s: Scope) Error!void {
        // SONNY-6645: an item reads the incoming record, not a sibling
        // item's alias (as a WITH's, `projection`).
        for (rc.items) |*item| try c.expr(&item.expr, s);
    }

    /// `q` and the parts chained after it, `in` in scope before `q`.
    /// Returns the scope after the last part.
    fn chain(c: *Checker, head: *const ast.Query, in: Scope) Error!Scope {
        var scope = in;
        var part: ?*const ast.Query = head;
        while (part) |q| {
            try c.covered.put(c.alloc(), q, {});
            scope = try c.checkPart(q, scope);
            part = q.next_query;
        }
        return scope;
    }

    /// One query part with `in` in scope; returns the scope its next part
    /// starts with.
    fn checkPart(c: *Checker, q: *const ast.Query, in: Scope) Error!Scope {
        // A CTE list or a SELECT projection: their names are resolved by
        // rules of their own; the part's references are not checked.
        if (q.cte_list != null or q.select_projection) {
            if (q.cte_list) |list| for (list.ctes) |cte| switch (cte.body) {
                .simple => |body| _ = try c.chain(body, Scope.any),
                .recursive => |r| {
                    _ = try c.chain(r.anchor, Scope.any);
                    _ = try c.chain(r.recursive_term, Scope.any);
                },
            };
            return Scope.any;
        }
        var s = in;
        for (q.let_bindings) |b| try c.expr(&b.value, s);
        // A WITH before the part's MATCH projects first.
        const initial: ?ast.WithClause = q.initial_with orelse if (q.is_initial_with) q.with_clause else null;
        if (initial) |iw| {
            try c.projection(iw, s, null);
            s = try c.project(iw.items, s);
            if (q.initial_where) |*w| try c.expr(w, s);
        }
        if (q.unwind_clause) |*u| {
            try c.expr(&u.list_expr, s);
            s = try c.with(s, u.variable);
        }
        if (q.initial_call_subquery) |sub| {
            // An inline CALL { } sees the incoming variables, and adds the
            // columns it returns.
            _ = try c.chain(sub, s);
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
        for (q.inline_let_bindings) |*b| {
            try c.expr(&b.value, s);
            s = try c.with(s, b.variable);
        }

        const post_with: ?ast.WithClause = if (q.is_initial_with) null else q.with_clause;
        // A part chained by its implicit RETURN (`WITH a WITH b ...`): the
        // RETURN items are the projection, its WHERE filters what they
        // project.
        const ret_projects = post_with == null and q.next_query != null and q.ret.items.len > 0 and !sameItems(q.ret.items, initial);
        var post = s;
        if (post_with) |wc| {
            if (q.pre_with_where) |*w| try c.expr(w, s);
            if (q.filter_clause) |*f| try c.expr(f, s);
            try c.projection(wc, s, q.withStageGroupBy());
            post = try c.project(wc.items, s);
            if (q.with_where) |*w| try c.expr(w, post);
            if (q.withStageGroupBy()) |g| {
                const both = try c.merged(s, try c.names(wc.items, post));
                for (g.keys) |*k| try c.expr(k, both);
            }
            if (q.withStageHaving()) |*h| try c.expr(h, try c.merged(s, try c.names(wc.items, post)));
            // The CREATE before the WITH (`CREATE ... WITH ... MATCH`)
            // binds for the part after it only through the WITH.
        } else {
            // The WHERE after an initial WITH, or the MATCH's (which
            // replaces it in this field): both read `s`. SONNY-6540: not a
            // projection-only part's, which reads what it projects (below);
            // `WITH x.g AS g, count(*) AS c WHERE c > 1 WITH ...` was
            // refused (VariableNotInScope).
            if (!ret_projects) if (q.where_clause) |*w| try c.expr(w, s);
            if (q.filter_clause) |*f| try c.expr(f, s);
        }
        if (ret_projects) {
            if (q.let_definitions) return c.letDefinitions(q.ret.items, post);
            for (q.ret.items) |*item| try c.expr(&item.expr, post);
            const out = try c.project(q.ret.items, post);
            if (q.where_clause) |*w| try c.expr(w, try c.merged(post, out));
            return out;
        }

        if (q.for_statement) |f| {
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
            post = try c.yielded(cc.yield_items, post);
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

    /// SONNY-6637 item 5: the definitions of one LET, each reading the ones
    /// before it, the first what comes in (`ast.Query.let_definitions`).
    fn letDefinitions(c: *Checker, items: []const ast.ReturnItem, in: Scope) Error!Scope {
        var out = empty;
        for (items, 0..) |*item, i| {
            try c.expr(&item.expr, if (i == 0) in else out);
            out = try c.with(out, item.alias.?);
        }
        return out;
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
        if (!distinct and group_by == null and !aggregates) {
            for (ob.keys) |*k| try c.expr(&k.expr, full);
            return;
        }
        var allowed: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (item.alias) |a| {
                try allowed.append(c.alloc(), a);
                continue;
            }
            switch (item.expr) {
                .Ident => |id| try allowed.append(c.alloc(), id.orig),
                else => {},
            }
        }
        if (group_by) |g| for (g.keys) |*k| {
            _ = try c.collectRefs(k, &allowed);
        };
        const restricted = try c.scopeOf(allowed.items);
        const prev = c.agg_scope;
        c.agg_scope = full;
        defer c.agg_scope = prev;
        // The items under their hash, not each compared with each key.
        var by_hash: std.AutoHashMapUnmanaged(u64, std.ArrayList(*const ast.Expr)) = .empty;
        for (items) |*item| {
            const slot = try by_hash.getOrPutValue(c.alloc(), grouped_having.exprHash(item.expr), .empty);
            try slot.value_ptr.append(c.alloc(), &item.expr);
        }
        keys: for (ob.keys) |*k| {
            if (by_hash.get(grouped_having.exprHash(k.expr))) |same| for (same.items) |item| {
                if (grouped_having.exprEql(item.*, k.expr)) continue :keys;
            };
            try c.expr(&k.expr, restricted);
        }
    }

    /// The variables `root` references (a grouping key's), into `out`.
    /// Whether it holds a subquery or a pattern, whose names are left out.
    fn collectRefs(c: *Checker, root: *const ast.Expr, out: *std.ArrayList([]const u8)) Error!bool {
        var nested = false;
        const Item = struct { e: *const ast.Expr, locals: ?*const Local };
        var stack: std.ArrayList(Item) = .empty;
        defer stack.deinit(c.alloc());
        try stack.append(c.alloc(), .{ .e = root, .locals = null });
        while (stack.pop()) |item| switch (item.e.*) {
            .Ident => |id| try out.append(c.alloc(), id.orig),
            .PropertyAccess => |p| try out.append(c.alloc(), p.object),
            .HasLabel => |h| try out.append(c.alloc(), h.node),
            // A subquery or pattern below a grouping key: its own names are
            // not the key's.
            .InSubquery, .NotInSubquery, .PatternComp, .Exists, .PatternCount, .ShortestPath => nested = true,
            inline else => |payload| try c.pushChildren(@TypeOf(payload), payload, null, &stack),
        };
        return nested;
    }

    /// The scope a projection of `items` from `s` leaves.
    fn project(c: *Checker, items: []const ast.ReturnItem, s: Scope) Error!Scope {
        var out = empty;
        for (items) |item| {
            if (item.alias) |alias| {
                out = try c.with(out, alias);
                continue;
            }
            switch (item.expr) {
                .Ident => |id| if (std.mem.eql(u8, id.orig, "*")) {
                    if (s.open) return Scope.any;
                    out = try c.withAll(out, s);
                } else {
                    out = try c.with(out, id.orig);
                },
                // An item with no name: the column it makes is not one
                // this check knows a name for.
                else => return Scope.any,
            }
        }
        return out;
    }

    /// The aliases `items` define (a closed scope), for a clause that reads
    /// both them and the scope they were projected from. An item with no
    /// alias defines no name: a bare variable must itself be in scope.
    fn names(c: *Checker, items: []const ast.ReturnItem, s: Scope) Error!Scope {
        _ = s;
        var out = empty;
        for (items) |item| if (item.alias) |alias| {
            out = try c.with(out, alias);
        };
        return out;
    }

    fn scopeOf(c: *Checker, list: []const []const u8) Error!Scope {
        var out = empty;
        for (list) |name| out = try c.with(out, name);
        return out;
    }

    fn merged(c: *Checker, a: Scope, b: Scope) Error!Scope {
        if (a.open or b.open) return Scope.any;
        return c.withAll(a, b);
    }

    fn withAll(c: *Checker, s: Scope, b: Scope) Error!Scope {
        return s.withAll(c.alloc(), b);
    }

    fn with(c: *Checker, s: Scope, name: []const u8) Error!Scope {
        return s.with(c.alloc(), name);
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

    fn yielded(c: *Checker, items: ?[]ast.ReturnItem, s: Scope) Error!Scope {
        // No YIELD: the procedure's columns, which are not known here.
        const list = items orelse return Scope.any;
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

    fn forStatement(c: *Checker, f: *const ast.ForStatement, in: Scope) Error!void {
        try c.expr(&f.collection, in);
        var s = try c.forVars(in, f.variable, f.ordinality_var, f.offset_var);
        for (f.nested) |*loop| {
            try c.expr(&loop.collection, s);
            s = try c.forVars(s, loop.variable, loop.ordinality_var, loop.offset_var);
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

    fn forVars(c: *Checker, s: Scope, v: []const u8, ord: ?[]const u8, off: ?[]const u8) Error!Scope {
        var out = try c.with(s, v);
        if (ord) |o| out = try c.with(out, o);
        if (off) |o| out = try c.with(out, o);
        return out;
    }

    fn ref(c: *Checker, name: []const u8, s: Scope, locals: ?*const Local) Error!void {
        if (s.open) return;
        // `*` (count(*), RETURN *) and the parser's synthetic names.
        if (std.mem.eql(u8, name, "*") or std.mem.startsWith(u8, name, "__")) return;
        var at = locals;
        while (at) |l| : (at = l.parent) {
            if (std.ascii.eqlIgnoreCase(l.name, name)) return;
        }
        if (s.has(name)) return;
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
                    const inner = try c.patternLocals(pc.pattern.*, locals);
                    try c.patternExprsIn(pc.pattern.*, s, inner);
                    if (pc.where) |w| try stack.append(c.alloc(), .{ .e = w, .locals = inner });
                    try stack.append(c.alloc(), .{ .e = pc.map, .locals = inner });
                },
                .Exists => |ex| {
                    const inner = try c.patternLocals(ex.pattern.*, locals);
                    try c.patternExprsIn(ex.pattern.*, s, inner);
                    if (ex.where) |w| try stack.append(c.alloc(), .{ .e = w, .locals = inner });
                },
                .PatternCount => |pc| {
                    const inner = try c.patternLocals(pc.pattern.*, locals);
                    try c.patternExprsIn(pc.pattern.*, s, inner);
                    if (pc.where) |w| try stack.append(c.alloc(), .{ .e = w, .locals = inner });
                },
                .ShortestPath => |sp| {
                    const inner = try c.patternLocals(sp.pattern.*, locals);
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

    fn patternLocals(c: *Checker, p: ast.GraphPattern, parent: ?*const Local) Error!?*const Local {
        var out = parent;
        for (p.chains) |ch| {
            if (ch.name) |n| out = try c.local(n, out);
            if (ch.head) |h| if (h.name) |n| {
                out = try c.local(n, out);
            };
            for (ch.hops) |hop| {
                if (hop.left.name) |n| out = try c.local(n, out);
                if (hop.rel.name) |n| out = try c.local(n, out);
                if (hop.right.name) |n| out = try c.local(n, out);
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
