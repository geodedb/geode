const std = @import("std");
const temporal = @import("../temporal.zig");

// A very small AST subset sufficient for an initial pipeline.
pub const Program = struct { statements: []Statement };

pub const Statement = union(enum) {
    Query: Query,
    Union: UnionQuery,
    SessionSet: SessionSetStatement,
    SessionReset: SessionResetStatement,
    SessionClose,
    UseGraph: UseGraphStatement,
    StartTransaction: StartTransactionStatement,
    Commit,
    Rollback,
    // Simple DML prototype: INSERT VALUE <expr>
    InsertValue: struct { expr: Expr },
    // INSERT pattern syntax: INSERT (n:Label {props})
    Insert: InsertStatement,
    // Scan all inserted values (heap table prototype)
    ScanValues,
    // Graph mutations
    Create: CreateStatement,
    Delete: DeleteStatement,
    Merge: MergeStatement,
    // Procedure calls
    Call: CallStatement,
    // Index operations
    CreateIndex: CreateIndexStatement,
    DropIndex: DropIndexStatement,
    // Constraint operations
    CreateConstraint: CreateConstraintStatement,
    DropConstraint: DropConstraintStatement,
    Show: ShowStatement,
    // Backup operations
    Backup: BackupStatement,
    Restore: RestoreStatement,
    // Catalog operations
    CreateSchema: CreateSchemaStatement,
    DropSchema: DropSchemaStatement,
    CreateGraph: CreateGraphStatement,
    DropGraph: DropGraphStatement,
    CreateGraphType: CreateGraphTypeStatement,
    DropGraphType: DropGraphTypeStatement,
    // Geode extension: auth DDL
    CreateUser: CreateUserStatement,
    AlterUser: AlterUserStatement,
    DropUser: DropUserStatement,
    CreateRole: CreateRoleStatement,
    DropRole: DropRoleStatement,
    Grant: GrantStatement,
    Revoke: RevokeStatement,
    // Geode extension: GPS policy DDL
    CreatePolicy: CreatePolicyStatement,
    DropPolicy: DropPolicyStatement,
    AlterPolicy: AlterPolicyStatement,
    // CANARY: REQ=REQ-GPS-EXPLAIN-001; FEATURE="GPS EXPLAIN POLICY"; ASPECT=ASTVariant; STATUS=TESTED; TEST=tests/test_gps_explain_policy.zig; OWNER=security; UPDATED=2026-05-21
    ExplainPolicy: ExplainPolicyStatement,
    // Query introspection
    Explain: ExplainStatement,
    Profile: ProfileStatement,
    // FOR loop iteration
    For: ForStatement,
    // VALUES table constructor
    Values: ValuesStatement,
};

