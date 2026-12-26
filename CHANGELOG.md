# Changelog

## 0.4.0 — 2026-12-26

### Added

- **Graph algorithms, starting with PageRank.** `CALL algo.pageRank({label, type, iterations,
  damping}) YIELD node, score` returns the PageRank of each node, in node-id order. All four
  options are optional: `label` and `type` limit the nodes and relationships that take part,
  `iterations` defaults to 20 and `damping` to 0.85. The scores add up to 1; a node with no
  outgoing relationships shares its score among all nodes. The algorithm reads the graph inside
  the query's read transaction, so it sees one consistent snapshot and does not block writers;
  it only returns rows, so keep a result with `SET`. See "Graph algorithms" in
  `docs/guide/cypher.md`.
- **Connected components.** `CALL algo.weaklyConnectedComponents({label, type}) YIELD node,
  component` groups the nodes that are joined by a path of relationships, ignoring their
  direction. Both options are optional and mean the same as in `algo.pageRank`. `component` is
  the smallest node id in the node's component. Rows come in node-id order.
- **Shortest paths.** `CALL algo.dijkstra({source, target, weight, label, type, direction})
  YIELD node, distance, path` finds the cheapest way from `source` (a node) to the other nodes.
  `weight` names a relationship property with the cost of each relationship (not negative);
  without it every relationship costs 1. `direction` is `'out'` (default), `'in'` or `'both'`.
  Without `target` it returns every node that can be reached, with its `distance`; with `target`
  it returns that node only, with the `path` to it.
- **Node degree.** `CALL algo.degree({label, type, direction}) YIELD node, degree` counts the
  relationships of each node. All three options are optional: `label` and `type` limit the nodes
  and relationships that take part, and `direction` is `'out'` (default), `'in'` or `'both'`.
  A relationship counts only if its other end takes part too, parallel relationships each count,
  and with `'both'` a relationship from a node to itself counts twice. Rows come in node-id
  order, and a node with no relationships has degree 0.
- **Community detection.** `CALL algo.louvain({label, type, weight, resolution}) YIELD node,
  community, modularity` and `CALL algo.leiden(...)` group the nodes that are tied more tightly
  to each other than to the rest. Relationships count in both directions. All four options are
  optional: `label` and `type` limit the nodes and relationships that take part, `weight` names
  a relationship property with its weight (not negative; without it every relationship weighs
  1), and `resolution` (default 1.0) gives smaller communities when raised. `community` is the
  smallest node id in the node's community, and `modularity` is the modularity of the whole
  result. Leiden guarantees that every community is connected; Louvain does not. Neither is
  random: the same graph always gives the same result. Memory grows with the number of
  relationships, since these algorithms keep a weighted copy of the adjacency.
- **Betweenness centrality.** `CALL algo.betweenness({label, type, direction, weight, samples})
  YIELD node, score` gives each node its share of the shortest paths between other nodes. All
  options are optional: `label` and `type` limit the nodes and relationships that take part,
  `direction` is `'out'` (default), `'in'` or `'both'` (no direction, each pair counts once),
  and `weight` names a relationship property with its cost (greater than 0; without it every
  relationship costs 1; a weight too small to change a distance it is added to is refused as
  well). `samples` searches from that many nodes only, chosen the same way every
  time, and scales the scores to estimate the exact ones. Parallel relationships are distinct
  paths. Rows come in node-id order and scores are not normalised. Memory grows with the number
  of relationships, since the algorithm keeps a copy of the adjacency.

### Changed

- **Replication needs a token of at least 16 bytes.** The token is the key of every
  conversation, and anyone who recorded one can try guesses offline, so a short one is now
  refused when the database opens: `ValueError` in Python, `NULL` from
  `zypherdb_open_replicated` in C. Before, any token that was not empty was taken. If yours is
  shorter, give master and replicas a new one: they must hold the same token.
- **The files of a new database are readable by their owner only.** The database and its lock
  files, the copies a master makes for its replicas and `replication.lock` are created with mode
  `0600` instead of `0644`, so other users of the machine can no longer read the data. The umask
  can only narrow this. Files that already exist keep their mode: `chmod 600` them if other
  users must not read them. Processes of other users can no longer open a new database; to share
  one, change its modes yourself.

### Fixed

- **A deeply nested query no longer crashes the process.** A query such as `RETURN` followed by
  20,000 nested parentheses, 20,000 `NOT`s or a chain of 20,000 `+` terms overflowed the stack
  and killed the whole process (a segmentation fault in Python). A statement may now nest at
  most 256 levels deep; a deeper one fails with a parse error (`ParseError` in Python), `the
  statement is nested too deeply (more than 256 levels)`. This also rejects chains of more than
  about 250 `OR` or `+` terms, which used to run: use `x IN [a, b, …]` for long lists of
  alternatives. See "Nesting depth" in `docs/guide/cypher.md`. The same holds for a full-text
  query (`db.index.fulltext.queryNodes`) and a regular expression (`=~`), which may nest groups
  at most 256 deep: a deeper one is refused as an invalid query or expression.

