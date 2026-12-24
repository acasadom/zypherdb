"""End-to-end tests for the Python bindings.

Requires the shared library: run `zig build` first, then
`pytest` (or `python -m pytest`) from this directory.
"""

import math
import os
import time

import pytest

from zypherdb import (
    ZypherDBError,
    ArithmeticQueryError,
    ClosedError,
    ConstraintViolationError,
    Database,
    Duration,
    ExternalResourceError,
    IndexPopulatingError,
    InvalidExpressionError,
    NodeNotFoundError,
    Node,
    ParameterMissingError,
    ParseError,
    Path,
    Relationship,
    TypeMismatchError,
    UnknownVariableError,
)


@pytest.fixture
def db(tmp_path):
    with Database(str(tmp_path)) as db:
        yield db


def test_write_and_read(db):
    nid = db.allocate_node_id()
    db.add_node(nid, "Person")
    db.set_property(nid, "name", "Keanu Reeves")
    db.set_property(nid, "born", 1964)
    assert db.query("MATCH (p:Person {name: 'Keanu Reeves'}) RETURN p.born") == [[1964]]


def test_node_id_above_signed_range_is_refused(db):
    db.add_node(2**63 - 1, "Edge")
    for too_large in (2**63, 10_000_000_000_000_000_000, 2**64 - 1):
        with pytest.raises(ValueError):
            db.add_node(too_large, "Imported")
    assert db.query("MATCH (n:Imported) RETURN count(n)") == [[0]]
    assert db.query("MATCH (n:Edge) RETURN id(n)") == [[2**63 - 1]]


def test_top_node_id_leaves_create_working(tmp_path):
    path = str(tmp_path / "db")
    db = Database(path)
    db.add_node(2**63 - 1, "Edge")
    db.query("CREATE (:Fresh)")
    db.close()
    db = Database(path)
    db.query("CREATE (:Fresh)")
    ids = [row[0] for row in db.query("MATCH (n:Fresh) RETURN id(n)")]
    assert len(set(ids)) == 2 and all(i < 2**63 - 1 for i in ids)
    db.close()


def test_edges(db):
    db.add_node(1, "Person")
    db.set_property(1, "name", "Keanu")
    db.add_node(100, "Movie")
    db.set_property(100, "title", "The Matrix")
    db.add_edge(1, 100, "ACTED_IN")
    assert db.query(
        "MATCH (p:Person {name: 'Keanu'})-[:ACTED_IN]->(m:Movie) RETURN m.title"
    ) == [["The Matrix"]]


def test_lists(db):
    assert db.query("RETURN [1, 2, 3]") == [[[1, 2, 3]]]
    assert db.query("RETURN collect('x')") == [[["x"]]]


def test_null(db):
    db.add_node(1, "Person")
    db.set_property(1, "name", "Keanu")
    rows = db.query(
        "MATCH (p:Person) OPTIONAL MATCH (p)-[:KNOWS]->(f:Person) RETURN p.name, f.name"
    )
    assert rows == [["Keanu", None]]


def test_errors(db):
    with pytest.raises(ParseError):
        db.query("MATCH (")
    with pytest.raises(UnknownVariableError):
        db.query("RETURN n.name")
    with pytest.raises(TypeMismatchError):
        db.query("RETURN size(1)")


def test_uniqueness_constraint(db):
    db.query("CREATE CONSTRAINT card_number FOR (c:Card) REQUIRE c.number IS UNIQUE")
    db.query("CREATE (:Card {number: 1})")
    with pytest.raises(ConstraintViolationError, match="card_number") as caught:
        db.query("CREATE (:Card {number: 1})")
    assert caught.value.code == 10
    # The direct API is held to it too.
    db.add_node(50, "Card")
    with pytest.raises(ConstraintViolationError):
        db.set_property(50, "number", 1)
    assert db.query("MATCH (c:Card {number: 1}) RETURN count(c)") == [[1]]