pub const Query = struct {
    let_bindings: []LetBinding = &.{}, // LET $var = expr bindings (before MATCH)
    inline_let_bindings: []LetBinding = &.{}, // LET var = expr bindings (after MATCH)
    optional_match: bool,
    match: GraphPattern,
    create_pattern: ?GraphPattern = null, // Support CREATE in queries
    where_clause: ?Expr,
    filter_clause: ?Expr = null, // FILTER clause (ISO/IEC 39075:2024)
    with_clause: ?WithClause,
    /// GAP-0082: CTEs defined via WITH [RECURSIVE] clause before the main query
    cte_list: ?CTEList = null,
    set_clauses: []SetClause = &.{},
    remove_clauses: []RemoveClause = &.{},
    delete_items: []DeleteItem = &.{},
    /// SONNY-3384: the query's DELETE is a DETACH DELETE.
    detach_delete: bool = false,
    group_by: ?GroupBy = null,
    having: ?Expr = null,
    // CANARY: REQ=REQ-SONNY-2698-GROUPING-STAGE; FEATURE="StageOwnedGrouping"; ASPECT=ParserRecords; STATUS=TESTED; TEST=tests/test_sonny2672_read_semantics_batch.zig; OWNER=parser; UPDATED=2026-11-12
    // SONNY-2698: `group_by` and `having` were written after the RETURN
    // items (a GROUP BY, or a WHERE after RETURN), so they are the RETURN's
    // even when the part has a WITH. ISO/IEC 39075:2024 14.11: a <group by
    // clause> is part of the <return statement body>. When false, a part
    // with a WITH gives them to the WITH (written between the WITH and the
    // RETURN, a Geode extension). The parser keeps one grouping per part and
    // refuses a second (`withStageGroupBy`, `returnStageGroupBy`).
    return_grouping: bool = false,
    ret: ReturnClause,
    order_by: ?OrderBy,
    limit: ?usize,
    offset: ?usize,
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,
    // Path variable assignment: MATCH path_var = pattern
    path_variable: ?[]const u8 = null,
    // Indicates this query is part of a WITH RECURSIVE CTE block (parser recognition only for now)
    // CANARY: REQ=REQ-GQL-079; FEATURE="RecursiveExecution"; ASPECT=ParserRecognition; STATUS=TESTED; TEST=TestCANARY_REQ_GQL_079_ParserRecognitionNegativeCycle|TestCANARY_REQ_GQL_079_ParserRecognition; OWNER=engine; UPDATED=2025-09-26
    has_recursive_cte: bool = false,
    // True when the WITH clause originated from an initial WITH (before MATCH),
    // signaling the semantic analyzer to use additive scope instead of clearing.
    is_initial_with: bool = false,
    // CALL clause for MATCH ... CALL pattern (e.g., MATCH (n) CALL algo.bfs.stream(n) YIELD ...)
    call_clause: ?CallClause = null,
    // Query chaining: supports CREATE ... WITH ... MATCH ... pattern
    // When WITH clause is present and followed by MATCH/CREATE, the next query is stored here
    // CANARY: REQ=REQ-GQL-CHAIN; FEATURE="Query Chaining via WITH"; ASPECT=AST; STATUS=TESTED; TEST=graph_algorithms; OWNER=parser; UPDATED=2025-10-10
    next_query: ?*Query = null,
    // FOR statement that follows WITH (for queries like WITH ... FOR ... RETURN)
    for_statement: ?*ForStatement = null,
    // Initial CALL subquery for CALL { ... } WITH ... RETURN pattern
    // When set, this subquery should be executed first and its results used as input to WITH/WHERE/RETURN
    initial_call_subquery: ?*Query = null,
    // GAP #57: MERGE statement within a query chain (e.g., WITH a MERGE (b:T) RETURN ...)
    merge_statement: ?*MergeStatement = null,
    // CANARY: REQ=REQ-SONNY-3139-WRITE-SHAPES; FEATURE="WriteShapeValidator"; ASPECT=ParserRecords; STATUS=TESTED; TEST=tests/test_sonny3139_write_shapes.zig; OWNER=parser; UPDATED=2026-09-27
    // SONNY-3139..3146: what the parser records for the write-shape validator
    // (execution/write_shape.zig). `with_clause` and `where_clause` keep their
    // meaning for every other reader; these say what they were built from.
    //
    // The WITH that starts the statement, before its MATCH, CREATE or
    // MERGE. `with_clause` holds it only when no WITH follows the MATCH (and
    // not at all before a MERGE), so it was lost.
    initial_with: ?WithClause = null,
    // The WHERE after that initial WITH (a MATCH's WHERE replaced it in
    // `where_clause`).
    initial_where: ?Expr = null,
    // With a WITH after the MATCH: the WHERE before it (on the pattern) and
    // the WHERE after it (on the WITH's rows). `where_clause` holds the two
    // joined by AND, which cannot be evaluated over either row.
    pre_with_where: ?Expr = null,
    with_where: ?Expr = null,
    // Set by `write_shape.chainedWriteAsOneQuery`: this part's WITH comes
    // BEFORE its CREATE or MERGE (MATCH ... WITH ... CREATE). A part the
    // parser built with a WITH and a CREATE or MERGE has the WITH after them.
    chained_write: bool = false,
    // A CREATE both before and after the DELETE (`... CREATE (a) DELETE q
    // CREATE (b)`): `create_pattern` holds both, and the validator refuses it.
    split_create: bool = false,
    // SONNY-3139 (reopened): the part starts with a SELECT projection
    // (`[WITH ...] SELECT ... MATCH ...`). `initial_with` does not hold it
    // (the SELECT replaced any WITH before it), so the write-shape allowlist
    // refuses a write after one.
    select_projection: bool = false,
    // SONNY-3184: a WHERE came after an OPTIONAL MATCH. `where_clause` holds
    // it joined with the MATCH's and it filters the whole row, not only the
    // optional part, so the write-shape allowlist refuses a write after one.
    optional_where: bool = false,
    // SONNY-3184, SONNY-6337: the MATCH and OPTIONAL MATCH clauses of the
    // part, in order: each owns `match.chains[previous end..end]` and the
    // WHERE written after it. `where_clause` keeps them all joined by AND for
    // every other reader; the OPTIONAL MATCH executor needs each one, since
    // an OPTIONAL MATCH's WHERE restricts its own match only. Empty when the
    // parser recorded none (no MATCH, or an `OPTIONAL { }` block first).
    match_clauses: []const MatchClause = &.{},
    // SONNY-3242 (round-3 review I2): where each SET clause in `set_clauses`
    // ends, when the part has more than one (`SET a.x = 1 SET a.y = a.x` is two
    // clauses, the second reading what the first wrote); empty for one clause
    // or none. Every value of one clause is evaluated against the bindings as
    // they stood before it, then its assignments apply (`SetClauseGroups`).
    set_clause_ends: []const usize = &.{},

    /// SONNY-2698: the GROUP BY the part's WITH applies, if any.
    pub fn withStageGroupBy(self: Query) ?GroupBy {
        if (self.with_clause == null or self.return_grouping) return null;
        return self.group_by;
    }

    /// The HAVING the part's WITH applies: its GROUP BY's.
    pub fn withStageHaving(self: Query) ?Expr {
        return if (self.withStageGroupBy() != null) self.having else null;
    }

    /// SONNY-2698: the GROUP BY the part's RETURN applies, if any.
    pub fn returnStageGroupBy(self: Query) ?GroupBy {
        return if (self.withStageGroupBy() == null) self.group_by else null;
    }

    /// The HAVING the part's RETURN applies: its GROUP BY's, or a WHERE
    /// after the RETURN (a HAVING with no GROUP BY, SONNY-2667).
    pub fn returnStageHaving(self: Query) ?Expr {
        return if (self.withStageGroupBy() == null) self.having else null;
    }
};

/// SONNY-3184: one MATCH or OPTIONAL MATCH clause of a query part
/// (`Query.match_clauses`): the chains up to `end` (from the previous
/// clause's end) and its own WHERE.
pub const MatchClause = struct {
    optional: bool,
    end: usize,
    where: ?Expr = null,
};

// CANARY: REQ=REQ-SONNY-3242-SET-SEMANTICS; FEATURE="SetClauseSemantics"; ASPECT=ClauseGroups; STATUS=TESTED; TEST=tests/test_sonny_write_allowlist_r4.zig; OWNER=parser; UPDATED=2026-09-28
/// SONNY-3242 (round-3 review I2): the SET clauses of a list, one clause at a
/// time. ISO GQL / openCypher: every right-hand side of one SET clause is
/// evaluated against the bindings as they stood before that clause, and the
/// assignments apply after, so `SET q.a = q.b, q.b = q.a` swaps; a later
/// clause sees what an earlier one wrote. `ends` is where each clause ends
/// (`Query.set_clause_ends`, `MergeStatement.on_create_ends`, ...); empty
/// means one clause. An end outside the list is ignored, so a list copied
/// without its ends is one clause, never an out-of-bounds slice.
pub const SetClauseGroups = struct {
    clauses: []const SetClause,
    ends: []const usize,
    start: usize = 0,
    index: usize = 0,

    pub fn init(clauses: []const SetClause, ends: []const usize) SetClauseGroups {
        return .{ .clauses = clauses, .ends = ends };
    }

    pub fn next(self: *SetClauseGroups) ?[]const SetClause {
        if (self.start >= self.clauses.len) return null;
        var end = self.clauses.len;
        while (self.index < self.ends.len) {
            const e = self.ends[self.index];
            self.index += 1;
            if (e > self.start and e <= self.clauses.len) {
                end = e;
                break;
            }
        }
        const group = self.clauses[self.start..end];
        self.start = end;
        return group;
    }
};

