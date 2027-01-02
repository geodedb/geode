// CANARY: REQ=REQ-REFACTOR-MATCH-007; FEATURE="MatchOperationsRefactor"; ASPECT=PatternHelpers; STATUS=TESTED; OWNER=refactor; UPDATED=2026-01-30
/// Pattern matching helper functions extracted from match_operations.zig
/// This module contains shared types and utility functions used across match operations.
const std = @import("std");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const execution = @import("../execution.zig");
const graph_store = @import("../graph_store.zig");
const property_codec = @import("../property_value_codec.zig");
const value_types = @import("../value_types.zig");
const distinct_set = @import("distinct_set.zig");
const grouped_having = @import("grouped_having.zig");
const value_utilities = @import("value_utilities.zig");
const fle_integration = @import("../fle_integration.zig");
const valuesEqual = execution.valuesEqual;

// Local type aliases
pub const Value = value_types.Value;
pub const Env = value_types.Env;

// ============================================================================
// CANARY: REQ=REQ-NESTING-REFACTOR-017; FEATURE="NestingReduction"; ASPECT=PropertyConversion; STATUS=TESTED; OWNER=refactor; UPDATED=2026-01-30
// Helper function to convert graph_store.PropertyValue to value_types.Value
// This eliminates duplicate switch statements throughout match_operations.zig
// ============================================================================
pub fn propertyValueToValue(prop_val: graph_store.PropertyValue) Value {
    return property_codec.propertyValueToValue(prop_val);
}

// ============================================================================
// CANARY: REQ=REQ-REFACTOR-MATCH-001; FEATURE="MatchOperationsRefactor"; ASPECT=PatternInfoStruct; STATUS=IMPL; OWNER=engine; UPDATED=2026-01-30
// Struct to hold pattern information extracted from MATCH clause
// ============================================================================
pub const PatternInfo = struct {
    match_variable: ?[]const u8 = null,
    match_labels: [][]const u8 = &.{},
    match_props: ?[]ast.Property = null,
    has_relationship: bool = false,
    rel_type: ?[]const u8 = null,
    rel_props: ?[]ast.Property = null,
    left_node_var: ?[]const u8 = null,
    right_node_var: ?[]const u8 = null,
    rel_var: ?[]const u8 = null,
    right_labels: [][]const u8 = &.{},
    right_props: ?[]ast.Property = null,
    var_len_min: ?u32 = null,
    var_len_max: ?u32 = null,
    rel_direction: u8 = 'r', // 'r' for right (forward), 'l' for left (reverse), 'u' for undirected
    chain_path_var: ?[]const u8 = null,
};

// CANARY: REQ=REQ-REFACTOR-MATCH-002; FEATURE="MatchOperationsRefactor"; ASPECT=PatternExtraction; STATUS=IMPL; OWNER=engine; UPDATED=2026-01-30
/// Extract pattern information from MATCH clause chains
/// This consolidates the pattern extraction logic used in executeMatchQueryImpl
pub fn extractPatternInfo(q: ast.Query) PatternInfo {
    var info = PatternInfo{};

    // Get the first chain from the pattern
    if (q.match.chains.len > 0) {
        const chain = q.match.chains[0];
        info.chain_path_var = chain.name;

        // Check if this is a relationship pattern (has hops)
        if (chain.hops.len > 0) {
            info.has_relationship = true;
            const hop = chain.hops[0];

            // Get left node info
            info.left_node_var = hop.left.name;

            // Get relationship info
            info.rel_var = hop.rel.name;
            info.rel_props = hop.rel.props;
            if (hop.rel.types.len > 0) {
                info.rel_type = hop.rel.types[0];
            }

            // Check for variable-length path pattern
            // CANARY: REQ=REQ-GQL-080; FEATURE="VariableLengthPaths"; ASPECT=PatternExtraction; STATUS=TESTED; OWNER=engine; UPDATED=2025-10-09
            // CANARY: REQ=REQ-GQL-VARLEN-REVERSE-002; FEATURE="VariableLengthPaths"; ASPECT=DirectionExtraction; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=engine; UPDATED=2025-12-23
            info.var_len_min = hop.rel.min_len;
            info.var_len_max = hop.rel.max_len;

            // Extract relationship direction for variable-length path traversal
            info.rel_direction = switch (hop.rel.dir) {
                .right => 'r',
                .left => 'l',
                .undirected => 'u',
            };

            // Get right node info
            info.right_node_var = hop.right.name;
            info.right_labels = hop.right.labels; // Extract right node labels for filtering
            info.right_props = hop.right.props; // Extract right node properties for filtering

            // Use left node as the main match variable
            info.match_variable = info.left_node_var;
            info.match_labels = hop.left.labels;
            info.match_props = hop.left.props; // Extract left node properties
        } else if (chain.head) |node_pattern| {
            // Simple node pattern without relationships
            info.match_variable = node_pattern.name;
            info.match_labels = node_pattern.labels;
            info.match_props = node_pattern.props; // Extract node properties
        }
    }

    return info;
}