- **Idle connections to a master no longer keep its replicas out.** Anyone who could reach the
  master's port, with no token, could open a few dozen TCP connections and send nothing: they
  held every connection the master keeps, and a replica stayed `connecting` for as long as they
  were reopened. Now one address may hold at most half of those connections before it has
  introduced itself, and when the master is full, the oldest connection that has not introduced
  itself makes way for the new one, once it has had a heartbeat interval (`heartbeat_ns`, 1 s by
  default) to do so. Replicas already served are never dropped, and new connections cannot drop
  a replica in the middle of its introduction. The replicas the master lists in its replication
  status now come before connections still being introduced.

- **A node id above 2^63 - 1 no longer aborts the process.** `add_node` accepted any 64-bit
  id, and `RETURN id(n)` on such a node killed the process. Creating one is now refused
  (`ValueError` in Python, `ZYPHERDB_TOO_LARGE` in C). In a database that already holds one,
  `id(n)` fails with an error instead, and `CREATE` goes on giving new nodes ids below the
  limit.

## 0.3.0 — 2026-11-21

### Added

- **Vector indexes.** `CREATE VECTOR INDEX name FOR (n:Label) ON n.property` (or on a
  relationship type) with `vector.dimensions` (1 to 4096) and `vector.similarity_function`
  (`'cosine'` or `'euclidean'`), queried with `db.index.vector.queryNodes` and
  `db.index.vector.queryRelationships`. The search is approximate (HNSW) and the index follows
  every write in the same transaction. A write that would put something other than a vector of
  the right length in an indexed property fails with a constraint violation instead of leaving the
  entity out. `CREATE VECTOR INDEX` returns at once and the index is populated from the data
  already there in the background; while it is, a write on a node it has not reached yet that
  holds something other than such a vector fails the same way, removing a label or a property
  included; `SHOW VECTOR INDEXES` shows its `state` (`POPULATING`,
  `ONLINE` or `FAILED`), `populationPercent` and `failureMessage`. Querying an index still being
  populated fails with error code 15 (`IndexPopulatingError` in Python); `CALL db.awaitIndexes()`
  waits until none is (300 seconds at most, or the seconds given). A value in the data that is not
  a vector fails the index, naming the entity. Once removed entities outnumber the live ones, the
  index is rebuilt without them in the background, and stays queryable meanwhile; `DROP INDEX`
  of a vector index also returns at once. `vector.similarity.cosine` and
  `vector.similarity.euclidean` score two lists with no index. See "Vector search" in
  `docs/guide/cypher.md`.
- **The SEARCH clause.** `MATCH … SEARCH x IN (VECTOR INDEX name FOR vector [WHERE condition]
  LIMIT k [OPTIONS {ef: n}]) [SCORE AS s] [WHERE condition]` keeps, for each row, the `k`
  entities closest to the vector among those the `MATCH` pattern, its `WHERE` and the `WHERE`
  inside `SEARCH` give, so `k` come out whenever `k` match. The condition can be any predicate,
  on any variable in scope; nodes and relationships. Unlike Neo4j, where the pattern and the
  `MATCH`'s `WHERE` filter after the search, a query written for Neo4j returns here the same rows
  plus those missing up to `k`. A `WHERE` after `SCORE AS` filters after the search. When few
  entities match, the answer is exact; otherwise the HNSW is searched with the condition and
  completed exactly if it finds fewer than `k`. `PROFILE` says which way each row took. A new
  index option, `vector.hnsw.ef_search` (100 by default), sets how many candidates a search looks
  at; `OPTIONS {ef: n}` overrides it for one search.
- **`round(value, precision[, mode])`.** Rounds to `precision` digits after the point, reading the
  float as the shortest decimal that gives it back, as Neo4j does (`round(2.675, 2)` is 2.68).
  Without a mode, halves round away from zero (at precision 0 they round up, as in
  `round(value)`); `mode` is `'UP'`, `'DOWN'`, `'CEILING'`, `'FLOOR'`, `'HALF_UP'`,
  `'HALF_DOWN'` or `'HALF_EVEN'`. A negative precision is an error.

### Changed

- **Storage format 2.** Creating the first vector index stamps the database with storage format 2,
  and it stays 2 after the index is dropped. Earlier releases refuse to open such a database
  (`StorageError`: written in another storage format); a database with no vector index stays at
  format 1 and still opens with 0.2.0.
- **Replicas and the storage format.** A replica follows a master whose storage format it reads,
  older releases included, so replicas can be upgraded before their master. A master upgraded
  first keeps serving 0.2.0 replicas until it makes its first vector index; then they stop for
  good with `halted` `"storage_format"`, keeping what they had, until they are upgraded.