pub const UnionQuery = struct {
    pub const Part = struct { operation: SetOperation = .union_op, all: bool, distinct: bool, query: Query };
    first: Query,
    tails: []Part,
    order_by: ?*OrderBy = null,
    limit: ?u64 = null,
    offset: ?u64 = null,
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,
    /// ORDER BY and page clauses of parenthesised operand groups, innermost
    /// first.
    inner_windows: []const SetWindow = &.{},
};

/// ORDER BY and page clauses that apply to the rows of `first` and the first
/// `after_tails` tails, before the next tail is combined.
pub const SetWindow = struct {
    after_tails: usize = 0,
    order_by: ?*OrderBy = null,
    limit: ?u64 = null,
    offset: ?u64 = null,
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,

    pub fn isEmpty(self: SetWindow) bool {
        return self.order_by == null and self.limit == null and self.offset == null and
            self.limit_param == null and self.offset_param == null;
    }
};

pub const SetOperation = enum {
    union_op,
    intersect,
    except,
};

pub const Property = struct { key: []const u8, value: *Expr };

pub const NodePattern = struct {
    name: ?[]const u8,
    labels: [][]const u8,
    props: ?[]Property,
};

pub const RelDir = enum { right, left, undirected };

pub const RelPattern = struct {
    name: ?[]const u8,
    types: [][]const u8,
    props: ?[]Property,
    dir: RelDir,
    // Optional variable-length quantifier: *min..max
    // *      => min_len=0, max_len=null
    // *k     => min_len=k, max_len=k
    // *k..m  => min_len=k, max_len=m
    // *..m   => min_len=0, max_len=m
    // *k..   => min_len=k, max_len=null
    min_len: ?u32 = null,
    max_len: ?u32 = null,
};

pub const Hop = struct { left: NodePattern, rel: RelPattern, right: NodePattern };

// CANARY: REQ=REQ-GQL-PATH-MODES-001; FEATURE="GQL Path Mode Execution"; ASPECT=AST; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=parser; UPDATED=2026-01-08
/// Path mode specifiers per ISO/IEC 39075:2024
/// Controls path traversal semantics for variable-length paths
pub const PathMode = enum {
    /// Default - no restrictions on path traversal
    walk,
    /// TRAIL - edges cannot repeat (each edge visited at most once)
    trail,
    /// ACYCLIC - no repeated nodes allowed (no cycles)
    acyclic,
    /// SIMPLE - no repeated nodes except start/end may be same
    simple,
};

pub const Chain = struct {
    name: ?[]const u8 = null,
    hops: []Hop,
    // When a graph pattern chain contains only a single node pattern (no relationship hops),
    // the parser records that standalone node here so executors can perform a NodeScan.
    // For chains with one or more hops, this remains null and executors should ignore it.
    head: ?NodePattern = null,
    // Flag to indicate this is a shortestPath/allShortestPaths pattern
    // Set by parser when parsing shortestPath((pattern)) syntax
    is_shortest: bool = false,
    // CANARY: REQ=REQ-GQL-OPTIONAL-MATCH-001; FEATURE="OptionalMatchChain"; ASPECT=AST; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=parser; UPDATED=2025-12-22
    // Flag to indicate this chain is from an OPTIONAL MATCH clause
    // Optional chains should be treated as left outer joins during execution
    is_optional: bool = false,
    // CANARY: REQ=REQ-GQL-PATH-MODES-002; FEATURE="GQL Path Mode AST"; ASPECT=Chain; STATUS=TESTED; TEST=geodetestlab/specs/gql_pattern_matching_comprehensive.yml; OWNER=parser; UPDATED=2026-01-08
    // Path mode specifier for variable-length path traversal semantics
    path_mode: PathMode = .walk,
    // GAP-0514 P3: true only when the query SPELLED a path-mode keyword
    // (WALK/TRAIL/ACYCLIC/SIMPLE). Execution honors explicit modes; a bare
    // pattern keeps the engine's historical ACYCLIC default (ISO GQL's WALK
    // default cannot terminate on cyclic graphs with unbounded quantifiers).
    path_mode_explicit: bool = false,

    /// TRAIL, SIMPLE or ACYCLIC was written: the whole path is filtered.
    pub fn restrictsPaths(self: Chain) bool {
        return self.path_mode_explicit and self.path_mode != .walk and self.hops.len > 0;
    }
};

pub const GraphPattern = struct { chains: []Chain };

pub const ReturnItem = struct {
    expr: Expr,
    alias: ?[]const u8,

    /// The name a WITH item binds for what follows: its alias, else the
    /// variable, the property, or the function it calls, so that a later
    /// clause can write it. A RETURN names its result columns otherwise
    /// (`result_utils.generateUniqueColumnNames`).
    pub fn boundName(item: ReturnItem) []const u8 {
        return item.alias orelse exprName(item.expr);
    }

    pub fn exprName(expr: Expr) []const u8 {
        return switch (expr) {
            .Ident => |ident| ident.orig,
            .PropertyAccess => |prop| prop.property,
            .Member => |mem| mem.field,
            .Call => |call| if (call.callee.* == .Ident) call.callee.Ident.orig else "expr",
            else => "expr",
        };
    }
};

pub const ReturnClause = struct { items: []ReturnItem, distinct: bool };

pub const WithClause = struct {
    items: []ReturnItem,
    distinct: bool = false,
    order_by: ?*OrderBy = null,
    limit: ?u64 = null,
    offset: ?u64 = null,
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,
};