// CANARY: REQ=REQ-REFACTOR-MATCH-004; FEATURE="MatchOperationsRefactor"; ASPECT=SimpleNodeCheck; STATUS=IMPL; OWNER=engine; UPDATED=2026-01-30
/// Check if all chains in the match pattern are simple node patterns (no relationships)
/// CANARY: REQ=REQ-GQL-COMMA-MATCH; FEATURE="CommaSepar atedMatches"; ASPECT=MultipleChains; STATUS=TESTED; OWNER=engine; UPDATED=2025-10-12
pub fn checkAllSimpleNodes(chains: []const ast.Chain) bool {
    for (chains) |chain| {
        if (chain.hops.len > 0 or chain.head == null) {
            return false;
        }
    }
    return true;
}

// CANARY: REQ=REQ-REFACTOR-MATCH-005; FEATURE="MatchOperationsRefactor"; ASPECT=MultiChainDispatch; STATUS=IMPL; OWNER=engine; UPDATED=2026-01-30
/// Dispatch result type for multi-chain handler routing
pub const DispatchResult = union(enum) {
    /// Execute multi-node match (all simple nodes, multiple chains)
    multi_node_match,
    /// Execute multi-chain relationship match (multiple chains with relationships)
    multi_chain_relationship_match,
    /// Execute match with optional patterns (has optional chains)
    match_with_optional_patterns,
    /// Continue with standard single-chain processing
    continue_processing,
};

