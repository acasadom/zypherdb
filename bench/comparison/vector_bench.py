"""Vector search on several embedded databases, and hnswlib as the ceiling, from Python.

    pip install numpy hnswlib kuzu==0.11.3 latticedb==0.15.0
    pip wheel . --no-deps -w wheels --config-settings optimize=ReleaseFast && pip install wheels/zypherdb-*.whl
    python bench/comparison/vector_bench.py --engine zypherdb|kuzu|latticedb|hnswlib --dir DIR
                     [--vectors N] [--dimensions D] [--data clustered|random] [--queries Q] [--writes W]

Every engine gets the same generated vectors (normalized, so cosine and
Euclidean rank alike) and the same queries, and measures, in order:

    load     the nodes with their vectors, by the engine's fastest bulk path, no index
    build    the HNSW index over them (LatticeDB indexes as it loads: none)
    search   k = 10 nearest of each query: median and p99 latency, recall@10 against
             the exact answer (numpy)
    writes   one node per transaction, with a vector the index takes, and the same
             write with no vector: their medians and the difference, what the index
             and the vector cost a write

HNSW parameters as close as each engine lets them be to ZypherDB's (M 16 and
ef_construction 100, fixed in ZypherDB; ef_search 100, its index option
`vector.hnsw.ef_search`). One JSON line per phase.
"""

from __future__ import annotations

import argparse
import csv
import json
import os
import shutil
import statistics
import tempfile
import time

import numpy as np

K = 10
M, EF_CONSTRUCTION, EF_SEARCH = 16, 100, 100


def vectors(count: int, dimensions: int, data: str, seed: int) -> np.ndarray:
    rng = np.random.default_rng(seed)
    if data == "random":
        points = rng.standard_normal((count, dimensions))
    else:
        # Embedding-like: points around 100 centres, overlapping.
        centres = rng.standard_normal((100, dimensions))
        centres /= np.linalg.norm(centres, axis=1, keepdims=True)
        points = centres[rng.integers(0, 100, count)] + rng.normal(0, 0.06, (count, dimensions))
    points /= np.linalg.norm(points, axis=1, keepdims=True)
    return points.astype(np.float32)


def exact_nearest(data: np.ndarray, queries: np.ndarray) -> list[set[int]]:
    similarities = queries @ data.T
    return [set(np.argpartition(-row, K)[:K].tolist()) for row in similarities]


class ZypherDB:
    def __init__(self, path, args):
        import zypherdb

        self.db = zypherdb.Database(path, durability=args.durability)
        self.dimensions = args.dimensions

    def load(self, data):
        db = self.db
        with db.write():
            for i, vector in enumerate(data.tolist()):
                node = db.allocate_node_id()
                db.add_node(node, "Doc")
                db.set_property(node, "id", i)
                db.set_property(node, "embedding", vector)

    def build(self):
        self.db.query(f"CREATE VECTOR INDEX docs FOR (d:Doc) ON d.embedding "
                      f"OPTIONS {{indexConfig: {{`vector.dimensions`: {self.dimensions}, `vector.similarity_function`: 'cosine', "
                      f"`vector.hnsw.ef_search`: {EF_SEARCH}}}}}")
        self.db.query("CALL db.awaitIndexes()")

    def search(self, query):
        rows = self.db.query("CALL db.index.vector.queryNodes('docs', $k, $q) YIELD node RETURN node.id", {"k": K, "q": query.tolist()})
        return [row[0] for row in rows]

    def write(self, i, vector):
        if vector is None:
            self.db.query("CREATE (:Plain {id: $id})", {"id": i})
        else:
            self.db.query("CREATE (:Doc {id: $id, embedding: $e})", {"id": i, "e": vector.tolist()})

    def close(self):
        self.db.close()


class Kuzu:
    def __init__(self, path, args):
        import kuzu

        self.db = kuzu.Database(os.path.join(path, "db"))
        self.connection = kuzu.Connection(self.db)
        self.csv_path = os.path.join(path, "docs.csv")
        self.dimensions = args.dimensions

    def load(self, data):
        c = self.connection
        c.execute(f"CREATE NODE TABLE Doc(id INT64, embedding FLOAT[{self.dimensions}], PRIMARY KEY(id))")
        c.execute("CREATE NODE TABLE Plain(id INT64, PRIMARY KEY(id))")
        # Kuzu's bulk path: COPY from a file. Writing the file counts as load time.
        with open(self.csv_path, "w", newline="") as f:
            writer = csv.writer(f)
            for i, vector in enumerate(data.tolist()):
                writer.writerow((i, "[" + ",".join(map(repr, vector)) + "]"))
        c.execute(f"COPY Doc FROM '{self.csv_path}'")
        self.write_statement = c.prepare("CREATE (:Doc {id: $id, embedding: $e})")
        self.plain_statement = c.prepare("CREATE (:Plain {id: $id})")

    def build(self):
        self.connection.execute(f"CALL CREATE_VECTOR_INDEX('Doc', 'docs', 'embedding', metric := 'cosine', "
                                f"mu := {M}, ml := {2 * M}, efc := {EF_CONSTRUCTION})")
        self.search_statement = self.connection.prepare(
            f"CALL QUERY_VECTOR_INDEX('Doc', 'docs', $q, {K}, efs := {EF_SEARCH}) RETURN node.id")

    def search(self, query):
        result = self.connection.execute(self.search_statement, {"q": query.tolist()})
        ids = []
        while result.has_next():
            ids.append(result.get_next()[0])
        return ids

    def write(self, i, vector):
        if vector is None:
            self.connection.execute(self.plain_statement, {"id": i})
        else:
            self.connection.execute(self.write_statement, {"id": i, "e": vector.tolist()})

    def close(self):
        self.connection.close()
        self.db.close()