/// GAP-0082: Common Table Expression (CTE) for WITH [RECURSIVE] clauses
/// CANARY: REQ=REQ-GQL-CTE-001; FEATURE="CommonTableExpression"; ASPECT=AST; STATUS=TESTED; TEST=geodetestlab/specs/recursive_and_cte.yml; OWNER=parser; UPDATED=2026-01-10
pub const CommonTableExpression = struct {
    name: []const u8,
    is_recursive: bool,
    /// Column names if explicitly specified: WITH cte_name(col1, col2) AS (...)
    column_names: ?[]const []const u8 = null,
    /// The CTE body - either a simple query or a union for recursive
    body: CTEBody,

    pub const CTEBody = union(enum) {
        /// Simple query: WITH cte AS (SELECT ...)
        simple: *Query,
        /// Recursive query: WITH RECURSIVE cte AS (anchor UNION [ALL] recursive)
        recursive: RecursiveCTE,
    };

    pub const RecursiveCTE = struct {
        anchor: *Query,
        recursive_term: *Query,
        union_all: bool, // true for UNION ALL, false for UNION
    };
};

/// GAP-0082: CTEList holds all CTEs defined in a WITH clause
pub const CTEList = struct {
    ctes: []CommonTableExpression,
    /// Whether any CTE in the list is recursive (for easy checking)
    has_recursive: bool,
};

pub const LetBinding = struct { variable: []const u8, value: Expr };

pub const GroupBy = struct { keys: []Expr };

pub const OrderBy = struct {
    pub const NullsPolicy = enum { default, first, last };
    pub const OrderKey = struct { expr: Expr, desc: bool, nulls: NullsPolicy = .default };
    keys: []OrderKey,
};

// Identifier with canonical name form for case-insensitive matching
pub const IdentRepr = struct {
    orig: []const u8, // Original identifier as written
    cnf: []const u8, // Canonical name form (uppercase)
};

pub const Expr = union(enum) {
    Ident: IdentRepr,
    String: []const u8,
    Int: i64,
    // Fixed-point decimal literal: coeff * 10^-scale
    Decimal: struct { coeff: i128, scale: u8 },
    Bool: bool,
    Null,
    Date: struct { raw: []const u8, parsed: temporal.Date },
    DateTime: struct { raw: []const u8, parsed: temporal.DateTime },
    Time: struct { raw: []const u8, parsed: temporal.Time },
    LocalDateTime: struct { raw: []const u8, parsed: temporal.DateTime },
    List: []*Expr,
    // New type constructor literals
    SmallIntLit: i16,
    BigIntLit: i64,
    RealLit: f32,
    DoubleLit: f64,
    CharLit: struct { text: []const u8, n: u16 },
    VarcharLit: struct { text: []const u8, n: u16 },
    TextLit: []const u8,
    ByteaLit: []const u8,
    JsonLit: []const u8,
    JsonbLit: []const u8,
    XmlLit: []const u8,
    UrlLit: []const u8,
    DomainLit: []const u8,
    UuidLit: []const u8,
    EnumLit: struct { type_name: []const u8, value: []const u8 },
    ArrayLit: []*Expr,
    BitLit: []const u8,
    VarBitLit: []const u8,
    Member: struct { target: *Expr, field: []const u8 },
    PropertyAccess: struct { object: []const u8, property: []const u8 }, // n.name syntax
    Index: struct { target: *Expr, index: *Expr },
    // CANARY: REQ=REQ-GQL-SLICE-001; FEATURE="ListSlicing"; ASPECT=ASTNode; STATUS=TESTED; TEST=geodetestlab/specs/gql_expressions_comprehensive.yml; OWNER=parser; UPDATED=2025-12-24
    Slice: struct { target: *Expr, start: ?*Expr, end: ?*Expr },
    // CANARY: REQ=REQ-GQL-SET-QUANTIFIER-002; FEATURE="AggregateSetQuantifier"; ASPECT=ASTNode; STATUS=TESTED; TEST=tests/test_bug731_aggregates_vectors.zig; OWNER=parser; UPDATED=2026-07-31
    // ISO/IEC 39075:2024 <general set function> ::= <computational operation>
    // <left paren> [ <set quantifier> ] <value expression> <right paren>, so
    // DISTINCT is legal on EVERY aggregate — carried here as a flag rather than
    // by synthesizing more `xxxDistinct` callee names.
    Call: struct { callee: *Expr, args: []*Expr, distinct: bool = false },
    Unary: struct { op: UnaryOp, expr: *Expr },
    Binary: struct { op: BinOp, left: *Expr, right: *Expr },
    In: struct { value: *Expr, set: []*Expr },
    InSubquery: struct { value: *Expr, subquery: *Query },
    // CANARY: REQ=REQ-GQL-IN-EXPR-001; FEATURE="InOperator"; ASPECT=ListExpression; STATUS=TESTED; TEST=geodetestlab/specs/gql_expressions_comprehensive.yml; OWNER=parser; UPDATED=2025-12-27
    // IN with list expression (e.g., 'Person' IN labels(n))
    InListExpr: struct { value: *Expr, list_expr: *Expr },
    IsNull: struct { target: *Expr, negated: bool },
    IsUnknown: struct { target: *Expr, negated: bool },
    // String predicates
    StartsWith: struct { value: *Expr, prefix: *Expr },
    EndsWith: struct { value: *Expr, suffix: *Expr },
    Contains: struct { value: *Expr, needle: *Expr },
    NotIn: struct { value: *Expr, set: []*Expr },
    NotInSubquery: struct { value: *Expr, subquery: *Query },
    // CANARY: REQ=REQ-GQL-IN-EXPR-002; FEATURE="NotInOperator"; ASPECT=ListExpression; STATUS=TESTED; TEST=geodetestlab/specs/gql_expressions_comprehensive.yml; OWNER=parser; UPDATED=2025-12-27
    // NOT IN with list expression
    NotInListExpr: struct { value: *Expr, list_expr: *Expr },
    // CASE expression
    Case: struct { operand: ?*Expr, whens: []CaseWhen, else_expr: ?*Expr },
    // Parameter reference: $name
    Param: []const u8,
    Map: []Property,
    PatternComp: struct { pattern: *GraphPattern, where: ?*Expr, map: *Expr, alias: ?[]const u8 = null },
    // EXISTS predicate with subquery pattern
    // CANARY: REQ=REQ-GQL-EXISTS-002; FEATURE="ExistsSubquery"; ASPECT=WhereClause; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=parser; UPDATED=2025-12-27
    Exists: struct { pattern: *GraphPattern, where: ?*Expr = null },
    // Label test: n:Label (checks if node has label)
    HasLabel: struct { node: []const u8, label: []const u8 },
    // Path finding functions and pattern comprehensions
    ShortestPath: struct { pattern: *GraphPattern, all: bool },
    // CANARY: REQ=REQ-GQL-COUNT-SUBQUERY-001; FEATURE="CountSubquery"; ASPECT=WhereClause; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=parser; UPDATED=2025-12-28
    PatternCount: struct { pattern: *GraphPattern, where: ?*Expr = null },
    // Map projection: n {.name, .age} - projects specified properties from an object
    MapProjection: struct { source: *Expr, fields: [][]const u8 },
    // CANARY: REQ=REQ-GQL-089; FEATURE="ListComprehension"; ASPECT=AST; STATUS=TESTED; TEST=geodetestlab/specs/gql_expressions_comprehensive.ymlEMENTED; OWNER=parser; UPDATED=2025-12-23
    // List comprehension with optional filter and map: [x IN list WHERE cond | x.name]
    // or all(x IN list WHERE condition)
    ListComprehension: struct {
        variable: []const u8,
        source: *Expr,
        filter: ?*Expr,
        // CANARY: REQ=REQ-LIST-COMP-MAP-001; FEATURE="ListComprehension"; ASPECT=MapExpression; STATUS=TESTED; TEST=geodetestlab/specs/gql_expressions_comprehensive.yml; OWNER=parser; UPDATED=2025-12-23
        // Map expression after |, e.g., [x IN list | x.name] - if null, returns the variable itself
        map: ?*Expr = null,
    },
};

