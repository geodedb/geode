# Geode Graph Database

**Feature-complete single-tenant graph database with industry-leading GQL compliance**

[![ISO Conformance Suite](https://img.shields.io/badge/ISO%20Conformance%20Suite-70%2F70-brightgreen)](docs/GQL_COMPLIANCE.md)
[![Local Test Baseline](https://img.shields.io/badge/Local%20Test%20Baseline-166%2F175%20steps-green)](docs/KNOWN_TEST_ISSUES.md)
[![CANARY Tracking](https://img.shields.io/badge/CANARY%20Markers-5900%2B-blue)](docs/TODO.md)
[![Status](https://img.shields.io/badge/Status-Development%20Ready%20%28Single--Tenant%29-yellow)](docs/FEATURES_OVERVIEW.md)

Geode is a feature-complete single-tenant graph database implementing the **ISO/IEC 39075:2024 Graph Query Language (GQL)** standard. Built in Zig for performance and reliability, Geode provides enterprise-grade features including advanced security, machine learning integration, and distributed query processing.

> **Deployment status:** single-tenant deployments are development-ready. Multi-tenant and distributed cluster deployments require operator review of the [Known Limitations section](CLAUDE.md#known-limitations) before production use. See [`docs/FULL_AUDIT_2026_04_06.md`](docs/FULL_AUDIT_2026_04_06.md) for the current audit state.

## 🏆 Key Features

### **Standards Compliance**

- **ISO/IEC 39075:2024 GQL Conformance Suite** - 96/96 cases in the named conformance suite pass (`tests/gql_iso_conformance.zig`, `zig build test-iso-conformance`; parse-only scope); see [GQL Compliance](docs/GQL_COMPLIANCE.md) for the precise scope and documented residual limits
- **Transactions** - `START TRANSACTION` / `COMMIT` / `ROLLBACK` with undo-log rollback; writes are serialized per graph and each read sees one snapshot. There are no isolation levels and no SSI (see [docs/ENHANCED_TRANSACTION_ISOLATION.md](docs/ENHANCED_TRANSACTION_ISOLATION.md))
- **Enterprise Security** - Row-level security, TDE, audit logging (MFA is not enforced at login yet)

### **Advanced Capabilities**

- **Vector Search** - HNSW indexing with 6 distance metrics and SIMD acceleration
- **Machine Learning** - Node2Vec, GraphSAGE, DeepWalk graph embeddings
- **Real-time Analytics** - Streaming pattern detection and anomaly analysis
- **Cluster mode** - Raft-replicated writes within a documented slice; unreplicated write surfaces fail closed. Federated / scatter-gather query coordination is not implemented

### **Performance & Scalability**

- **13.18x I/O Performance** - Memory-mapped operations with optimization
- **Query Planner** - Rule-based index use; EXPLAIN shows per-operator cost estimates (no cost-based plan choice)
- **Backup/Restore CLI** - `geode backup create` / `geode restore <file> --data-dir <dir>` (engine-backed, full graph data round-trip; the restore is offline, into a new or empty directory, and verified before it reports success). Backups are local files: geode has no S3/object-storage path for backup or restore (copy files with your own tool; an `s3://` output or source is refused). GQL `BACKUP`/`RESTORE` *statements* are not implemented (use the CLI). Payload compression: `none` or `gzip` (`--compress`); see [Known Limitations](CLAUDE.md#known-limitations).
- **Multi-Shard Support** - Up to 32 shards with automatic coordination

## 🚀 Quick Start

### **Installation**

#### APT (Debian/Ubuntu) - Recommended

```bash
# Import the GeodeDB APT signing key
curl -fsSL https://apt.geodedb.com/geodedb-keyring.gpg | sudo tee /usr/share/keyrings/geodedb-archive-keyring.gpg > /dev/null

# Add the GeodeDB APT repository
echo "deb [signed-by=/usr/share/keyrings/geodedb-archive-keyring.gpg] https://apt.geodedb.com/ stable main" | sudo tee /etc/apt/sources.list.d/geodedb.list

# Update and install
sudo apt update
sudo apt install geode
```

#### Using Nix

```bash
# Run Geode directly
nix run github:codeprosorg/geode

# Enter development environment
nix develop github:codeprosorg/geode
```

#### Build from Source

```bash
# Prerequisites: Zig 0.16.0+
git clone https://gitlab.com/devnw/codepros/geode/geode
cd geode

# Build optimized version
make build

# Start server
./zig-out/bin/geode serve --listen-quic 0.0.0.0:3141
```

### **Basic Usage**

#### Interactive Shell

```bash
# Start interactive REPL
./zig-out/bin/geode shell

# Connect to remote server
./zig-out/bin/geode shell --server geode.example.com:3141
```

#### Query Execution

```bash
# Execute single query
./zig-out/bin/geode query "CREATE (alice:Person {name: 'Alice', age: 30})"

# Batch query execution
./zig-out/bin/geode query "
  CREATE (alice:Person {name: 'Alice', age: 30})
  CREATE (bob:Person {name: 'Bob', age: 25})
  CREATE (alice)-[:KNOWS]->(bob)
  MATCH (p:Person) RETURN p.name, p.age
"
```

#### Example Queries

**Basic Graph Operations**:

```gql
-- Create nodes and relationships
CREATE (alice:Person {name: 'Alice', age: 30})
CREATE (bob:Person {name: 'Bob', age: 25})
CREATE (alice)-[:KNOWS {since: '2020-01-01'}]->(bob)

-- Pattern matching
MATCH (p1:Person)-[r:KNOWS]->(p2:Person)
WHERE r.since > '2019-01-01'
RETURN p1.name, p2.name, r.since
```

**Vector Similarity Search**:

```gql
-- Create document with embedding
CREATE (doc:Document {
  title: 'AI Research Paper',
  embedding: vectorf32('[0.1, 0.2, -0.3, 0.8, 0.4]')
})

-- Find similar documents
MATCH (d:Document)
WHERE vector_cosine(d.embedding, vectorf32('[0.15, 0.18, -0.25, 0.82, 0.38]')) > 0.8
RETURN d.title, vector_cosine(d.embedding, vectorf32('[0.15, 0.18, -0.25, 0.82, 0.38]')) AS similarity
ORDER BY similarity DESC
```

**Real-time Analytics**:

```gql
-- Analyze user activity patterns
MATCH (user:User)-[:PERFORMED]->(action:Action)
WHERE action.timestamp > now() - duration('PT1H')
RETURN user.id,
       count(action) AS recent_actions,
       collect(action.type) AS action_types
ORDER BY recent_actions DESC
```

**Advanced Query Features (October 2025)**:

```gql
-- Variable-length paths: Find friends within 2 hops
MATCH (alice:Person)-[:KNOWS*1..2]->(friend)
WHERE alice.name = 'Alice'
RETURN friend.name

-- FILTER clause: Additional filtering after pattern matching
MATCH (a:Person)-[r]->(b:Person)
WHERE a.name = 'Alice'
FILTER b.city = 'Seattle'
RETURN b.name AS friend

-- Dynamic label management with SET
MATCH (n:Person)
WHERE n.name = 'Alice'
SET n:Employee:Manager
RETURN n

-- Relationship type introspection with type()
MATCH (a)-[r]->(b)
RETURN a.name, type(r) AS relationship_type, b.name

-- Session and transaction management
SESSION SET GRAPH social_network;
START TRANSACTION;
  CREATE (alice:Person {name: 'Alice', age: 30});
  CREATE (bob:Person {name: 'Bob', age: 25});
  CREATE (alice)-[:KNOWS]->(bob);
COMMIT;
```

## 🏗️ Architecture

### **Core Components**

- **GQL Parser/Lexer** - ISO/IEC 39075:2024 syntax support; passes the 96/96 named conformance suite (parse-only scope) (see [GQL Compliance](docs/GQL_COMPLIANCE.md) for scope)
- **Query Planner** - Rule-based index selection; EXPLAIN / PROFILE with per-operator cost estimates
- **Storage Engine** - MVCC with WAL, TDE encryption, and memory-mapped I/O
- **Index System** - 6 index types: B-tree, Hash, Full-text, Spatial, Vector (HNSW), Interval
- **Transport Layer** - QUIC+TLS for secure, modern network communication

### **Advanced Features**

- **Vector Processing** - SIMD-accelerated operations with hardware optimization
- **Machine Learning** - Integrated graph embedding algorithms for AI applications
- **Security Layer** - Row-level security: policy evaluation, temporal constraints
- **Analytics Engine** - Real-time stream processing with pattern detection

## 📊 Performance Benchmarks

### **Query Performance**

- **Simple Queries**: <1ms execution for indexed operations
- **Complex Joins**: 60-80% improvement with distributed coordination
- **Vector Similarity**: 10-100x faster with HNSW vs sequential scan
- **Full-text Search**: BM25 scoring with 40-60% relevance improvement

### **Storage Performance**

- **I/O Operations**: 13.18x improvement (5,754μs → 436μs)
- **Vector Operations**: 8x SIMD speedup for vectors ≥8 dimensions
- **Memory Usage**: <2% overhead for security features

## 🔐 Security Features

### **Authentication & Authorization**

- **Row-Level Security (RLS)** - Policy-based access control with expression evaluation
- **RBAC/ABAC** - Role and attribute-based access control
- **Multi-Factor Authentication** - TOTP enrollment and on-request verification procedures; not enforced at login yet (SONNY-6604, see [docs/USER_AUTH.md](docs/USER_AUTH.md#mfa-is-not-enforced-at-login))
- **Session Management** - Secure session handling with timeout controls

### **Data Protection**

- **Transparent Data Encryption (TDE)** - AES-256-GCM pages and WAL under `GEODE_TDE_KEY`. Measured overhead (`zig build test-sonny6435-tde-overhead`): about +1% with the default per-commit fsync, about +29% on the commit path without fsync ([docs/TDE_FILE_LEVEL_ENCRYPTION.md](docs/TDE_FILE_LEVEL_ENCRYPTION.md#measured-overhead))
- **Key Management System (KMS)** - KMS provider clients (local, external, remote over QUIC, Vault). The TDE master key comes from `GEODE_TDE_KEY`; it is not fetched from or wrapped by a KMS (see [docs/KMS_PROVIDER_SYSTEM.md](docs/KMS_PROVIDER_SYSTEM.md))
- **Audit Logging** - Hash-chained, signed local logs of security changes, and of the statements on the graphs listed in `GEODE_AUDIT_GRAPHS` (off by default; see [docs/AUDIT_LOGGING.md](docs/AUDIT_LOGGING.md))
- **Data Classification** - 5-level security classification system

### **Compliance Standards**

- **GDPR** - Data protection regulation compliance
- **SOX/HIPAA/PCI-DSS** - Financial and healthcare standards
- **Enterprise Governance** - Tamper-evident audit logs; shipping and retention are the operator's

## 🧮 Data Types

### **Core Types**

- **Numeric** - Int8-64, Float32-64, Decimal128 with precision control
- **String** - UTF-8 with normalization, case folding, collation
- **Temporal** - DateTime with timezone, intervals, duration arithmetic
- **Binary** - Efficient blob storage and retrieval

### **Advanced Types**

- **Vector Types** - VectorF32/VectorI32 with SIMD acceleration
- **Network Types** - IPv4/IPv6, CIDR, MAC
- **Geographic** - Point, LineString, Polygon with R-tree indexing
- **Cryptographic** - Hash types, digital signatures, key management

### **Specialized Types**

- **JSONB** - Binary JSON with inverted indexing
- **XML** - Full XML processing with XPath support
- **Arrays** - Multi-dimensional with element-wise operations
- **Ranges** - Temporal and numeric with interval tree indexing

## 🛠️ Development & Testing

### **Build System**

```bash
# Development build
make build

# Run core tests (Zig unit + QUIC protocol checks)
make test

# Run comprehensive suite (unit + e2e)
make test-all

# Generate governance status
make status-generate

# Cross-platform verification
make verify-fast

# GPU benchmarks (requires CUDA)
./run_gpu_benchmarks.sh
```

### **GPU Build Foundation Testing**

Geode ships a GPU build foundation (Vulkan backend scaffold + dlopen-based CUDA device detection). Graph algorithms (BFS, PageRank, Set Operations) currently run on the CPU path; GPU-accelerated execution is planned but not implemented (see GAP-0878 in `docs/GAP_ANALYSIS_RESOLVED.md`). Test the foundation with Docker:

```bash
# Build GPU-enabled Docker image
docker build -t geode:gpu -f Dockerfile.gpu .

# Run GPU benchmarks (requires NVIDIA GPU + nvidia-docker2)
docker run --gpus all --rm geode:gpu

# Or use the convenience script
./test_gpu_docker.sh
```

**Requirements for GPU testing:**

- NVIDIA GPU with CUDA 12.3.2+ support
- NVIDIA Docker runtime installed
- Docker configured with `--gpus` flag support

**Verify GPU access:**

```bash
docker run --rm --gpus all nvidia/cuda:12.3.2-base-ubuntu22.04 nvidia-smi
```

### **Test Coverage**

- **Local Test Baseline** - 167/175 named `zig build test-*` steps pass; see [KNOWN_TEST_ISSUES.md](docs/KNOWN_TEST_ISSUES.md) for the canonical baseline (6 FAIL / 2 TIMEOUT with file:line evidence) and the geodetestlab integration suite (separate harness run owed)
- **Comprehensive Test Suite** - Unit, integration, and performance tests
- **CANARY Governance** - 5,937 governance markers (88.1% TESTED, 4.3% IMPL, 4.1% EXEMPT, 3.5% BENCHED, 2026-11-11; run `make status-generate` for current counts)
- **Cross-Platform** - Linux, macOS, Windows compatibility
- **GPU Build Foundation** - Vulkan backend scaffold with honest device detection (`zig build test-gpu` self-skips hardware dispatch); algorithms run the CPU path, GPU acceleration planned

### **Quality Assurance**

- **Memory Safety** - Zero memory leaks in test runs
- **Performance Regression** - Automated benchmark validation
- **Standards Compliance** - Continuous ISO/IEC 39075:2024 verification

## 📚 Documentation

### **Essential Guides**

- **[Features Overview](docs/FEATURES_OVERVIEW.md)** - Comprehensive feature catalog
- **[TODO & Status](docs/TODO.md)** - Development status (all phases complete)
- **[GQL Compliance](docs/GQL_COMPLIANCE.md)** - ISO/IEC 39075:2024 conformance
- **[Quick Reference](docs/QUICK_REFERENCE.md)** - Commands and syntax guide

### **Technical Documentation**

- **[API Reference](docs/API_REFERENCE.md)** - Complete API documentation
- **[Types & Functions](docs/TYPES_AND_FUNCTIONS.md)** - Data type specifications
- **[Architecture](docs/CURRENT_ARCHITECTURE.md)** - System architecture overview

### **Advanced Features**

- **[ML Graph Embeddings](docs/ML_GRAPH_EMBEDDINGS.md)** - Node2Vec, GraphSAGE, DeepWalk (experimental)
- **[Security Progress](docs/SECURITY_PROGRESS.md)** - Enhanced RLS and compliance
- **[Real-time Analytics](docs/REAL_TIME_ANALYTICS.md)** - Streaming and pattern detection
- **[Graph Algorithms](docs/GRAPH_ALGORITHMS_USAGE_GUIDE.md)** - Algorithm usage and performance

## 🌐 Use Cases

### **Primary Applications**

- **Social Networks** - Relationship analysis and recommendation systems
- **Knowledge Graphs** - Semantic data modeling and intelligent search
- **Fraud Detection** - Pattern analysis and anomaly detection in financial networks
- **Recommendation Engines** - Vector similarity and collaborative filtering
- **IoT Networks** - Device relationship mapping and telemetry analysis

### **Industry Solutions**

- **Financial Services** - Risk analysis, compliance monitoring, transaction networks
- **Healthcare** - Patient data modeling, research analytics, treatment pathways
- **E-commerce** - Product recommendations, customer behavior analysis
- **Cybersecurity** - Threat detection, network analysis, incident response
- **Supply Chain** - Logistics optimization, dependency tracking, risk assessment

## 🤝 Contributing

### **Development Setup**

**Quick Start (Recommended):**

```bash
git clone https://gitlab.com/devnw/codepros/geode/geode.git
cd geode
make setup-dev  # Installs pre-commit hooks, builds, and tests
```

**Manual Setup:**

1. **Prerequisites**: Zig 0.16.0+, Python 3.9+, Git
2. **Clone Repository**: `git clone https://gitlab.com/devnw/codepros/geode/geode.git`
3. **Install Pre-commit**: `make pre-commit-install`
4. **Build**: `make build`
5. **Run Tests**: `make test`

### **Pre-commit Hooks**

This project uses [pre-commit](https://pre-commit.com/) for code quality enforcement:

- **On commit**: Formatting, linting, compilation checks
- **On push**: Cross-compilation, full test suite

See [CONTRIBUTING.md](CONTRIBUTING.md) for detailed guidelines.

### **Contributing Guidelines**

- **CANARY Compliance** - All features must include governance tracking
- **Test Coverage** - Maintain >90% test pass rate
- **Documentation** - Update relevant docs with implementation changes
- **Performance** - No regressions in core operations
- **Conventional Commits** - Use standard commit message format

### **Community**

- **Issues** - Report bugs and feature requests via GitLab Issues
- **Discussions** - Technical discussions and questions
- **Pull Requests** - Follow contributing guidelines for submissions

## 📄 License

This project is licensed under the Apache License, Version 2.0 - see the [LICENSE](LICENSE) file for details.

Copyright 2024-2025 CodePros

## 🔗 Links

- **Documentation**: [./docs/](docs/)
- **GitLab Repository**: [https://gitlab.com/devnw/codepros/geode/geode](https://gitlab.com/devnw/codepros/geode/geode)
- **Issue Tracker**: [GitLab Issues](https://gitlab.com/devnw/codepros/geode/geode/issues)
- **ISO/IEC 39075:2024**: [GQL Standard](https://www.iso.org/standard/76120.html)

---

## FIPS Mode

Geode ships a FIPS seam (`src/std_shim.zig` / `src/crypto_backend.zig`) that
routes all cryptographic operations through either the Zig standard library
(default) or an OpenSSL FIPS provider (opt-in).

### Building with -Dfips=true

```sh
# Requires an OpenSSL 3.x installation with the FIPS provider enabled.
# Default path: /usr/local/ssl — override with -Dopenssl_path=<prefix>.
zig build -Dfips=true -Dopenssl_path=/usr/local/ssl
```

### Running the dual-mode test suite

```sh
# Std-shim backend only (no OpenSSL required):
make test-shim
# or: zig build test-fips-seam -Dfips=false

# OpenSSL FIPS backend (requires FIPS provider at OPENSSL_PREFIX):
make test-fips
# or: OPENSSL_CONF=/usr/local/ssl/ssl/openssl.cnf zig build test-fips-seam -Dfips=true -Dopenssl_path=/usr/local/ssl

# Both modes in sequence:
make test-dual
# or: make test-fips-seam
```

The `test-fips-seam` Zig build step runs:

- **test-fips-parity** — Known-Answer Tests (SHA-256, SHA3-256, HMAC-SHA256
  RFC 4231 TC2, HMAC-SHA1 RFC 2202 TC2, AES-256-GCM round-trip + tamper,
  HKDF-SHA256 RFC 5869 A.1, Ed25519 + ECDSA-P256 sign/verify + corrupt-sig)
- **test-fips-failclosed** — argon2id, BLAKE2b-256, and BLAKE3 return
  `error.FipsUnsupported` under `-Dfips=true`; succeed under `-Dfips=false`

### Go FIPS toggle

The Go components (transport, quic) can be compiled under FIPS-approved mode
using the Go FIPS 140 overlay:

```sh
make go-test-fips
# or: GOFIPS140=v1.0.0 GODEBUG=fips140=on go build ./...
```

### FIPS caveat — disabled algorithms

When built with `-Dfips=true`, the following algorithms are **disabled** and
callers receive `error.FipsUnsupported`:

| Feature | Algorithm | Return under -Dfips=true |
|---------|-----------|--------------------------|
| Password auth | argon2id | `error.FipsUnsupported` |
| Hash | BLAKE2b-256 / BLAKE2b-512 / BLAKE2s-256 | `error.FipsUnsupported` |
| Hash | BLAKE3 | `error.FipsUnsupported` |
| FLE encrypt/decrypt | ChaCha20-Poly1305 | `error.FipsUnsupported` |

Callers MUST handle this error and either fall back to FIPS-approved
alternatives (argon2id → PBKDF2-SHA256; BLAKE3 → SHA-256/SHA3-256;
ChaCha20-Poly1305 → AES-256-GCM) or fail closed.

### Follow-up items

- **fips dep**: currently pinned as a local path (`path: ../fips`) in
  `build.zig.zon`.  A `v0.1.1` remote repin is tracked as a follow-up once
  the package registry publishes the hash.
- **Transport TLS** (`src/server/quic_connection_handler.zig`,
  `src/transport/grpc_server.zig`): propagation of the FIPS seam to the TLS
  layer is a follow-up task.
- **CI fips-dual-mode job**: see the commented-out skeleton in
  `.gitlab-ci.yml` — provisioning the OpenSSL FIPS provider in the runner
  image and running `make test-dual` is tracked as a follow-up.
  See the `ci-fips-deps` note in `.gitlab-ci.yml`.

---

**Geode** - Enterprise-ready graph database for the modern data stack

*Built with ❤️ by CodePros*