def test_vector_index(db):
    db.query(
        "CREATE VECTOR INDEX docs FOR (d:Doc) ON d.embedding "
        "OPTIONS {indexConfig: {`vector.dimensions`: 3, `vector.similarity_function`: 'euclidean'}}"
    )
    for name, embedding in [("a", [0.0, 0.0, 0.0]), ("b", [1.0, 0.0, 0.0]), ("c", [5, 5, 5])]:
        db.query("CREATE (:Doc {name: $name, embedding: $embedding})", name=name, embedding=embedding)
    rows = db.query(
        "CALL db.index.vector.queryNodes('docs', 2, $q) YIELD node, score RETURN node.name, score",
        q=[0.9, 0.0, 0.0],
    )
    assert [name for name, _ in rows] == ["b", "a"]
    assert rows[0][1] == pytest.approx(1 / (1 + 0.01))
    # SEARCH keeps the closest among those that match, with the vector as a parameter.
    rows = db.query(
        "MATCH (d:Doc) WHERE d.name <> 'b' "
        "SEARCH d IN (VECTOR INDEX docs FOR $q LIMIT 2 OPTIONS {ef: 10}) SCORE AS s RETURN d.name, s",
        q=[0.9, 0.0, 0.0],
    )
    assert [name for name, _ in rows] == ["a", "c"]
    assert rows[0][1] == pytest.approx(1 / (1 + 0.81))
    with pytest.raises(InvalidExpressionError):
        db.query("MATCH (d:Doc) SEARCH d IN (VECTOR INDEX nothing FOR $q LIMIT 1) RETURN d", q=[0.0, 0.0, 0.0])
    # A vector of another length is refused, through the direct API too.
    with pytest.raises(ConstraintViolationError, match="docs") as caught:
        db.query("CREATE (:Doc {embedding: [1.0, 2.0]})")
    assert caught.value.code == 10
    db.add_node(50, "Doc")
    with pytest.raises(ConstraintViolationError):
        db.set_property(50, "embedding", [float("nan"), 0.0, 0.0])
    assert db.check()["ok"]


def vector_index_state(db, name):
    for row in db.query("SHOW VECTOR INDEXES"):
        if row[0] == name:
            return row[7:]
    raise AssertionError(f"no vector index {name}")


def wait_online(db, name):
    # As long as db.awaitIndexes() waits: slow CI runners take over a minute.
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        state, percent, failure = vector_index_state(db, name)
        if state == "ONLINE":
            assert percent == 100 and failure is None
            return
        assert state == "POPULATING" and 0 <= percent < 100
        time.sleep(0.01)
    raise AssertionError(f"vector index {name} still populating")


def test_vector_index_populated_in_the_background(tmp_path):
    with Database(str(tmp_path)) as db:
        db.query(
            "UNWIND range(1, 3000) AS i "
            "CREATE (:Doc {id: i, embedding: [toFloat(i), 1.0, toFloat(i % 7), toFloat(i % 11), 1.0, 2.0, 3.0, 4.0]})"
        )
        db.query("CREATE VECTOR INDEX docs FOR (d:Doc) ON d.embedding OPTIONS {indexConfig: {`vector.dimensions`: 8}}")
        try:
            db.query("CALL db.index.vector.queryNodes('docs', 1, [1, 0, 0, 0, 0, 0, 0, 0]) YIELD node RETURN node")
        except IndexPopulatingError as error:
            assert "still being populated" in str(error)
        db.query("CALL db.awaitIndexes()")
        assert vector_index_state(db, "docs")[0] == "ONLINE"
        rows = db.query("CALL db.index.vector.queryNodes('docs', 5, [1, 1, 1, 1, 1, 1, 1, 1]) YIELD node RETURN node.id")
        assert len(rows) == 5
        assert db.check()["ok"]
        # Closed mid-population, it goes on at the next open.
        db.query("MATCH (d:Doc) SET d.other = d.embedding")
        db.query("CREATE VECTOR INDEX others FOR (d:Doc) ON d.other OPTIONS {indexConfig: {`vector.dimensions`: 8}}")
    with Database(str(tmp_path)) as db:
        wait_online(db, "others")
        assert db.check()["ok"]
        # A bad vector met by population fails the index.
        db.query("CREATE (:Note {embedding: [1, 2]})")
        db.query("CREATE VECTOR INDEX notes FOR (n:Note) ON n.embedding OPTIONS {indexConfig: {`vector.dimensions`: 3}}")
        state, percent, failure = vector_index_state(db, "notes")
        assert state == "FAILED" and percent == 0
        assert "has 2 elements" in failure
        with pytest.raises(InvalidExpressionError, match="failed"):
            db.query("CALL db.index.vector.queryNodes('notes', 1, [1, 2, 3]) YIELD node RETURN node")
        with pytest.raises(InvalidExpressionError, match="failed"):
            db.query("CALL db.awaitIndexes()")