pub const BinOp = enum { And, Or, Xor, Eq, Ne, Lt, Le, Gt, Ge, Add, Sub, Mul, Div, Mod, Power, Concat, RegexMatch, RegexNotMatch };
pub const UnaryOp = enum { Not, Neg, Pos };

pub const CaseWhen = struct { when: *Expr, then_expr: *Expr };

// Graph mutation statements
pub const CreateStatement = struct {
    pattern: GraphPattern,
    return_clause: ?ReturnClause = null,
};

pub const InsertStatement = struct {
    pattern: GraphPattern,
    return_clause: ?ReturnClause = null,
};

pub const DeleteStatement = struct {
    match_clause: ?GraphPattern = null,
    where_clause: ?Expr = null,
    detach: bool = false,
    items: []DeleteItem,
    return_clause: ?ReturnClause = null,
};

pub const DeleteItem = union(enum) {
    Variable: []const u8,
    Node: []const u8,
    Relationship: []const u8,
};

pub const MergeStatement = struct {
    pattern: GraphPattern,
    on_create: []SetClause = &.{},
    on_match: []SetClause = &.{},
    // True when the user wrote a bare `SET` after MERGE (applies on both
    // create and match paths, GAP #59). The parser also duplicates the
    // clauses into `on_create` and `on_match` for slow-path consumers, so
    // `on_create == on_match` by construction when this is true.
    // Bulk fast path uses this to recognise a write-on-both-branches MERGE
    // that would otherwise be rejected by the `on_match.len != 0` guard.
    set_is_bare: bool = false,
    return_clause: ?ReturnClause = null,
    // SONNY-3242 (round-3 review I2): where each SET clause in `on_create` and
    // `on_match` ends, when there is more than one (`ON CREATE SET z.a = 1
    // SET z.b = z.a`: the bare SET is a clause after the ON CREATE SET);
    // empty for one clause or none (`SetClauseGroups`).
    on_create_ends: []const usize = &.{},
    on_match_ends: []const usize = &.{},
    // SONNY-3320: the index in `pattern.chains` of the first chain of the
    // last MERGE clause, when the statement chains more than one
    // (`MERGE (a) MERGE (b) ON CREATE SET ...`): the ON CREATE / ON MATCH
    // actions belong to that clause, and fire as it created or matched its
    // pattern. Null for a single MERGE clause (the whole pattern).
    last_clause_start: ?usize = null,
};

pub const CallProcedure = struct {
    procedure: Expr, // Function call expression: db.labels()
    yield_items: ?[]ReturnItem = null, // YIELD clause items
    // SONNY-6460: the FILTER statements after the call (ISO/IEC 39075:2024
    // 14.6), their conditions ANDed; a row is kept only when it is True. A
    // pointer: an inline Expr grew every Query and parseQuery frame.
    filter: ?*const Expr = null,
    return_clause: ?ReturnClause = null, // Optional RETURN clause
    // SONNY-6596: the RETURN's GROUP BY and HAVING (ISO/IEC 39075:2024
    // 14.11: the <group by clause> is part of the <return statement body>).
    group_by: ?GroupBy = null,
    having: ?*const Expr = null,
    order_by: ?OrderBy = null, // ORDER BY clause
    limit: ?usize = null, // LIMIT clause
    offset: ?usize = null, // OFFSET clause
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,
};

pub const CallSubquery = struct {
    statement: *Statement, // The statement inside CALL { ... } (can be Query, Call, Create, etc.)
    imported_vars: ?[][]const u8 = null, // Variables imported from outer scope
    return_clause: ?ReturnClause = null, // Optional RETURN clause after subquery
};

pub const CallStatement = union(enum) {
    Procedure: CallProcedure,
    Subquery: CallSubquery,
};

// CallClause for use within MATCH queries (MATCH ... CALL ... YIELD)
pub const CallClause = struct {
    procedure: Expr, // Function call expression: algo.bfs.stream(node)
    yield_items: ?[]ReturnItem = null, // YIELD clause items (required for MATCH+CALL)
    // SONNY-6460: the FILTER statements after the call, as `CallProcedure.filter`.
    filter: ?*const Expr = null,
};

pub const SetClause = union(enum) {
    Property: struct { target: PropertyAccess, value: Expr },
    Labels: struct { node: []const u8, labels: [][]const u8 },
    AllProperties: struct { node: []const u8, properties: Expr }, // SET n = {prop1: val1, prop2: val2}
};

pub const RemoveClause = union(enum) {
    Property: PropertyAccess,
    Labels: struct { node: []const u8, labels: [][]const u8 },
};