// CANARY: REQ=REQ-REFACTOR-MATCH-006; FEATURE="MatchOperationsRefactor"; ASPECT=DispatchLogic; STATUS=IMPL; OWNER=engine; UPDATED=2026-01-30
/// Determine which handler to dispatch to for multi-chain patterns
/// Returns the appropriate dispatch result based on chain characteristics
pub fn dispatchToMultiChainHandler(q: ast.Query, all_simple_nodes: bool) DispatchResult {
    // Handle comma-separated node patterns: MATCH (a:Node), (b:Node)
    if (all_simple_nodes and q.match.chains.len > 1) {
        // CANARY: REQ=REQ-GQL-OPTIONAL-NODE-ONLY-003; FEATURE="OptionalMatchNodeOnlyDispatch"; ASPECT=QueryDispatch; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
        // Check if any chain is optional - if so, use executeMatchWithOptionalPatterns
        for (q.match.chains) |chain| {
            if (chain.is_optional) {
                return .match_with_optional_patterns;
            }
        }
        // Handle multiple independent node patterns (all required)
        return .multi_node_match;
    }

    // A path mode restricts the whole path; the multi-chain executor applies
    // it to every binding, fixed, variable-length or mixed.
    for (q.match.chains) |chain| {
        if (chain.is_optional or chain.is_shortest) break;
    } else {
        for (q.match.chains) |chain| {
            if (chain.restrictsPaths()) return .multi_chain_relationship_match;
        }
    }

    // Handle single chain with multiple hops (e.g., (a)-[:E]->(b)-[:E]->(c)-[:E]->(a))
    // Route through multi-chain handler which now supports multi-hop chains.
    // SONNY-2679: executeMatchQueryImpl relies on this: after
    // `.continue_processing` it reads one hop at most, and refuses a longer
    // chain (error.MultiHopPatternNotDispatched) rather than read part of it.
    if (q.match.chains.len == 1 and q.match.chains[0].hops.len > 1) {
        return .multi_chain_relationship_match;
    }
    // SONNY-3318 (round 4b-1 review I-5): the one-hop traversals read the
    // first type of `[:A|B]` only (`PatternInfo.rel_type`), so an in-memory
    // `MATCH (a)-[:S|R]->(b) RETURN count(*)` counted the S edges. A hop
    // with more than one type goes to the multi-chain executor, which walks
    // every type. Round 4b-1b (review I-D): a named path too (`MATCH p =
    // (a)-[:S|R]->(b)` counted the S edges); the multi-chain executor binds
    // it now. A shortest path, and OPTIONAL, stay where they were.
    if (q.match.chains.len == 1 and q.match.chains[0].hops.len == 1 and q.match.chains[0].hops[0].rel.types.len > 1) {
        const chain = q.match.chains[0];
        if (!chain.is_optional and !chain.is_shortest) return .multi_chain_relationship_match;
    }
    // SONNY-3318 (round 4b-1b review I-D): the one-hop traversals bind a
    // path variable for the RETURN only, after their WHERE and FILTER: `MATCH
    // p = (a:G {i: 1})-[:R]->(b) WHERE length(p) = 1` matched nothing. A
    // named one-hop path whose WHERE or FILTER reads the path goes to the
    // multi-chain executor, which binds the path before either (one that
    // does not read it stays where its arrays' ownership is kept, SONNY-2394).
    if (q.match.chains.len == 1 and q.match.chains[0].hops.len == 1) {
        const chain = q.match.chains[0];
        const path_name = chain.name orelse q.path_variable;
        if (!chain.is_optional and !chain.is_shortest) if (path_name) |pn| {
            const in_where = if (q.where_clause) |w| whereExprReferencesVar(w, pn) else false;
            const in_filter = if (q.filter_clause) |f| whereExprReferencesVar(f, pn) else false;
            if (in_where or in_filter) return .multi_chain_relationship_match;
        };
    }

    // The one-pattern traversals read a property map with no variable of the
    // pattern bound.
    if (q.match.chains.len == 1) {
        const chain = q.match.chains[0];
        if (!chain.is_optional and !chain.is_shortest and propertiesReadPattern(q.match)) return .multi_chain_relationship_match;
    }

    // CANARY: REQ=REQ-GQL-MULTI-CHAIN-REL-002; FEATURE="MultiChainRelationshipMatch"; ASPECT=Dispatch; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=engine; UPDATED=2025-12-23
    // Handle multiple chains with relationships that share variables
    // e.g., MATCH (p:Person)-[:WORKS_FOR]->(c:Company), (p)-[:PURCHASED]->(pr:Product)
    if (q.match.chains.len > 1 and !all_simple_nodes) {
        var has_any_optional = false;
        for (q.match.chains) |chain| {
            if (chain.is_optional) {
                has_any_optional = true;
                break;
            }
        }
        if (!has_any_optional) {
            // Multiple required chains with relationships - use join logic
            return .multi_chain_relationship_match;
        }
        // CANARY: REQ=REQ-GQL-OPTIONAL-MATCH-HOP-001; FEATURE="OptionalMatchWithHops"; ASPECT=Dispatch; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=execution; UPDATED=2026-01-29
        // When first chain has hops and there are optional chains, use executeMatchWithOptionalPatterns
        // This handles: MATCH (a)-[r]->(b) OPTIONAL MATCH (b)-[r2]->(c)
        return .match_with_optional_patterns;
    }

    // CANARY: REQ=REQ-GQL-OPTIONAL-MATCH-003; FEATURE="OptionalMatchExecution"; ASPECT=LeftOuterJoin; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=execution; UPDATED=2025-12-22
    // Handle MATCH + OPTIONAL MATCH patterns (left outer join)
    // e.g., MATCH (p:Person) OPTIONAL MATCH (p)-[:WORKS_FOR]->(c:Company)
    if (q.match.chains.len >= 2) {
        // Check if we have a mix of required and optional chains
        var has_required = false;
        var has_optional = false;
        var first_required_is_simple = false;
        for (q.match.chains, 0..) |chain, idx| {
            if (chain.is_optional) {
                has_optional = true;
            } else {
                has_required = true;
                if (idx == 0 and chain.head != null and chain.hops.len == 0) {
                    first_required_is_simple = true;
                }
            }
        }

        // Handle MATCH (node) OPTIONAL MATCH (node)-[rel]->(other) pattern
        if (has_required and has_optional and first_required_is_simple) {
            return .match_with_optional_patterns;
        }
    }

    return .continue_processing;
}

