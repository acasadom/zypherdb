"""Community detection on a larger random graph than the Zig tests use."""

import random

import pytest

from zypherdb import Database


@pytest.fixture
def planted(tmp_path):
    """Four groups of 25 nodes: dense inside, a few relationships between."""
    rng = random.Random(7)
    with Database(str(tmp_path)) as db:
        db.query("UNWIND range(0, 99) AS i CREATE (:P {i: i, group: i / 25})")
        pairs = []
        for a in range(100):
            for b in range(a + 1, 100):
                same = a // 25 == b // 25
                if rng.random() < (0.3 if same else 0.01):
                    pairs.append({"a": a, "b": b})
        db.query(
            "UNWIND $pairs AS p MATCH (a:P {i: p.a}), (b:P {i: p.b}) CREATE (a)-[:R]->(b)",
            {"pairs": pairs},
        )
        yield db, pairs


@pytest.mark.parametrize("procedure", ["algo.louvain", "algo.leiden"])
def test_communities_recover_the_planted_groups(planted, procedure):
    db, pairs = planted
    rows = db.query(f"CALL {procedure}() YIELD node, community RETURN node.i, community")
    community = {i: c for i, c in rows}
    assert len(community) == 100
    # Every community lies inside one group, and there are few of them.
    groups = {}
    for i, c in community.items():
        groups.setdefault(c, set()).add(i // 25)
    assert 4 <= len(groups) <= 8
    assert all(len(g) == 1 for g in groups.values())
    modularity = db.query(f"CALL {procedure}() YIELD modularity RETURN DISTINCT modularity")[0][0]
    assert modularity > 0.5

    if procedure == "algo.leiden":
        # Every community is connected.
        adjacent = {i: set() for i in range(100)}
        for p in pairs:
            adjacent[p["a"]].add(p["b"])
            adjacent[p["b"]].add(p["a"])
        for c in groups:
            members = {i for i, k in community.items() if k == c}
            seen = {min(members)}
            stack = list(seen)
            while stack:
                for other in adjacent[stack.pop()] & members:
                    if other not in seen:
                        seen.add(other)
                        stack.append(other)
            assert seen == members


@pytest.mark.parametrize("procedure", ["algo.louvain", "algo.leiden"])
def test_communities_are_deterministic(planted, procedure):
    db, _ = planted
    query = f"CALL {procedure}() YIELD node, community RETURN node.i, community ORDER BY node.i"
    assert db.query(query) == db.query(query)