## 0.2.0 — 2026-11-07

### Added

- **Replication.** A database opened with `serve` is a master; one opened with `replicate_from`
  is a read-only replica on another machine (C: `zypherdb_open_replicated`). A replica gets a copy
  of the whole database, then each change committed on the master, in order, and reconnects on its
  own. A replica starts from an empty directory or a replica: a master or a database holding data
  is refused, not overwritten. `last_lsn` and `wait_for` let a client read its own writes; `replication_status()` tells
  each replica's phase and lag. Another process on the master's or a replica's directory stands by
  and takes over when the first one ends. There is no failover to another machine. Addresses are
  `"host:port"`, the host an IP address or a name. A replica's readers can see the master's states
  in jumps, never one the master did not have. See `docs/guide/replication.md`.
- **Copies for replicas.** Replicas asking for a copy at once, or while one is sent, share one
  file on the master's disk, deleted once sent. A replica writes no file of its own and keeps
  serving its database until the copy is whole. A copy holds the database's entries, not the
  storage engine's pages.
- **Encrypted replication.** Replication needs a token: a master and its replicas talk over an
  encrypted, authenticated channel (Noise `NNpsk0` with X25519, ChaCha20-Poly1305 and SHA-256, the
  token as its pre-shared key), and the token never travels. `encrypted=False` (Python) or
  `encrypted = false` (C) sends everything in clear, on both sides. A side that encrypts and one
  that does not are refused with `"encryption"`. A replica refused for that or for its token keeps
  asking (`last_refusal` tells why) instead of halting, as those refusals cannot be authenticated.
- **Writing on a replica.** With `forward_writes=True`, a replica sends each query that writes to
  its master, waits until the change comes back, and returns the rows, within `forward_timeout`
  seconds. `Rows.visible` (C: `zypherdb_result_visible`) is false when the change has not arrived
  in time. `WriteNotForwardedError`, `MasterUnreachableError` and `OutcomeUnknownError` tell how a
  forwarded write failed.
- **Threads.** A Python `Database` can be shared among threads, with no lock across calls: readers
  run at once, and a thread reads its own writes. In C, `zypherdb_open_session` gives another
  thread a context of its own on the same database.
- **`write_many`** (Python) and `zypherdb_write_many` (C): several queries in one transaction,
  each seeing what the ones before it wrote, committed together or not at all; the error tells
  which query failed. On a replica that forwards writes, a batch that writes goes to the master
  as one request.

### Changed

- **A stored value is at most 64 MiB** (was 4 GiB): a node with all its properties, or one
  property of a relationship. A replica holds each write whole while it applies it. A database
  from 0.1.0 holding a larger value cannot be copied to a replica.
- **On macOS, locks are SysV semaphores** (were POSIX ones), for the fix below. When the last process
  on a database is killed, its semaphores stay until the machine restarts, with room for thousands.

### Fixed

- **A process killed during a read no longer makes the file grow.** While another process kept the
  database open, the pages the dead one could see were never reused, and the file grew for ever.
  Opening a database and every 1024th write transaction now drop the readers of dead processes.
- **On macOS, a process killed while writing no longer hangs the others.** Their writes waited for
  ever for the lock it held.

## 0.1.0 — 2026-10-28

The first release.

### Added

- **openCypher**: reading and writing clauses, variable-length and shortest paths, subqueries,
  aggregation, temporal types and functions, `LOAD CSV`, `EXPLAIN` and `PROFILE`; the whole
  openCypher TCK's positive scenarios pass (see `tests/tck/REPORT.md`).
- **Indexes and constraints with Neo4j's syntax**: `CREATE INDEX` on node and relationship
  properties (a field of a document property too), read by equality and range predicates;
  `CREATE CONSTRAINT ... REQUIRE ... IS UNIQUE`; `SHOW INDEXES`, `SHOW CONSTRAINTS` and `DROP`.
- **Full-text search** with Neo4j's syntax: English and Spanish analyzers (Snowball stemmers), BM25
  scores.
- **Storage** on LMDB (the default) or libmdbx, chosen at build time: transactions, crash safety,
  readers that never wait, several processes on one database. Storage format 1.
- **Time zones** from the IANA database, embedded: no system time-zone data needed.
- **Prepared statements** and a cache of the statements `query` prepares.
- **Embeddings**: a C ABI (`include/zypherdb.h`) and a Python package (`import zypherdb`). Wheels
  for Python 3.10 and later (one abi3 wheel per platform) on Linux x86_64 and aarch64
  (manylinux2014), macOS arm64 and x86_64, and Windows x86_64.
- **An integrity checker** (`check()`), and the test machinery behind it: storage, query, fault and
  crash fuzzers, snapshot tests and pair assertions (see `docs/guide/testing.md`).