def test_load_csv_reads_only_from_the_import_directory(tmp_path):
    imports = tmp_path / "imports"
    imports.mkdir()
    (imports / "cards.csv").write_text("number,holder\n1001,Ana\n1002,Bo\n", encoding="utf-8")
    (tmp_path / "secret.csv").write_text("x\n", encoding="utf-8")
    with Database(str(tmp_path / "db"), import_directory=str(imports)) as db:
        db.query("LOAD CSV WITH HEADERS FROM 'file:///cards.csv' AS row CREATE (:Card {number: toInteger(row.number), holder: row.holder})")
        assert db.query("MATCH (c:Card) RETURN c.holder ORDER BY c.number") == [["Ana"], ["Bo"]]
        with pytest.raises(ExternalResourceError, match="outside the import directory"):
            db.query("LOAD CSV FROM 'file:///../secret.csv' AS row RETURN row")
    with Database(str(tmp_path / "db2")) as db:
        with pytest.raises(ExternalResourceError, match="LOAD CSV is off"):
            db.query("LOAD CSV FROM 'file:///cards.csv' AS row RETURN row")
    with pytest.raises(ValueError):
        Database(str(tmp_path / "db3"), import_directory=str(tmp_path / "missing"))


def test_json_roundtrip(db):
    # A double quote inside a string, a boolean, and a list survive the JSON path.
    assert db.query("RETURN 'say \"hi\"', true, [1, 2, 3]") == [["say \"hi\"", True, [1, 2, 3]]]


def test_batched_write(db):
    with db.write():
        for i in range(100):
            nid = db.allocate_node_id()
            db.add_node(nid, "Person")
            db.set_property(nid, "id", nid)
    assert db.query("MATCH (n:Person) RETURN count(n)") == [[100]]


def test_write_many_runs_in_one_transaction(db):
    created, counted, opened = db.write_many([
        ("CREATE (d:Door {name: $name}) RETURN d", {"name": "B7"}),
        "MATCH (d:Door) RETURN count(d)",
        ("MATCH (d:Door {name: $name}) SET d.open = true RETURN d.open", {"name": "B7"}),
    ])
    [[door]] = created
    assert door.labels == ("Door",) and door.properties == {"name": "B7"}
    assert counted == [[1]] and opened == [[True]]
    assert db.write_many([]) == []


def test_write_many_takes_more_different_statements_than_the_cache_keeps(db):
    count = 200
    results = db.write_many([f"CREATE (d:Door {{number: {number}}}) RETURN d.number" for number in range(count)])
    assert results == [[[number]] for number in range(count)]
    assert db.query("MATCH (d:Door) RETURN count(d)") == [[count]]
    # The cache went back to its size and still works.
    assert db.write_many(["MATCH (d:Door) RETURN count(d)"] * count) == [[[count]]] * count