pub const PropertyAccess = struct {
    object: []const u8,
    property: []const u8,
};

pub const SessionSetStatement = struct {
    clause_type: SessionSetClauseType,
};

pub const SessionSetClauseType = union(enum) {
    Schema: SchemaReference,
    Graph: GraphClause,
    TimeZone: TimeZoneClause,
    Parameter: ParameterClause,
};

pub const SchemaReference = struct {
    name: []const u8,
};

pub const GraphClause = struct {
    property_graph: bool = true, // [PROPERTY] GRAPH
    expression: []const u8, // graph expression or reference
};

pub const TimeZoneClause = struct {
    value: []const u8, // time zone string value
};

pub const ParameterClause = union(enum) {
    GraphParam: GraphParameterClause,
    BindingTableParam: BindingTableParameterClause,
    ValueParam: ValueParameterClause,
};

pub const GraphParameterClause = struct {
    property_graph: bool = true, // [PROPERTY] GRAPH
    parameter_name: SessionParameterName,
    initializer: ?[]const u8 = null, // typed graph initializer
};

pub const BindingTableParameterClause = struct {
    parameter_name: SessionParameterName,
    initializer: ?[]const u8 = null, // typed binding table initializer
};

pub const ValueParameterClause = struct {
    parameter_name: SessionParameterName,
    initializer: ?[]const u8 = null, // typed value initializer
};

pub const SessionParameterName = struct {
    if_not_exists: bool = false,
    specification: []const u8, // parameter specification
};

/// SONNY-6727: the callee name the parser gives CURRENT_GRAPH and
/// CURRENT_PROPERTY_GRAPH when they are value expressions; the evaluator
/// answers it with the session's graph name. The `__` prefix keeps it out of the user-callable function namespace.
pub const session_graph_value_fn = "__current_graph";
/// What a pattern comprehension without `|` returns. The parser's own uses
/// are this very slice.
pub const pattern_target_name: []const u8 = "__pattern_target__";

pub const SessionResetStatement = struct {
    arguments: ?SessionResetArguments = null,
};

pub const SessionResetArguments = union(enum) {
    All: SessionResetAllType,
    Schema,
    Graph: bool, // true if PROPERTY GRAPH, false if just GRAPH
    TimeZone,
    Parameter: []const u8, // parameter specification
};

pub const SessionResetAllType = enum {
    Parameters, // ALL PARAMETERS
    Characteristics, // ALL CHARACTERISTICS
};

pub const UseGraphStatement = struct {
    graph_name: []const u8, // e.g., "my_graph"
};

// Transaction control statements
pub const StartTransactionStatement = struct {
    body: ?[]Statement = null, // Optional body for START TRANSACTION { statements }
};

// Index operation statements
pub const CreateIndexStatement = struct {
    name: ?[]const u8 = null, // Optional - auto-generated from label+properties if omitted
    unique: bool = false,
    index_type: IndexType = .btree,
    label: []const u8,
    properties: [][]const u8,
    if_not_exists: bool = false,
    // GAP-0918: `metric` captured from the WITH (...) parameter list so the
    // executor can validate it for vector/HNSW indexes (other parameters are
    // still accepted and ignored).
    metric: ?[]const u8 = null,
    // SONNY-7103: `dimension` from the WITH (...) list of a vector index: the
    // embedding dimension pinned at creation (the executor validates it).
    dimension: ?i64 = null,
};

pub const CreateConstraintStatement = struct {
    name: []const u8,
    constraint_type: ConstraintType,
    label: []const u8,
    properties: [][]const u8,
    if_not_exists: bool = false,
};

pub const ConstraintType = enum {
    unique, // IS UNIQUE
    node_key, // IS NODE KEY
    not_null, // IS NOT NULL
    exists, // EXISTS (prop) - legacy syntax
};

pub const DropIndexStatement = struct {
    name: []const u8,
    if_exists: bool = false,
};

pub const DropConstraintStatement = struct {
    name: []const u8,
    if_exists: bool = false,
};

pub const ShowStatement = struct {
    show_type: ShowType,
    /// Optional target for SHOW PERMISSIONS / SHOW GRANTS FOR <username>; null otherwise.
    target: ?[]const u8 = null,
};

pub const ShowType = enum {
    indexes,
    constraints,
    tables,
    graphs,
    procedures,
    functions,
    users,
    roles,
    permissions,
    version,
    capabilities,
    policies,
    // CANARY: REQ=REQ-GPS-DDL-004; FEATURE="GPS SHOW GRANTS FOR"; ASPECT=ShowTypeGrantsFor; STATUS=TESTED; TEST=tests/test_gps_show_grants_for.zig; OWNER=security; UPDATED=2026-05-21
    /// SHOW GRANTS [FOR <username>]: ShowStatement.target holds the username,
    /// null for the current user (SONNY-1333).
    grants_for,
    // CANARY: REQ=REQ-DIST-SHOW-CLUSTER-STATUS; FEATURE="SHOW CLUSTER STATUS"; ASPECT=ShowTypeClusterStatus; STATUS=TESTED; TEST=tests/test_show_cluster_status.zig; OWNER=distributed; UPDATED=2026-05-26
    /// SHOW CLUSTER STATUS: returns one row per cluster member (node_id,
    /// role, term, leader_id, endpoint, last_contact_ms).  In standalone mode
    /// (no ClusterCoordinator wired), returns one row for this node with
    /// role=standalone.
    cluster_status,
};

pub const IndexType = enum {
    btree,
    hash,
    fulltext,
    spatial,
    vector,
    // Advanced type indexes
    vector_f32,
    spatial_geographic,
    network_cidr,
    signature_crypto,
    interval_tree,
    jsonb_inverted,
    domain_trie,
};

// Backup and restore statements
pub const BackupStatement = struct {
    path: []const u8,
    incremental: bool = false,
    compressed: bool = false,
    encrypted: bool = false,
    encryption_key: ?[]const u8 = null,
};

pub const RestoreStatement = struct {
    path: []const u8,
    timestamp: ?[]const u8 = null,
    verify_only: bool = false,
};