class Lattice:
    def __init__(self, path, args):
        import latticedb

        self.db = latticedb.Database(os.path.join(path, "bench.db"), create=True, enable_vectors=True, vector_dimensions=args.dimensions)
        self.db.open()
        self.ids = {}

    def load(self, data):
        with self.db.write() as txn:
            for i, vector in enumerate(data):
                node = txn.create_node(labels=["Doc"], properties={"id": i}).id
                txn.set_vector(node, "embedding", vector)
                self.ids[node] = i
            txn.commit()

    def build(self):
        pass

    def search(self, query):
        return [self.ids[hit.node_id] for hit in self.db.vector_search(query, k=K, ef_search=EF_SEARCH)]

    def write(self, i, vector):
        with self.db.write() as txn:
            node = txn.create_node(labels=["Plain" if vector is None else "Doc"], properties={"id": i}).id
            if vector is not None:
                txn.set_vector(node, "embedding", vector)
                self.ids[node] = i
            txn.commit()

    def close(self):
        self.db.close()


class Hnswlib:
    """In memory, one thread, nothing stored: what HNSW itself costs."""

    def __init__(self, path, args):
        import hnswlib

        self.index = hnswlib.Index(space="cosine", dim=args.dimensions)
        self.capacity = args.vectors + args.writes

    def load(self, data):
        self.data = data

    def build(self):
        self.index.init_index(max_elements=self.capacity, M=M, ef_construction=EF_CONSTRUCTION)
        self.index.set_num_threads(1)
        self.index.add_items(self.data, np.arange(len(self.data)))
        self.index.set_ef(EF_SEARCH)

    def search(self, query):
        return self.index.knn_query(query, k=K)[0][0].tolist()

    def write(self, i, vector):
        if vector is not None:
            self.index.add_items(vector[None, :], [i])

    def close(self):
        pass


ENGINES = {"zypherdb": ZypherDB, "kuzu": Kuzu, "latticedb": Lattice, "hnswlib": Hnswlib}


def emit(record):
    print(json.dumps(record), flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", required=True, choices=sorted(ENGINES))
    parser.add_argument("--dir", required=True)
    parser.add_argument("--vectors", type=int, default=10_000)
    parser.add_argument("--dimensions", type=int, default=128)
    parser.add_argument("--data", default="clustered", choices=["clustered", "random"])
    parser.add_argument("--queries", type=int, default=1000)
    parser.add_argument("--writes", type=int, default=500)
    parser.add_argument("--durability", default="full")
    args = parser.parse_args()

    data = vectors(args.vectors, args.dimensions, args.data, seed=7)
    queries = vectors(args.queries, args.dimensions, args.data, seed=8)
    extra = vectors(args.writes, args.dimensions, args.data, seed=9)
    truth = exact_nearest(data, queries)

    # A fresh directory of our own inside --dir: nothing already there is touched.
    os.makedirs(args.dir, exist_ok=True)
    work = tempfile.mkdtemp(prefix=f"{args.engine}-", dir=args.dir)
    try:
        run(args, work, data, queries, extra, truth)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def run(args, work, data, queries, extra, truth):
    engine = ENGINES[args.engine](work, args)
    emit({"engine": args.engine, "vectors": args.vectors, "dimensions": args.dimensions, "data": args.data})

    for phase in ("load", "build"):
        start = time.perf_counter()
        getattr(engine, phase)(data) if phase == "load" else engine.build()
        emit({"phase": phase, "seconds": round(time.perf_counter() - start, 3)})

    for query in queries[:20]:
        engine.search(query)
    latencies, found = [], 0
    for query, exact in zip(queries, truth):
        start = time.perf_counter()
        ids = engine.search(query)
        latencies.append(time.perf_counter() - start)
        found += len(exact & set(ids[:K]))
    latencies.sort()
    emit({"phase": "search", "median_us": round(statistics.median(latencies) * 1e6, 1),
          "p99_us": round(latencies[int(len(latencies) * 0.99)] * 1e6, 1),
          "recall_at_10": round(found / (K * len(queries)), 4)})

    # Interleaved, so drift in the machine's load hits both alike.
    with_vector, without = [], []
    for j, vector in enumerate(extra):
        for times, value, i in ((with_vector, vector, args.vectors + j), (without, None, 10_000_000 + j)):
            start = time.perf_counter()
            engine.write(i, value)
            times.append(time.perf_counter() - start)
    indexed, plain = statistics.median(with_vector), statistics.median(without)
    emit({"phase": "writes", "indexed_us": round(indexed * 1e6, 1), "plain_us": round(plain * 1e6, 1),
          "index_cost_us": round((indexed - plain) * 1e6, 1)})
    engine.close()


if __name__ == "__main__":
    main()