def test_write_many_commits_nothing_when_one_fails(db):
    with pytest.raises(ArithmeticQueryError) as failure:
        db.write_many(["CREATE (:Door)", "RETURN 1 / 0"])
    assert failure.value.statement == 1
    with pytest.raises(ParseError) as failure:
        db.write_many(["CREATE (", "CREATE (:Door)"])
    assert failure.value.statement == 0
    for refused in ("CREATE INDEX door_name FOR (d:Door) ON (d.name)", "EXPLAIN MATCH (d) RETURN d",
                    "LOAD CSV FROM 'doors.csv' AS row CREATE (:Door)"):
        with pytest.raises(InvalidExpressionError, match="batch") as failure:
            db.write_many(["CREATE (:Door)", refused])
        assert failure.value.statement == 1
    assert db.query("MATCH (d:Door) RETURN count(d)") == [[0]]
    with pytest.raises(ZypherDBError, match="inside a write"):
        with db.write():
            db.write_many(["CREATE (:Door)"])


def test_write_abort(db):
    with pytest.raises(RuntimeError):
        with db.write():
            db.add_node(1, "Ghost")
            raise RuntimeError("boom")
    # Nothing survived the abort.
    assert db.query("MATCH (n:Ghost) RETURN count(n)") == [[0]]


def test_closed_database_raises(tmp_path):
    # Used to pass a NULL context into the library and segfault the interpreter.
    db = Database(str(tmp_path))
    db.close()
    db.close()  # idempotent
    with pytest.raises(ClosedError):
        db.query("RETURN 1")
    with pytest.raises(ClosedError):
        db.add_node(1, "P")
    with pytest.raises(ClosedError):
        db.allocate_node_id()


def test_int_range_is_enforced(db):
    # ctypes used to truncate silently: 2**70 was stored as 0.
    db.add_node(1, "P")
    db.set_property(1, "max", 2**63 - 1)
    db.set_property(1, "min", -(2**63))
    assert db.query("MATCH (p:P) RETURN p.max, p.min") == [[2**63 - 1, -(2**63)]]
    with pytest.raises(OverflowError):
        db.set_property(1, "big", 2**63)
    with pytest.raises(ValueError):
        db.add_node(-1, "P")
    with pytest.raises(ValueError):
        db.add_node(2**64, "P")


def test_names_longer_than_keys_hold_are_refused(db):
    db.add_node(1, "P")
    db.set_property(1, "a" * 1024, 1)
    with pytest.raises(ValueError, match="longer than 1024 bytes"):
        db.add_node(2, "L" * 1025)
    with pytest.raises(ValueError, match="longer than 1024 bytes"):
        db.set_property(1, "a" * 1025, 1)


def test_property_types(db):
    db.add_node(1, "P")
    db.set_property(1, "flag", True)
    db.set_property(1, "tags", ["a", "b"])
    db.set_property(1, "doc", {"city": "Madrid", "floors": [1, None]})
    assert db.query("MATCH (p:P) RETURN p.flag, p.tags, p.doc.city") == [[True, ["a", "b"], "Madrid"]]
    db.set_property(1, "flag", None)  # removes it
    assert db.query("MATCH (p:P) RETURN p.flag") == [[None]]
    for bad in ([1, "a"], object()):
        with pytest.raises(TypeError):
            db.set_property(1, "x", bad)


def test_floats(db):
    db.add_node(1, "Sensor")
    db.set_property(1, "reading", 21.5)
    db.set_property(1, "offset", 2.0)
    rows = db.query("MATCH (s:Sensor) RETURN s.reading, s.offset, s.reading + 1, 7 / 2, 2 ^ 10, avg(s.reading)")
    assert rows == [[21.5, 2.0, 22.5, 3, 1024.0, 21.5]]
    assert isinstance(rows[0][1], float)
    # An integral float matches the integer it equals.
    assert db.query("MATCH (s:Sensor {offset: 2}) RETURN s.reading") == [[21.5]]
    nan, inf = db.query("RETURN 0.0 / 0.0, 1.0 / 0")[0]
    assert math.isnan(nan) and inf == math.inf