// Catalog operation statements
pub const CreateSchemaStatement = struct {
    name: []const u8,
    if_not_exists: bool = false,
};

pub const DropSchemaStatement = struct {
    name: []const u8,
    if_exists: bool = false,
};

pub const CreateGraphStatement = struct {
    name: []const u8,
    if_not_exists: bool = false,
    or_replace: bool = false,
    property_graph: bool = true, // GQL property graphs are default
    typed_spec: ?[]const u8 = null, // TYPED type_name
    like_source: ?[]const u8 = null, // LIKE source_graph
    copy_source: ?[]const u8 = null, // AS COPY OF source_graph
};

pub const DropGraphStatement = struct {
    name: []const u8,
    if_exists: bool = false,
    property_graph: bool = true, // GQL property graphs are default
};

// Field-Level Encryption AST Extensions
// CANARY: REQ=REQ-FLE-AST-001; FEATURE="FieldLevelEncryption"; ASPECT=AST; STATUS=TESTED; TEST=tests/test_sonny6321_tde_fle_cases.zig; OWNER=security; UPDATED=2026-11-12

/// Field annotation for FLE (e.g., @encrypted, @searchable)
pub const FieldAnnotation = struct {
    name: []const u8, // Annotation name (e.g., "encrypted", "searchable")
    text: []const u8, // Full annotation text with parameters
};

/// Field definition within a graph type
pub const FieldDefinition = struct {
    name: []const u8,
    type_name: []const u8, // e.g., "STRING", "INT", "UUID"
    nullable: bool = true,
    primary_key: bool = false,
    annotations: []FieldAnnotation = &.{}, // FLE annotations
};

pub const CreateGraphTypeStatement = struct {
    name: []const u8,
    if_not_exists: bool = false,
    or_replace: bool = false,
    property_graph: bool = true, // GQL property graphs are default
    type_definition: []const u8, // The graph type definition (e.g., "{ }") - DEPRECATED, use fields
    fields: []FieldDefinition = &.{}, // Parsed field definitions (NEW for FLE)
    like_source: ?[]const u8 = null, // LIKE source_graph
    copy_source: ?[]const u8 = null, // AS COPY OF source_type
};

pub const DropGraphTypeStatement = struct {
    name: []const u8,
    if_exists: bool = false,
    property_graph: bool = true, // GQL property graphs are default
};

// ---------------------------------------------------------------------------
// Geode extension: auth DDL (not part of ISO/IEC 39075:2024).
// Parsed via soft keywords; executed by src/execution/admin_ddl.zig which maps
// each variant onto an existing geode.auth.* procedure handler.
// ---------------------------------------------------------------------------

pub const CreateUserStatement = struct {
    name: []const u8,
    password: []const u8,
    email: ?[]const u8 = null,
    role: ?[]const u8 = null,
};

pub const AlterUserAction = union(enum) {
    set_password: []const u8,
    set_role: []const u8,
    // #832: ALTER USER <name> SET ATTRIBUTE <key> = <value>
    // ABAC policy evaluation reads these attributes from the user record.
    // Without this surface ABAC was unreachable from auth DDL.
    set_attribute: struct { key: []const u8, value: []const u8 },
    remove_attribute: []const u8,
    enable,
    disable,
};

pub const AlterUserStatement = struct {
    name: []const u8,
    action: AlterUserAction,
};

pub const DropUserStatement = struct {
    name: []const u8,
    if_exists: bool = false,
};

pub const CreateRoleStatement = struct {
    name: []const u8,
    description: ?[]const u8 = null,
};

pub const DropRoleStatement = struct {
    name: []const u8,
    if_exists: bool = false,
};

pub const GrantPrivilege = enum { read, write, schema, all };

pub const GrantSubject = union(enum) {
    role: []const u8, // GRANT ROLE <name> TO <user>
    privilege: GrantPrivilege, // GRANT READ|WRITE|SCHEMA|ALL [ON GRAPH g] TO <user>
};

pub const GrantStatement = struct {
    subject: GrantSubject,
    on_graph: ?[]const u8 = null, // only meaningful for privilege form
    grantee: []const u8, // username
};

pub const RevokeStatement = struct {
    privilege: GrantPrivilege, // REVOKE only supports the privilege form
    on_graph: ?[]const u8 = null,
    grantee: []const u8,
};

pub fn grantPrivilegeName(p: GrantPrivilege) []const u8 {
    return switch (p) {
        .read => "READ",
        .write => "WRITE",
        .schema => "SCHEMA",
        .all => "ALL",
    };
}

// ---------------------------------------------------------------------------
// Geode extension: GPS policy DDL (Phase 4+).
// CREATE POLICY, DROP POLICY, SHOW POLICIES.
// Parsed via soft keywords; executed by src/execution/admin_ddl.zig (Phase 5).
// ---------------------------------------------------------------------------

/// Actions that can appear in a CREATE POLICY ... FOR <ActionList>.
/// Mirrors policy_catalog.Action — kept in sync manually.
// CANARY: REQ=REQ-GPS-DDL-001; FEATURE="GPS Policy DDL"; ASPECT=ASTAction; STATUS=TESTED; TEST=tests/test_gps_policy_ddl_parser.zig; OWNER=security; UPDATED=2026-05-20
pub const PolicyAction = enum {
    read,
    write,
    match_,
    create,
    update,
    delete,
    schema,
};

/// AST node for: CREATE POLICY <name> ON GRAPH (<graph> | "*") FOR <ActionList>
/// Phase 4 only — TO ROLE, USING, WITH CHECK clauses are parsed-and-discarded.
// CANARY: REQ=REQ-GPS-DDL-001; FEATURE="GPS Policy DDL"; ASPECT=CreatePolicyAST; STATUS=TESTED; TEST=tests/test_gps_policy_ddl_parser.zig; OWNER=security; UPDATED=2026-05-20
pub const CreatePolicyStatement = struct {
    name: []const u8,
    /// "*" means all graphs (global scope).
    scope_graph: []const u8,
    actions: []const PolicyAction,
    /// Raw text of the `USING <expr>` clause captured from the source.
    /// Null = no USING clause → unconditional ("true") policy.
    /// CANARY: REQ=REQ-GPS-EXPR-002; FEATURE="GPS Policy Expression"; ASPECT=CreatePolicyExpressionSource; STATUS=TESTED; TEST=geode-test-harness/geodetestlab-cli/specs/gps_phase6_abac_migration.yml; OWNER=security; UPDATED=2026-05-21
    expression_source: ?[]const u8 = null,
};

