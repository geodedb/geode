# Check an index before serving a new collection

Account owners need to know whether a search will work on the intended
collection. Check readiness with the same graph, tenant and user permissions
that will serve the search. A different user may see a different result.
The procedures below read the current collection without activating it.

## First check

1. Finish ingestion and wait for index work to settle. A schema administrator
   can check [index progress](INDEX_MAINTENANCE_AND_BULK_INGEST.md#checking-progress).
   After a restart the first full-text read opens the persisted segments.
   If the vector index is cold, the administrator can use the existing
   `CALL geode.vector.generations('vectors')` lifecycle command before checking it.
2. Choose a representative search whose expected answer includes an authorized
   document. Use synthetic terms in operational records.
3. Run both checks on the graph selected for the session. Replace `default`,
   `Doc`, the index names, vector dimension and metric with the deployed values.

```sql
CALL geode.retrieval.coverage('Doc','embedding')
  YIELD indexed, total, coverage, index_name, index_kind, generation, state

CALL geode.retrieval.ready('{
  "graph":"default",
  "labels":["Doc"],
  "fts_index":"texts",
  "vector_index":"vectors",
  "min_node_count":2,
  "min_edge_count":1,
  "min_fts_coverage":1,
  "min_vector_coverage":1,
  "plan_probes":[
    "CALL geode.fts.search(''texts'',''kestrel'',5)",
    "MATCH (n:Doc) WHERE id(n) IN knn(''embedding'', vectorf32([0.0,1.0]), 1, ''l2'') RETURN n"
  ]
}')
```

Run the statements independently. In the example above, write each
single quote inside the JSON twice. For applications, pass the JSON string
as a named parameter to `CALL geode.retrieval.ready($spec)`. Pass strings
for each selector in `CALL geode.retrieval.coverage($label,$property)`.
Bound arguments require no additional GQL quoting.
The first query returns one row per full-text or vector index for that label
and property. A missing index yields a `missing` row and zero coverage. The
generation is populated only for a live vector index. The denominator includes
authorized nodes missing the indexed property. A full-text hit in the membership
count requires a document in the index that has no tombstone. A vector entry
must belong to the selected live generation.

The second query returns one row. Read `ready` and `reason` first. A positive
verdict requires both indexes to be live, at least one visible node, the
declared counts and thresholds, and a visible match from every specified probe.
A missing or unsupported plan gives a negative verdict. No plan supplied means
no basis to serve. `plan_probe_ok` covers the probes alone.

## Verify the intended edition

Compare `node_count`, `edge_count`, `node_digest` and `edge_digest` with
independently approved inventory for the same scope. Nodes matching one or
more of the requested labels count once. Edges count only if visible with
both endpoints in that set. Each identity digest uses SHA-256 over the
ASCII prefix `geode.retrieval.nodes.v1` or `geode.retrieval.edges.v1`, one
zero byte, and the ascending unsigned 64-bit identifiers in big-endian order.
It identifies an ID set. Validate document contents against the signed
publication separately.

For repeated checks add `expected_node_digest` and `expected_edge_digest`
as lowercase 64-character hex strings, plus `expected_vector_generation`
as the approved positive integer. Defaults are one node, zero edges, full
coverage of both indexes, and no prior pins. `fts_coverage` and
`vector_coverage` are fractions. An empty selection reports zero.
`checked_at_ms` is Unix time in milliseconds. A verdict applies to this
request only. For promotion use an immutable edition or stop ingestion while
validating and switching. Recheck after any change to grants, source or indexes.

The JSON input limit is 65,536 bytes. Use 1–64 distinct labels and 1–8 probes
of at most 4,096 bytes each. The only probe shapes are the indexed literal
searches above. The full-text term can contain up to 512 bytes and the
optional limit is 1–100. Vector search requires a literal finite numeric list,
the named index's label, property and metric, and a result count of 1–100.
It accepts `RETURN n` or `RETURN id(n)`. The evaluator performs the indexed
read with its usual row filters. It cannot run a general statement from a
probe or substitute a full scan. The procedure honors read cancellation
and the read memory budget.

### Check a large vector index without copying an embedding

Keep the text search in `plan_probes`. Instead of including a second literal
query, add this top-level field using the approved embedding settings.

```json
"knn_probe": {"label":"Doc","property":"emb","dimension":4096,"metric":"l2"}
```

Geode builds a vector with the first component set to one and the others
set to zero. It asks the selected index for one visible neighbor. The
label, property, dimension (1–4,096) and metric (`l2`, `cosine` or `dot`)
must match. The sample occupies one of the eight probe slots and runs
alongside the required literal probes. It checks index availability and
visibility. Measure search relevance separately on approved examples.
Older versions can reject the field. Keep the previous edition active if
the check is unavailable.

## If a check fails

Keep the previous approved edition serving. For `min_node_count`,
`min_edge_count` or digest differences verify the selected tenant, filters
and imported edition. For low coverage identify missing document text or
embeddings before rebuilding. For `plan_probe` confirm a matching allowed
record and the vector dimension and metric. Never broaden permissions to pass
a check. If a build or change overlaps the check, wait for it to finish and
retry the same inputs. Invalid specifications and unavailable storage may
return a query error. Treat any error as an incomplete check.

When an approved equivalent prior vector generation exists, a schema
administrator can use `CALL geode.vector.rollback('vectors')` and repeat
the check with the corresponding approved pin. If the rows have changed,
restore the complete prior edition through the release process. Retain only
the counts, verdict, reason, generation and timestamp needed for operations.

## Verification

Run `zig build test-retrieval-ready test-fts-storage-adapter` and
`zig build test-sonny6595-vector-write-paths`. These cover two tenants,
user-specific row filtering, wrong pins, missing embeddings, cancellation,
memory limits and both QUIC and gRPC through checkpointed and abrupt restarts.