def test_durability_modes(tmp_path):
    with Database(str(tmp_path / "deferred"), durability="deferred") as fast:
        fast.query("UNWIND range(1, 10) AS i CREATE (:Event {n: i})")
        fast.sync()
        assert fast.query("MATCH (e:Event) RETURN count(*)") == [[10]]
    with Database(str(tmp_path / "deferred")) as reopened:
        assert reopened.query("MATCH (e:Event) RETURN count(*)") == [[10]]
    with pytest.raises(ValueError):
        Database(str(tmp_path), durability="sometimes")


def test_temporal_values(db):
    import datetime as dt
    from zoneinfo import ZoneInfo

    (d, t, ldt, zoned, offset, short, long), = db.query(
        "RETURN date('2024-07-02'), time('09:30:00.123456789+02:00'), localdatetime('2024-07-02T09:30'),"
        " datetime('2024-07-02T09:30[Europe/Madrid]'), datetime('2024-07-02T09:30-03:00'),"
        " duration('P1DT2H'), duration('P1M2D')"
    )
    assert d == dt.date(2024, 7, 2) and type(d) is dt.date
    # Microseconds: the nanoseconds are truncated.
    assert t == dt.time(9, 30, 0, 123456, tzinfo=dt.timezone(dt.timedelta(hours=2)))
    assert ldt == dt.datetime(2024, 7, 2, 9, 30) and ldt.tzinfo is None
    assert zoned == dt.datetime(2024, 7, 2, 9, 30, tzinfo=ZoneInfo("Europe/Madrid"))
    assert zoned.tzinfo == ZoneInfo("Europe/Madrid")
    assert offset.utcoffset() == dt.timedelta(hours=-3)
    assert short == dt.timedelta(days=1, hours=2)
    assert long == Duration(months=1, days=2) and str(long) == "P1M2D"

    # datetime-module values go in as parameters, keeping their zone.
    madrid = dt.datetime(2024, 7, 2, 7, 30, tzinfo=dt.timezone.utc).astimezone(ZoneInfo("Europe/Madrid"))
    rows = db.query(
        "RETURN $d + duration('P1D'), $at.hour, $at.timezone, $wait * 2, $month + $month, $local",
        d=dt.date(2024, 7, 2), at=madrid, wait=dt.timedelta(minutes=90), month=Duration(months=1),
        local=dt.time(8, 15),
    )
    assert rows == [[dt.date(2024, 7, 3), 9, "Europe/Madrid", dt.timedelta(hours=3), Duration(months=2), dt.time(8, 15)]]
    # An ambiguous wall-clock time keeps the instant (fold) across the round trip.
    later = dt.datetime(2024, 10, 27, 2, 30, fold=1, tzinfo=ZoneInfo("Europe/Madrid"))
    (back,), = db.query("RETURN $t", t=later)
    assert back.utcoffset() == dt.timedelta(hours=1) and back == later
    # Temporal values are stored as properties.
    db.query("CREATE (:Badge {issued: date('2024-03-01'), shifts: [localtime('09:00'), localtime('18:00')]})")
    (issued, shifts), = db.query("MATCH (b:Badge) RETURN b.issued, b.shifts")
    assert issued == dt.date(2024, 3, 1) and shifts == [dt.time(9), dt.time(18)]
    # Years Python cannot represent are an error; the exact text is available.
    with pytest.raises(ValueError):
        db.query("RETURN date('+20000-01-01')")


def test_iso_temporals(tmp_path):
    with Database(str(tmp_path), temporals="iso") as db:
        assert db.query("RETURN time('09:30:00.123456789+02:00'), date('+20000-01-01')") == [
            ["09:30:00.123456789+02:00", "+20000-01-01"]
        ]