/// AST node for: DROP POLICY [IF EXISTS] <name>
// CANARY: REQ=REQ-GPS-DDL-001; FEATURE="GPS Policy DDL"; ASPECT=DropPolicyAST; STATUS=TESTED; TEST=tests/test_gps_policy_ddl_parser.zig; OWNER=security; UPDATED=2026-05-20
pub const DropPolicyStatement = struct {
    name: []const u8,
    if_exists: bool = false,
};

/// AST node for: ALTER POLICY <name> SET ENABLED true|false
///            or ALTER POLICY <name> RENAME TO <new_name>
/// Enable/disable and rename are durable (GAP-0858); expression-source update
/// is still done via DROP + CREATE.
// CANARY: REQ=REQ-GPS-DDL-003; FEATURE="GPS ALTER POLICY DDL"; ASPECT=AlterPolicyAST; STATUS=TESTED; TEST=tests/test_gps_alter_policy.zig; OWNER=security; UPDATED=2026-06-09
pub const AlterPolicyStatement = struct {
    name: []const u8,
    set_enabled: ?bool = null,
    // GAP-0858: ALTER POLICY <name> RENAME TO <new_name>. Null when the
    // statement only toggles ENABLED.
    rename_to: ?[]const u8 = null,
};

// Query introspection statements
pub const ExplainStatement = struct {
    query: *Statement, // The query to explain (wrapped in a heap-allocated Statement)
};

// CANARY: REQ=REQ-GPS-EXPLAIN-001; FEATURE="GPS EXPLAIN POLICY"; ASPECT=ASTType; STATUS=TESTED; TEST=tests/test_gps_explain_policy.zig; OWNER=security; UPDATED=2026-05-21
// EXPLAIN POLICY FOR <inner_query>
// Classifies the top-level action of the inner query and calls gps.decide() once,
// returning the GPS decision the current principal would receive.
pub const ExplainPolicyStatement = struct {
    inner: *Statement, // the parsed inner statement (reuses existing parse tree)
};

pub const ProfileStatement = struct {
    query: *Statement, // The query to profile (wrapped in a heap-allocated Statement)
};

// FOR loop iteration statement
// Syntax: FOR item IN list_expr [WITH ORDINALITY var | WITH OFFSET var]
//         ( RETURN ... | <body statement> )
//
// Per ISO/IEC 39075:2024 FOR is a <primitive query statement>: a
// <data-modifying statement> may follow the header and the result statement
// (RETURN) is OPTIONAL. `return_clause` carries the inline projection form;
// `body` carries the composed continuation (CREATE / MERGE / MATCH ... SET).
// Exactly one of the two is non-null. (geode#876)
// CANARY: REQ=REQ-GQL-FOR-WRITE-BODY-876; FEATURE="ForStatement"; ASPECT=AST; STATUS=TESTED; TEST=tests/test_for_write_body.zig; OWNER=parser; UPDATED=2026-08-29
pub const ForStatement = struct {
    variable: []const u8, // The iteration variable name
    collection: Expr, // The collection to iterate over
    ordinality_var: ?[]const u8 = null, // WITH ORDINALITY variable name (1-based)
    offset_var: ?[]const u8 = null, // WITH OFFSET variable name (0-based)
    steps: []const ForStep = &.{}, // The FILTER and LET statements right after the header
    return_clause: ?ReturnClause = null, // RETURN clause for each iteration (null when `body` is set)
    body: ?*Query = null, // Composed continuation executed once per element
    // FOR headers that follow this one before the RETURN
    // (`FOR x IN a FOR y IN x RETURN ...`): each extends every row of the
    // one before it.
    nested: []const ForLoop = &.{},
    // GROUP BY of the RETURN. The RETURN aggregates over every row of the
    // loops (ISO/IEC 39075 FOR extends the working table; RETURN projects it).
    group_by: ?GroupBy = null,
    order_by: ?OrderBy = null,
    limit: ?usize = null,
    offset: ?usize = null,
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,
};

/// One `FOR <variable> IN <collection> [WITH ORDINALITY v | WITH OFFSET v]`
/// header nested after a ForStatement's own.
pub const ForLoop = struct {
    variable: []const u8,
    collection: Expr,
    ordinality_var: ?[]const u8 = null,
    offset_var: ?[]const u8 = null,
    steps: []const ForStep = &.{},
};

/// A FILTER (ISO/IEC 39075:2024 14.6), one LET definition (14.7) or an ORDER BY
/// and page statement (14.9) after a FOR header, over the rows the header made,
/// in the order written.
pub const ForStep = union(enum) {
    filter: Expr,
    let: LetBinding,
    page: ForPage,

    /// Its expression; a page has keys instead.
    pub fn condition(self: *const ForStep) ?*const Expr {
        return switch (self.*) {
            .filter => |*e| e,
            .let => |*b| &b.value,
            .page => null,
        };
    }

    pub fn keys(self: *const ForStep) []const OrderBy.OrderKey {
        return switch (self.*) {
            .page => |*p| if (p.order_by) |ob| ob.keys else &.{},
            else => &.{},
        };
    }
};

/// `ORDER BY <keys> [OFFSET n] [LIMIT n]`, or a page alone, over every row
/// the FORs before it made.
pub const ForPage = struct {
    order_by: ?OrderBy = null,
    limit: ?usize = null,
    offset: ?usize = null,
    limit_param: ?[]const u8 = null,
    offset_param: ?[]const u8 = null,
};

pub const ValuesStatement = struct {
    rows: [][]Expr, // Each row is a list of expressions: VALUES (expr1, expr2), (expr3, expr4)
    column_names: [][]const u8, // Column names from AS (col1, col2, ...)
    next_statement: ?*Statement = null, // Continuation: MATCH, RETURN, etc.
};