// CANARY: REQ=REQ-GQL-MULTINODE-PROPVARREF-002; FEATURE="PropertyPatternVariableReference"; ASPECT=Detection; STATUS=EXEMPT; OWNER=engine; UPDATED=2025-12-26
/// Check if an expression contains a variable reference (e.g., Member like d.name)
/// This is used to detect property patterns like {department: d.name} that can't be
/// evaluated until we have the environment from previous chains.
///
/// Every kind of expression has its arm, so a new one does not compile until
/// it has one too: `else => false` took `n.k IS NULL`, `n.k IN [1]`, `n:L` and
/// `[n.k][0]` for constants, which read null and wrote to the wrong nodes.
/// A pattern or a subquery may read any variable. A list comprehension that
/// reads its own variable counts as reading one, too.
pub fn containsVariableReference(root: ast.Expr) bool {
    return grouped_having.mentionsAnyName(root, null);
}

// Helper function to check if a node matches required labels
// #561: Optimized with pointer equality fast-path — labels from the same store often share
// string allocations, so ptr+len equality avoids byte-by-byte comparison in the common case
pub fn matchesLabels(node: *graph_store.Node, required_labels: []const []const u8) bool {
    for (required_labels) |required| {
        var found = false;
        for (node.labels) |label| {
            if (label.ptr == required.ptr and label.len == required.len) {
                found = true;
                break;
            }
            if (label.len == required.len and std.mem.eql(u8, required, label)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// SONNY-6335 (3): the record an inline property map is compared against,
/// for the FLE read policy (`fle_integration.readStoredString`).
pub const FleOwner = struct {
    kind: fle_integration.EntityKind,
    type_name: []const u8,
    id: u64,
    tenant: []const u8,
};

pub fn nodeOwner(node: anytype) FleOwner {
    return .{ .kind = .node, .type_name = if (node.labels.len > 0) node.labels[0] else "Unknown", .id = node.id, .tenant = node.tenant_id };
}

pub fn edgeOwner(edge: anytype) FleOwner {
    return .{ .kind = .edge, .type_name = edge.label, .id = edge.id, .tenant = edge.tenant_id };
}

// CANARY: REQ=REQ-SONNY-6335-INLINE-MAP-FLE; FEATURE="FieldLevelEncryption"; ASPECT=InlineMapReadsAsWhere; STATUS=TESTED; TEST=tests/test_sonny6335_fle_identity_and_indexes.zig; OWNER=security; UPDATED=2026-11-15
/// SONNY-6335 (3): a stored property as an inline property map
/// (`(n:L {p: v})`, `-[:R {p: v}]->`) compares it: a string through the same
/// FLE read policy as `WHERE n.p = v` (`n.p`'s member read), so the two agree.
/// They did not: the map compared the stored envelope, which matched for no
/// one, while WHERE matched the plaintext for a role that may read it. A role
/// without plaintext compares "[REDACTED]" (no match, nothing revealed); a
/// searchable field it may not search, or bytes that do not decrypt, are the
/// statement's error (42501, 58030), as in WHERE. Without FLE fields the
/// stored bytes, lock-free. What it decrypts is lent from the statement's
/// scratch arena.
pub fn storedValueForMatch(allocator: std.mem.Allocator, owner: FleOwner, key: []const u8, stored: graph_store.PropertyValue) !Value {
    return switch (stored) {
        .String => |s| .{ .Str = try fle_integration.readStoredString(value_utilities.lentAllocator(allocator), owner.kind, owner.type_name, key, s, owner.id, owner.tenant) },
        else => propertyValueToValue(stored),
    };
}

/// SONNY-6335 (3): does an inline property map anywhere in `pattern` name a
/// field FLE-encrypted in any type (`fle_integration.fieldEncryptedInAnyType`;
/// false at once without FLE fields)? The engine-direct reads
/// (`planned_read_runtime`, `node_scan_stream`) compare a map against the
/// stored bytes, the envelope of an encrypted value, which matched for no
/// one; they decline such a pattern, and the executor, which compares as
/// WHERE reads (`storedValueForMatch`), answers it.
pub fn patternMapsNameEncryptedField(pattern: ast.GraphPattern) bool {
    if (!fle_integration.hasEncryptedFields()) return false;
    for (pattern.chains) |chain| {
        if (chain.head) |head| if (propsNameEncryptedField(head.props)) return true;
        for (chain.hops) |hop| {
            if (propsNameEncryptedField(hop.left.props) or propsNameEncryptedField(hop.rel.props) or propsNameEncryptedField(hop.right.props)) return true;
        }
    }
    return false;
}

/// SONNY-6335 (3): `patternMapsNameEncryptedField` for one map.
pub fn propsNameEncryptedField(props: ?[]ast.Property) bool {
    for (props orelse return false) |prop| {
        if (fle_integration.fieldEncryptedInAnyType(prop.key)) return true;
    }
    return false;
}

// CANARY: REQ=REQ-AUDIT-NULL-PROPERTY-MATCH; FEATURE="PatternMatching"; ASPECT=NullInPropertyMap; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-24
/// Whether a stored property fits the value a pattern's property map gives:
/// `n.k = value` is True (ISO/IEC 39075:2024 16.3 SR 21 makes `{k: v}` that
/// condition). A null on either side makes it Unknown (19.3), so it matches
/// nothing; `valuesEqual`, which groups and deduplicates, finds two nulls
/// equal, and `{k: x}` with a null x wrote to the nodes that store a null.
pub fn mapValueMatches(stored: Value, expected: Value) bool {
    return stored != .Null and expected != .Null and valuesEqual(stored, expected);
}

/// Check if an edge's properties match the required property constraints from a RelPattern.
/// Returns true if all required properties exist and match, or if no properties are required.
// CANARY: REQ=REQ-SONNY-6296-REL-MAP-PARAMS; FEATURE="PatternMatching"; ASPECT=RelationshipMapParameters; STATUS=TESTED; TEST=tests/test_sonny6296_legacy_read_gaps.zig; OWNER=execution; UPDATED=2026-11-13
/// SONNY-6296 (2): the map's values are evaluated with the statement's query
/// parameters, so `-[:R {w: $p}]->` matches; they were evaluated with none, so
/// a parameter never matched. SONNY-6483 (4): a value
/// that cannot be evaluated fails the statement (ISO/IEC 39075 19.1 GR 1), as
/// on a node (`nodeMatchesProps`); it matched nothing. What it computes is
/// lent from the statement's scratch arena.
///
/// `env` binds what the pattern may read before it is matched: the
/// parameters, and the row a FOR, WITH or NEXT hands on (`{w: x.w}`).
pub fn matchesEdgeProperties(allocator: std.mem.Allocator, edge: graph_store.Edge, required_props: ?[]const ast.Property, env: Env) !bool {
    const props = required_props orelse return true;
    for (props) |prop| {
        const edge_prop_val = edge.properties.get(prop.key) orelse return false;
        const edge_val = try storedValueForMatch(allocator, edgeOwner(&edge), prop.key, edge_prop_val);
        const expected_val = try eval.evalExpr(value_utilities.lentAllocator(allocator), prop.value.*, env);
        if (!mapValueMatches(edge_val, expected_val)) return false;
    }
    return true;
}

// CANARY: REQ=REQ-AUDIT-QUANTIFIED-HOP-MAP; FEATURE="VariableLengthPaths"; ASPECT=RelationshipMap; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-24
/// Whether every relationship of a quantified hop's path has the hop's
/// property map: `-[:R*1..2 {w: 2}]->`. The single-hop-pattern executors read
/// the map nowhere, so a SET or a DELETE took every node in reach.
pub fn pathMatchesEdgeProperties(allocator: std.mem.Allocator, store: *graph_store.GraphStore, edge_ids: []const u64, props: ?[]const ast.Property, env: Env) !bool {
    if (props == null) return true;
    for (edge_ids) |id| {
        const edge = (try store.getEdgePtrHydratedChecked(id)) orelse return false;
        if (!try matchesEdgeProperties(allocator, edge.*, props, env)) return false;
    }
    return true;
}

// Helper to get expression name for WITH clause
pub fn getWithExpressionName(allocator: std.mem.Allocator, expr: ast.Expr) []const u8 {
    return switch (expr) {
        .Ident => |ident| ident.orig,
        .PropertyAccess => |prop| blk: {
            const combined = std.fmt.allocPrint(allocator, "{s}.{s}", .{ prop.object, prop.property }) catch "prop";
            break :blk combined;
        },
        .Call => |call| switch (call.callee.*) {
            .Ident => |ident| ident.orig,
            else => "expr",
        },
        else => "expr",
    };
}

/// Whether a property map of `pattern` reads a variable of `pattern` itself:
/// `(n)-[r]->(m {k: n.k})`. Its value is known only once that is bound.
pub fn propertiesReadPattern(pattern: ast.GraphPattern) bool {
    for (pattern.chains) |chain| {
        if (chain.head) |head| if (mapReadsPattern(pattern, head.props)) return true;
        for (chain.hops) |hop| for ([_]?[]ast.Property{ hop.left.props, hop.rel.props, hop.right.props }) |props| {
            if (mapReadsPattern(pattern, props)) return true;
        };
    }
    return false;
}

fn mapReadsPattern(pattern: ast.GraphPattern, props: ?[]ast.Property) bool {
    for (props orelse return false) |prop| if (readsPattern(pattern, prop.value.*, &.{})) return true;
    return false;
}

/// Whether `value` reads a variable `pattern` binds, other than `known`.
pub fn readsPattern(pattern: ast.GraphPattern, value: ast.Expr, known: []const []const u8) bool {
    for (pattern.chains) |chain| {
        if (chain.head) |head| if (readsUnknown(value, head.name, known)) return true;
        for (chain.hops) |hop| for ([_]?[]const u8{ hop.left.name, hop.rel.name, hop.right.name }) |name| {
            if (readsUnknown(value, name, known)) return true;
        };
    }
    return false;
}

fn readsUnknown(value: ast.Expr, name: ?[]const u8, known: []const []const u8) bool {
    const n = name orelse return false;
    for (known) |k| if (std.mem.eql(u8, k, n)) return false;
    return whereExprReferencesVar(value, n);
}

// CANARY: REQ=REQ-AUDIT-JOIN-PROPERTY-REFERENCES; FEATURE="PatternMatching"; ASPECT=InlinePropertyReadsVariable; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-24
pub const PatternAndWhere = struct { pattern: ast.GraphPattern, where: ?ast.Expr };

/// `pattern` with each property whose value reads one of its variables
/// (`(n)-[r]->(o {k: n.k})`) moved to `where`: a walk matches an element
/// before every variable is bound, and such a value was then skipped or read
/// as null. A property that reads only `known` variables, or the row the
/// pattern is joined to, stays in its map, where it narrows the walk from the
/// start. On a quantified hop the condition is on each relationship of the
/// list the hop binds. What it allocates is `arena`'s.
pub fn referencesInWhere(arena: std.mem.Allocator, pattern: ast.GraphPattern, where: ?ast.Expr, known: []const []const u8) !PatternAndWhere {
    var mover: PropertyMover = .{ .arena = arena, .pattern = pattern, .where = where, .known = known };
    const chains = try arena.dupe(ast.Chain, pattern.chains);
    for (chains) |*chain| {
        if (chain.head) |*head| if (chain.hops.len == 0) try mover.move(&head.name, &head.props, false);
        const hops = try arena.dupe(ast.Hop, chain.hops);
        for (hops, 0..) |*hop, k| {
            if (k == 0) try mover.move(&hop.left.name, &hop.left.props, false) else hop.left = hops[k - 1].right;
            try mover.move(&hop.rel.name, &hop.rel.props, hop.rel.min_len != null or hop.rel.max_len != null);
            try mover.move(&hop.right.name, &hop.right.props, false);
        }
        chain.hops = hops;
    }
    return .{ .pattern = .{ .chains = chains }, .where = mover.where };
}

const PropertyMover = struct {
    arena: std.mem.Allocator,
    pattern: ast.GraphPattern,
    where: ?ast.Expr,
    known: []const []const u8,
    named: usize = 0,

    /// An element gets a name no query can write when a condition needs one.
    fn move(self: *PropertyMover, name: *?[]const u8, props: *?[]ast.Property, quantified: bool) !void {
        const all = props.* orelse return;
        var kept: std.ArrayList(ast.Property) = .empty;
        for (all) |prop| {
            if (!readsPattern(self.pattern, prop.value.*, self.known)) {
                try kept.append(self.arena, prop);
                continue;
            }
            if (name.* == null) {
                name.* = try std.fmt.allocPrint(self.arena, "\x00prop:{d}", .{self.named});
                self.named += 1;
            }
            try self.require(if (quantified) try self.eachHas(name.*.?, prop) else try self.equals(name.*.?, prop));
        }
        props.* = kept.items;
    }

    fn node(self: *PropertyMover, e: ast.Expr) !*ast.Expr {
        const p = try self.arena.create(ast.Expr);
        p.* = e;
        return p;
    }

    fn ident(self: *PropertyMover, name: []const u8) !*ast.Expr {
        return self.node(.{ .Ident = .{ .orig = name, .cnf = name } });
    }

    /// `name.key = value`
    fn equals(self: *PropertyMover, name: []const u8, prop: ast.Property) !ast.Expr {
        const stored = try self.node(.{ .Member = .{ .target = try self.ident(name), .field = prop.key } });
        return .{ .Binary = .{ .op = .Eq, .left = stored, .right = prop.value } };
    }

    /// `size([s IN name WHERE s.key = value]) = size(name)`
    fn eachHas(self: *PropertyMover, name: []const u8, prop: ast.Property) !ast.Expr {
        const step = "\x00prop:step";
        const fitting = try self.node(.{ .ListComprehension = .{ .variable = step, .source = try self.ident(name), .filter = try self.node(try self.equals(step, prop)) } });
        return .{ .Binary = .{ .op = .Eq, .left = try self.sizeOf(fitting), .right = try self.sizeOf(try self.ident(name)) } };
    }

    fn sizeOf(self: *PropertyMover, list: *ast.Expr) !*ast.Expr {
        const args = try self.arena.alloc(*ast.Expr, 1);
        args[0] = list;
        return self.node(.{ .Call = .{ .callee = try self.ident("size"), .args = args } });
    }

    fn require(self: *PropertyMover, condition: ast.Expr) !void {
        self.where = if (self.where) |before|
            .{ .Binary = .{ .op = .And, .left = try self.node(before), .right = try self.node(condition) } }
        else
            condition;
    }
};

// E30/E31 Fix: Helper to check if an expression references a specific variable
// CANARY: REQ=REQ-GQL-OPTIONAL-WHERE-VAR-001; FEATURE="OptionalMatchWhereVar"; ASPECT=VarReference; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
pub fn whereExprReferencesVar(root: ast.Expr, var_name: []const u8) bool {
    return grouped_having.mentionsAnyName(root, &.{var_name});
}