def test_non_ascii_names_use_byte_lengths(db):
    # Lengths used to be counted in characters, truncating the UTF-8 bytes.
    db.add_node(1, "Pérsona")
    db.set_property(1, "año", 2024)
    db.set_property(1, "nombre", "Ñandú")
    db.add_node(2, "Pérsona")
    db.add_edge(1, 2, "CONOCE_Ñ")
    assert db.query(
        "MATCH (a:Pérsona)-[:CONOCE_Ñ]->(b:Pérsona) RETURN a.año, a.nombre"
    ) == [[2024, "Ñandú"]]


def test_mutators_reject_missing_nodes(db):
    db.add_node(1, "P")
    with pytest.raises(NodeNotFoundError):
        db.add_edge(1, 999, "X")
    with pytest.raises(NodeNotFoundError):
        db.set_property(999, "v", 1)
    assert db.query("MATCH (a)-[:X]->(b) RETURN count(*)") == [[0]]


def test_names_that_cannot_be_stored_are_refused(db):
    # 0x00 ends names inside index keys; records hold no empty names.
    db.add_node(1, "")
    db.add_node(2, "P")
    with pytest.raises(ValueError):
        db.add_node(3, "A\x00B")
    with pytest.raises(ValueError):
        db.add_edge(1, 2, "")
    with pytest.raises(ValueError):
        db.add_edge(1, 2, "R\x00S")
    with pytest.raises(ValueError):
        db.set_property(1, "", 1)
    db.set_property(1, "", None)  # removing a missing property does nothing
    with pytest.raises(InvalidExpressionError, match="cannot be empty"):
        db.query("MATCH (n) SET n += $map", map={"": 1})
    with pytest.raises(InvalidExpressionError, match="U\\+0000"):
        db.query("CREATE (:`A\x00B`)")
    assert db.check()["ok"]


def test_query_inside_write_is_refused(db):
    with pytest.raises(ZypherDBError):
        with db.write():
            db.add_node(1, "P")
            db.query("RETURN 1")
    # The batch was aborted.
    assert db.query("MATCH (n) RETURN count(*)") == [[0]]


def test_export_graph(db):
    db.query("CREATE (a:Person {name: 'Ana'})-[:KNOWS {since: 2020}]->(:Person {name: 'Bo'})")
    assert db.export_graph() == {
        "nodes": [
            {"id": 0, "labels": ["Person"], "properties": {"name": "Ana"}},
            {"id": 1, "labels": ["Person"], "properties": {"name": "Bo"}},
        ],
        "relationships": [
            {"id": 0, "source": 0, "target": 1, "type": "KNOWS", "properties": {"since": 2020}},
        ],
    }


def test_check(db):
    db.query("CREATE (a:Person {name: 'Ana'})-[:KNOWS {note: 'from school'}]->(:Person {name: 'Bo'})")
    db.query("CREATE FULLTEXT INDEX notes FOR ()-[r:KNOWS]-() ON EACH [r.note]")
    assert db.check() == {"ok": True, "problem_count": 0, "problems": []}


def test_returns_whole_nodes_and_relationships(db):
    db.query("CREATE (:Person:Admin {name: 'Ana'})-[:KNOWS {since: 2020}]->(:Person {name: 'Bo'})")
    rows = db.query("MATCH (a {name: 'Ana'})-[r]->(b) RETURN a, r, [b]")
    (a, r, [b]), = rows
    assert a == Node(0, ("Admin", "Person"), {"name": "Ana"})
    assert r == Relationship(0, 0, 1, "KNOWS", {"since": 2020})
    assert b == Node(1, ("Person",), {"name": "Bo"})
    # A node the query deleted keeps its id but has no data left to show.
    (gone,), = db.query("MATCH (n {name: 'Bo'}) DETACH DELETE n RETURN n")
    assert gone == Node(1, (), {})


def test_query_parameters(db):
    db.query("CREATE (:Card {id: 123, holder: 'Ana'}), (:Card {id: 456, holder: 'Bo'})")
    assert db.query("MATCH (c:Card {id: $card}) RETURN c.holder", card=123) == [["Ana"]]
    assert db.query("MATCH (c:Card) WHERE c.id IN $ids RETURN c.holder", {"ids": (456,)}) == [["Bo"]]
    # A Cypher parameter may be called `text` or `parameters`: no clash.
    assert db.query("RETURN $text, $parameters", text="t", parameters=1) == [["t", 1]]
    with pytest.raises(ParameterMissingError):
        db.query("RETURN $absent")
    # Checked before the query runs: also when no row would reach it.
    with pytest.raises(ParameterMissingError):
        db.query("MATCH (c:Card {id: 0}) SET c.holder = $absent")
    assert db.query("RETURN $x, $x * 2", x=1.5) == [[1.5, 3.0]]
    # No JSON in between: NaN and infinities travel as they are.
    nan, inf = db.query("RETURN $nan, $inf", nan=float("nan"), inf=float("inf"))[0]
    assert math.isnan(nan) and inf == math.inf
    with pytest.raises(OverflowError):
        db.query("RETURN $x", x=[2**64])


def test_arithmetic(db):
    assert db.query("RETURN 1 + 2 * 3, -7 / 2, 'n' + 1") == [[7, -3, "n1"]]
    with pytest.raises(ArithmeticError):  # ArithmeticQueryError is one
        db.query("RETURN 1 / 0")
    with pytest.raises(ArithmeticQueryError):
        db.query("RETURN 9223372036854775807 + 1")


def test_maps(db):
    assert db.query("RETURN {b: 1, a: [true]}") == [[{"a": [True], "b": 1}]]
    assert db.query("RETURN $m.zone, $m['floors'][0]", m={"zone": "Z1", "floors": [3]}) == [["Z1", 3]]
    with pytest.raises(TypeError):
        db.query("RETURN $m", m={1: "x"})


def test_paths(db):
    db.query("CREATE (:G {n: 'a'})-[:IN]->(:G {n: 'b'})-[:IN]->(:G {n: 'c'})")
    (path,), = db.query("MATCH p = (:G {n: 'a'})-[:IN*]->(:G {n: 'c'}) RETURN p")
    assert isinstance(path, Path)
    assert [n.properties["n"] for n in path.nodes] == ["a", "b", "c"]
    assert [r.type for r in path.relationships] == ["IN", "IN"]


def test_table_procedures(db):
    # The hook the openCypher TCK runner defines its test procedures with.
    db._define_procedure("test.city", [("name", "STRING?"), ("id", "INTEGER?")], [("city", "STRING?")],
                         [["Ana", 1, "Madrid"], ["Ana", 2, "Lyon"], [None, 1, "Nowhere"]])
    db._define_procedure("test.nothing", [], [], [])
    assert db.query("CALL test.city('Ana', 2)") == [["Lyon"]]
    assert db.query("CALL test.city(null, 1) YIELD city RETURN city") == [["Nowhere"]]
    assert db.query("CALL test.city", name="Ana", id=1) == [["Madrid"]]
    db.query("CREATE (:P), (:P)")
    assert db.query("MATCH (p:P) CALL test.nothing() RETURN count(p)") == [[2]]
    with pytest.raises(ZypherDBError):
        db.query("CALL test.city(true, 1)")
    with pytest.raises(ZypherDBError):
        db.query("CALL test.city YIELD city RETURN city", name="Ana", id=1)


@pytest.mark.skipif(os.name == "nt", reason="Windows has no file modes")
def test_the_files_of_a_database_are_its_owners_only(tmp_path):
    previous = os.umask(0o022)
    try:
        path = tmp_path / "db"
        with Database(str(path), serve="127.0.0.1:0", token="a long random secret") as db:
            db.query("CREATE ()")
            files = [entry for entry in path.iterdir() if entry.is_file()]
            assert files
            for entry in files:
                assert entry.stat().st_mode & 0o077 == 0, entry.name
    finally:
        os.umask(previous)
