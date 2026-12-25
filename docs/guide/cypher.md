# Cypher reference

ZypherDB speaks **openCypher**, the query language of graph databases. It adds a few extensions and
leaves out a few features; both are listed below. This page is the complete reference, and the
[tutorial](../tutorial/01-getting-started) introduces each feature by example.

## Lexical structure

- **Keywords** are case-insensitive: `MATCH` and `match` are the same keyword. **Identifiers** are
  case-sensitive; that covers variables, labels, relationship types and property names. Write an
  identifier that has spaces or symbols between backticks: `` (`my node`:`Floor 3`) ``. A label,
  relationship type, property name or index name cannot be empty, be longer than 1024 bytes or
  contain the character U+0000 (writes and schema commands refuse it; this also covers keys of a
  map in `SET n += $map`).
- **Strings** use single or double quotes (`'Ana'`, `"Ana"`), with backslash escapes: `\'`, `\"`,
  `\\`, `\n`, `\t`, `\r`, `\b`, `\f`, and `\uXXXX` or `\UXXXXXXXX` for a code point. A `\u` or `\U`
  without its hexadecimal digits, or not a code point, is a syntax error; any other backslash stays
  as it is (`'\q'` is the two characters `\q`).
- **Numbers**:
  - integers in decimal, hexadecimal (`0x1F`) or octal (`0o17`);
  - floats (`1.5`, `.5`, `1e3`, `2.5e-3`).
- **Comments**: `// to the end of the line` and `/* … */`.
- **Parameters**: `$name` is a value passed with the query (in Python,
  `db.query(text, name=value)`). A parameter is always a value; it cannot stand for a label, a type
  or a property name. Every parameter the query names must be passed (as `null` if need be): a
  missing one fails before the query runs, as in Neo4j, even if no row would reach it. `EXPLAIN`
  plans without running, so it needs none.

## Clauses

A query is a pipeline of clauses. Each clause receives the rows of the clause before it and passes
its own rows on; the first clause receives one empty row.

| Clause | What it does |
| --- | --- |
| `MATCH pattern, … [WHERE condition]` | extends each row with every match of the patterns that passes the condition; comma-separated patterns are matched together |
| `OPTIONAL MATCH …` | like `MATCH`, but keeps a row that has no match, with its new variables set to `null` (an outer join) |
| `MATCH … SEARCH x IN (VECTOR INDEX name FOR vector [WHERE condition] LIMIT k [OPTIONS {ef: n}]) [SCORE AS s] [WHERE condition]` | for each row, keeps the `k` entities `x` closest to `vector` among those the `MATCH` (and the `WHERE`s before `SCORE AS`) give: see [Vector search](#vector-search) |
| `UNWIND list AS x` | produces one row per element of the list (no row for an empty list or `null`) |
| `LOAD CSV [WITH HEADERS] FROM url AS row [FIELDTERMINATOR ';']` | one row per record of a CSV file: a list of strings, or with headers a map from each header to its field; an empty field is `null`, a quoted one (`""`) the empty string. It reads only from the **import directory** the database was opened with (off without one): `file:///people.csv` is `people.csv` in it, and `..` or a symbolic link out of it is refused, as is any other scheme (`http`). Values are strings: convert them (`toInteger(row.card)`). A failure is error code 11 (`ExternalResourceError` in Python). `linenumber()` and `file()` are not supported |
| `CALL procedure(arguments) [YIELD column [AS name], … \| *] [WHERE condition]` | runs a [procedure](#procedures) for each row; each row it returns extends the row with the yielded columns |
| `FOREACH (x IN list \| clause …)` | runs the updating clauses (`CREATE`, `MERGE`, `SET`, `DELETE`, `REMOVE`, `FOREACH`) once per element, with `x` bound to it; `null` has no element. The rows go on unchanged, and what the clauses bind stays inside |
| `CALL { query }`, `CALL (a, b) { query }` | runs the subquery for each row, in turn (a row sees what the subquery wrote for the rows before it). It sees the row's variables only if it imports them: a first `WITH a, b` (or `WITH *`), which `CALL (a, b)` / `CALL (*)` write for you. Each row its `RETURN` returns extends the row with the returned columns, which must be named (`AS`) and new; a subquery without `RETURN` (one that writes) keeps the row once. `IN TRANSACTIONS` and `UNION` inside are not supported |
| `WITH items [ORDER BY …] [SKIP n] [LIMIT n] [WHERE condition]` | projects the rows like `RETURN` (aggregating, sorting, paging) and continues; only the projected names remain |
| `CREATE pattern, …` | creates the nodes and relationships of the pattern; a node already bound is reused as it is, and `CREATE p = …` binds the path created |
| `MERGE pattern [ON CREATE SET …] [ON MATCH SET …]` | matches the whole pattern, and each match becomes a row (with `ON MATCH SET` applied); if nothing matches, creates the whole pattern (with `ON CREATE SET` applied) |
| `SET item, …` | `n.prop = v` sets one property; `n = map` replaces all properties; `n += map` adds and changes properties (a `null` entry removes one); `n:Label` adds labels. The target may be any expression that gives a node or relationship (`SET (CASE WHEN … THEN a ELSE b END).prop = v`); a `null` target does nothing |
| `REMOVE item, …` | removes a property (`n.prop`) or labels (`n:Label:Other`) |
| `DELETE x, …` / `DETACH DELETE x, …` | deletes nodes, relationships and paths, given by any expression (`DELETE paths[0]`; `null` is ignored). It deletes every relationship it is given before any node, and deleting a node that still has relationships needs `DETACH`, which deletes those relationships too |
| `RETURN [DISTINCT] items [ORDER BY …] [SKIP n] [LIMIT n]` | produces the result of the query |
| `query UNION query`, `query UNION ALL query` | combines the rows of both parts (`UNION` drops duplicates, `UNION ALL` keeps them); both parts return the same column names |

- Clauses chain in any number and order, with these rules:
  - after a writing clause, a `WITH` must come before reading again (`MATCH`, `UNWIND`, `CALL`);
  - `RETURN` comes last;
  - a query ends with `RETURN` or with a writing clause;
  - a `CALL` without `YIELD` (or with `YIELD *`) ends the query, and its rows are the result. So
    does a `CALL … YIELD` that is the whole query. Inside a longer query, a `CALL` names the
    columns it uses with `YIELD`.
- `RETURN *` and `WITH *` project every variable in scope, in name order; more items may follow
  (`RETURN *, n.name AS name`).
- The `WHERE` of a `WITH` filters the projected rows before `DISTINCT`, `ORDER BY`, `SKIP` and
  `LIMIT` apply. When the `WITH` does not aggregate, its `WHERE` can also use the variables from
  before the `WITH`.
- `ORDER BY x [ASC | ASCENDING | DESC | DESCENDING], …` sorts the rows, ascending by default.
  Ascending order puts `null`s last. `SKIP` and `LIMIT` take an integer expression or a parameter.
- `ORDER BY` uses the projected names, and, when the projection neither aggregates nor is
  `DISTINCT`, the variables from before it too. A part of an `ORDER BY` expression that repeats a
  projected expression reads its column: `WITH a.name AS name, count(*) AS c ORDER BY a.name` sorts
  by `name`.
- A query is checked before it runs. It fails with an error, and changes nothing, when it:
  - uses a variable that is not defined;
  - `CREATE`s or `MERGE`s a bound node alone or with new labels or properties, or a bound
    relationship;
  - `MERGE`s a relationship without exactly one type;
  - aggregates in a `WHERE` or in a procedure's arguments;
  - names two columns of one projection alike, or two `YIELD` columns alike;
  - after `DISTINCT`, sorts by something that is not projected.
- A whole query is one transaction, `UNION` included: either all of its writes are kept or none
  are.

## Patterns

```text
(n:Label1:Label2 {prop: value, …})                 a node: variable, labels, property equalities
-[r:TYPE {prop: value, …}]->   <-[r:TYPE]-   -[r]-  a relationship: outgoing, incoming, either way
-->   <--   --                                     anonymous relationships
-[:A|B]->                                          one of several types
-[*]->  -[*2]->  -[*1..3]->  -[*..3]->  -[*0..]->  variable length: 1+, exactly 2, 1 to 3, up to 3, 0+
path = (a)-[:TYPE*]->(b)                           a path variable
path = shortestPath((a)-[:TYPE*]-(b))              only a shortest path between a and b
path = allShortestPaths((a)-[*..10]->(b))          every shortest path between them
```

- Every part is optional: `()` is a node with no variable, label or properties, and a relationship
  without a type matches any type.
- A node with several labels must have all of them.
- `{prop: value}` is an equality test on the property. When the value is a constant or a
  parameter and an index covers the node's label and the property (see
  [schema commands](#schema-commands)), ZypherDB answers it with an index seek.
- A variable-length relationship binds its variable to the list of the path's relationships, in
  pattern order. `*0..` includes the start node itself.
- Within one `MATCH`, each relationship is used at most once, so a path never goes back over the
  same relationship.
- Each relationship has an id of its own (`id(r)`), so two nodes may be joined by several
  relationships of one type (parallel ones), each matched, changed and deleted on its own.
- `shortestPath` and `allShortestPaths` take a pattern of one variable-length relationship
  (`*`, `*..n`, or `*0..` to include the start). For each pair of end nodes they keep one
  shortest path, or every path of the shortest length; an unbound end gets a path to each node
  reached. When the `WHERE` reads the path (its variable, or the relationship list), the result
  is the shortest path the `WHERE` keeps: paths are then tried by increasing length, which
  explores every path up to that length (bound it with `*..n` on large graphs). Otherwise a
  breadth-first search finds them, in time proportional to the part of the graph it reaches.

## Expressions

### Values and access

The literals are:

- numbers;
- strings;
- `true`, `false` and `null`;
- lists, such as `[1, 'a', [2]]`;
- maps, such as `{name: 'Ana', floors: [1, 2]}`.

| Form | Meaning |
| --- | --- |
| `x.key` | a property of a node or relationship, or an entry of a map; `null` if missing |
| `x[i]` | a list element (a negative index counts from the end, an index out of range gives `null`), or a map entry by a string key |
| `x[from..to]` | a list slice; either end may be left out, and negative values count from the end; a `null` end gives `null` |
| `n:Label`, `n:A:B` | true if the node has every label (`null` for `null`) |
| `n {.name, .*, key: expression, variable}` | a map projection: the map built from the selectors, in order — a property (`.name`, `null` if missing), every property (`.*`), a computed entry, or a variable under its own name. It works on nodes, relationships and maps; on `null` it gives `null` |

### Operators, by precedence (tightest first)

| Operators | Meaning |
| --- | --- |
| `.key`, `[…]` | access (see above) |
| unary `-`, `+` | sign |
| `^` | power; the result is always a float (`-2 ^ 2` is `4.0`) |
| `*`, `/`, `%` | arithmetic. Two integers give an integer: `/` truncates, and overflow or division by zero is an error. With a float operand the result is a float, following IEEE 754 (`1.0 / 0` is infinity) |
| `+`, `-` | arithmetic. `+` also joins strings (`'a' + 1` is `'a1'`), joins lists, and appends an element to a list. A temporal value `±` a duration gives a temporal value |
| `IS NULL`, `IS NOT NULL`, `STARTS WITH`, `ENDS WITH`, `CONTAINS`, `IN` | tests; `IN` is list membership and handles `null` |
| `text =~ pattern` | true if the **whole** string matches the regular expression (Java's syntax, as in Neo4j); `null` if either side is `null` or not a string. Supported: classes, `\d \w \s` and their negations, `^ $ \b`, groups, `\|`, quantifiers (greedy, lazy, possessive), `\Q…\E`, and the flags `(?i)` (case-insensitive, with Unicode's case folding) and `(?s)`. Not supported (an error): backreferences, lookahead and lookbehind. Matching takes time proportional to the text times the pattern, never more |
| `=`, `<>`, `<`, `<=`, `>`, `>=` | comparison; comparisons chain, so `a < b <= c` means `a < b AND b <= c` |
| `NOT` | |
| `AND` | |
| `XOR` | |
| `OR` | |

- **Equality**:
  - numbers compare by value (`1 = 1.0`);
  - `NaN` equals nothing;
  - lists and maps compare element by element;
  - values of different types are never equal.
- **Ordering** (`<` and the others) is defined between:
  - numbers;
  - strings, by code point;
  - booleans (`false < true`);
  - lists, element by element;
  - temporal values of the same type. Date-times and times compare by the instant they denote.

  Ordering any other pair of values gives `null`.
- **`null`** means unknown. An operator with a `null` operand gives `null`, so `null = null` is
  `null`. The exceptions are `IS NULL`, and `AND`/`OR` when the other operand decides the result
  (`false AND null` is `false`). `WHERE` keeps a row only when its condition is `true`.

### Conditionals, comprehensions and subqueries

| Form | Meaning |
| --- | --- |
| `CASE WHEN cond THEN v … [ELSE v] END` | the value of the first branch whose condition is true (`null` if none is and there is no `ELSE`) |
| `CASE x WHEN a THEN v … [ELSE v] END` | the value of the first branch whose value equals `x` |
| `[x IN list WHERE cond \| expr]` | list comprehension (`WHERE` and `\| expr` are optional) |
| `any`, `all`, `none`, `single(x IN list WHERE cond)` | quantifiers, three-valued when `null` is involved |
| `[path = (a)-->(b) WHERE cond \| expr]` | pattern comprehension: `expr` for each match of the pattern |
| `(a)-[:T]->(b)` in a `WHERE` | pattern predicate: true if the pattern has a match; it cannot bind new variables |
| `EXISTS { pattern [WHERE cond] }`, `EXISTS { query }` | true if the pattern has a match, or the subquery a row. The subquery is any query that only reads (`MATCH`, `OPTIONAL MATCH`, `UNWIND`, `WITH`, `CALL`, `RETURN`), run from the current row: it sees the variables in scope, and what it binds or aggregates stays inside it. A `RETURN count(*)` always has a row |
| `COUNT { pattern [WHERE cond] }`, `COUNT { query }` | the number of matches of the pattern, or of rows of the subquery (the same forms as `EXISTS`); an integer per row, not an aggregate |
| `$name` | a parameter |

### Nesting depth

A statement nests at most 256 levels deep. Each bracket, `NOT`, sign and operator of a chain
(`a OR b OR c` is two levels) is a level, a `CALL { }` subquery is two, and the clause around an
expression takes a few. A deeper statement is a parse error (`ParseError` in Python): `the
statement is nested too deeply`. For a long list of alternatives, write `x IN [a, b, c, …]`
instead of `x = a OR x = b OR …`. Groups in a full-text query and in a regular expression (`=~`)
nest at most 256 deep too.

## Functions

Function names are case-insensitive. A function returns `null` when given a `null` argument,
unless noted otherwise. Calling an unknown function, or passing the wrong number of arguments, fails
before the query runs.

| Group | Functions |
| --- | --- |
| Lists | `size(list)`, `head`, `last`, `tail`, `reverse`, `range(start, end[, step])`, `keys(map or entity)` |
| Strings | `size(text)` (counts code points), `toLower`, `toUpper` (full Unicode case mappings: `toUpper('straße')` is `'STRASSE'`), `trim`, `lTrim`, `rTrim`, `replace(text, search, replacement)`, `substring(text, start[, length])`, `split(text, delimiter)`, `reverse` |
| Conversion | `toString`, `toInteger` (truncates a float; `null` for a string that is not a number), `toFloat`, `toBoolean` |
| Numbers | `abs`, `sign`, `round(x[, precision[, mode]])` (a float; without a mode halves round up at precision 0 and away from zero with a precision, as in Neo4j; mode `UP`, `DOWN`, `CEILING`, `FLOOR`, `HALF_UP`, `HALF_DOWN` or `HALF_EVEN`), `floor`, `ceil`, `sqrt`, `exp`, `log`, `log10`, `sin`, `cos`, `tan`, `cot`, `asin`, `acos`, `atan`, `atan2`, `degrees`, `radians`, `haversin`, `pi()`, `e()`, `rand()` |
| Null | `coalesce(x, …)` returns the first argument that is not `null`; `exists(n.property)` is true if the property is set (the same as `n.property IS NOT NULL`; its argument must be a property) |
| Graph | `id(entity)`, `labels(node)`, `type(relationship)`, `properties(entity)` (a map), `startNode(r)`, `endNode(r)` |
| Paths | `length(path)`, `nodes(path)`, `relationships(path)` |
| Vectors | `vector.similarity.cosine(a, b)`, `vector.similarity.euclidean(a, b)`: see [Vector search](#vector-search) |
| Temporal | see [Temporal values](#temporal-values) |

Nodes and relationships have ids of their own, each counted from 0: a node and a relationship may
have the same `id()`.

## Aggregation

The aggregates are:

- `count(x)` and `count(*)`;
- `sum(x)`, an integer unless a float is summed;
- `avg(x)`, `min(x)`, `max(x)`;
- `collect(x)`, which builds a list;
- `stDev(x)` and `stDevP(x)`, the sample and population standard deviation;
- `percentileDisc(x, p)` and `percentileCont(x, p)`, the percentile `p` (between 0 and 1) of the
  numbers: the nearest value, or one interpolated between the two nearest.

Each aggregate accepts `DISTINCT` to use each value only once: `count(DISTINCT x)`.

- In `RETURN` or `WITH`, every item that has no aggregate is a **grouping key**, and the result has
  one row per distinct combination of keys. Without keys, all rows form one group. An empty input
  still gives that one row: `count` is 0, `sum` is 0, and the other aggregates give `null` or `[]`.
- Aggregates skip `null` values; `count(*)` counts rows.
- An aggregate can appear inside an expression (`count(*) + 1`, `sum(x) * 100 / count(*)`). Outside
  its aggregates, such an expression may only use constants, parameters, and grouping keys that are
  themselves projected.
- `ORDER BY` may use the names the projection defines and the aggregates it computes.

## Values and properties

The value types are:

- `null`, booleans, integers (64-bit), floats (64-bit) and strings (UTF-8);
- lists and maps;
- nodes, relationships and paths;
- the six temporal types.

A **property** of a node or relationship may hold:

- a boolean, number, string or temporal value;
- a list whose elements share one of those types (integers and floats count as one type);
- a map.

Setting a property to `null` removes it.

**Documents** (maps stored as properties) are a ZypherDB extension, since openCypher does not store
maps. A document may nest maps and lists of any values, `null`s included, but it cannot contain
nodes, relationships or paths.

- Read its fields with the usual operators: `n.doc.address.city`.
- An index on a document property indexes the whole document, for equality. A field inside a
  document can have an index of its own (`CREATE INDEX FOR (p:Person) ON (p.emergency.relation)`,
  see [schema commands](#schema-commands)); without one, a condition on the field is checked by
  reading each candidate.

`tests/tck/deviations.txt` lists the TCK scenarios where this extension gives a different answer
from standard openCypher.

## Temporal values

| Type | Text form | Constructor |
| --- | --- | --- |
| date | `2025-03-10` | `date(…)` |
| local time | `09:30:00.5` | `localtime(…)` |
| time | `09:30+01:00` | `time(…)` |
| local date-time | `2025-03-10T09:30` | `localdatetime(…)` |
| date-time | `2025-03-10T09:30+01:00[Europe/Madrid]` | `datetime(…)` |
| duration | `P1M2DT3H` | `duration(…)` |

**Constructors** take one of:

- an ISO 8601 string (dates also as `2015-W30-2`, `2015-202` or `20150721`);
- a map of fields (below);
- another temporal value, which is converted;
- no argument, which gives the current time. That time is the same throughout one statement:
  - `date.statement()` and `date.transaction()` (and the same for the other types) also give it;
  - `date.realtime()` and the like read the clock each time.

The **maps** a constructor accepts:

- dates: `{year, month, day}`, `{year, week, dayOfWeek}`, `{year, ordinalDay}`, or
  `{year, quarter, dayOfQuarter}`. `{date: d, …}` changes some fields of a base date `d`.
- times: `{hour, minute, second, millisecond, microsecond, nanosecond}`. `{time: t, …}` changes
  some fields of a base time `t`.
- zones: `timezone: '+01:00'` or `timezone: 'Europe/Madrid'`. On a value that already has a zone it
  converts, giving the same instant elsewhere; on a value without a zone it places the value in that
  zone.
- durations: any of `years`, `quarters`, `months`, `weeks`, `days`, `hours`, `minutes`, `seconds`,
  `milliseconds`, `microseconds` and `nanoseconds`. Fractional values are allowed (`{days: 1.5}`).

**Components** are read like properties (`d.year`):

- dates and date-times: `year`, `quarter`, `month`, `week`, `weekYear`, `day`, `ordinalDay`,
  `dayOfWeek` (1 = Monday), `weekDay`, `dayOfQuarter`;
- times and date-times: `hour`, `minute`, `second`, `millisecond`, `microsecond`, `nanosecond`;
- values with a zone: `timezone`, `offset`, `offsetMinutes`, `offsetSeconds`;
- date-times also: `epochSeconds`, `epochMillis`;
- durations: `years`, `quarters`, `months`, `weeks`, `days`, `hours`, `minutes`, `seconds`,
  `milliseconds`, `microseconds`, `nanoseconds`. The remainders are `quartersOfYear`,
  `monthsOfQuarter`, `monthsOfYear`, `daysOfWeek`, `minutesOfHour`, `secondsOfMinute`,
  `millisecondsOfSecond`, `microsecondsOfSecond`, `nanosecondsOfSecond`.

**Functions**:

- `duration.between(a, b)` gives the months, then the days, then the time that remains.
- `duration.inMonths`, `duration.inDays` and `duration.inSeconds` give the difference in a single
  unit.
- `date.truncate(unit, value[, map])` truncates a value, and the other temporal types have the same
  function. The units are `millennium`, `century`, `decade`, `year`, `weekYear`, `quarter`, `month`,
  `week`, `day`, `hour`, `minute`, `second`, `millisecond`, `microsecond`.
- `datetime.fromepoch(seconds, nanoseconds)` and `datetime.fromepochmillis(milliseconds)` build a
  date-time from the Unix epoch.

**Arithmetic and comparison**:

- A temporal value plus or minus a duration: the months and days move the calendar, and the time
  part moves the clock. For example, `date('2025-01-31') + duration('P1M')` is `2025-02-28`.
- Durations add and subtract, and multiply or divide by numbers.
- Values of the same type compare in time. Durations compare only for equality.

Precision is the nanosecond, and years range over ±999,999,999. The default time zone is UTC. Named
zones (`Europe/Madrid`, matched exactly, case included) come from the IANA time zone database
embedded in ZypherDB (`vendor/tzdata`), not the system's, so a zone's history is the same on every
machine.

## Procedures

| Procedure | Yields | What it returns |
| --- | --- | --- |
| `db.labels()` | `label` | the labels some node carries |
| `db.relationshipTypes()` | `relationshipType` | the types some relationship has |
| `db.index.fulltext.queryNodes(index, query[, options])` | `node`, `score` | the nodes of a [full-text index](#full-text-search) that match `query`, best first |
| `db.index.fulltext.queryRelationships(index, query[, options])` | `relationship`, `score` | the same, for an index of relationships |
| `db.index.fulltext.listAvailableAnalyzers()` | `analyzer`, `description` | the full-text analyzers |
| `db.index.vector.queryNodes(index, k, vector)` | `node`, `score` | the `k` nodes of a [vector index](#vector-search) closest to `vector`, best first |
| `db.index.vector.queryRelationships(index, k, vector)` | `relationship`, `score` | the same, for an index of relationships |
| `db.awaitIndexes([seconds])` | nothing | waits until no [vector index](#vector-search) is being populated |
| `algo.pageRank([options])` | `node`, `score` | the [PageRank](#graph-algorithms) of each node, in node-id order |

Procedure names are case-sensitive, as in Neo4j. The `options` of a full-text query are a map with
`skip` and `limit`, non-negative integers.

A `CALL` that is the whole query may leave out the parentheses: `CALL db.labels`. A procedure that
takes arguments then takes each one from the query parameter of the same name.

## Schema commands

As in Neo4j, a property is indexed only when an index is created for it: `CREATE INDEX` for
equality and range lookups, `CREATE FULLTEXT INDEX` for words, `CREATE VECTOR INDEX` for
nearest neighbours. Constraints keep values unique.
Each schema command is a statement of its own:

```text
CREATE FULLTEXT INDEX name [IF NOT EXISTS]
  FOR (n:Label1|Label2) ON EACH [n.property1, n.property2]
  [OPTIONS {indexConfig: {`fulltext.analyzer`: 'spanish'}}]

CREATE FULLTEXT INDEX name [IF NOT EXISTS]
  FOR ()-[r:TYPE1|TYPE2]-() ON EACH [r.property]
  [OPTIONS {...}]

CREATE [RANGE | TEXT] INDEX [name] [IF NOT EXISTS]
  FOR (n:Label) ON (n.property)             -- or FOR ()-[r:TYPE]-() ON (r.property)
                                            -- or a document field: ON (n.property.field)

CREATE VECTOR INDEX [name] [IF NOT EXISTS]
  FOR (n:Label) ON n.property               -- or FOR ()-[r:TYPE]-() ON r.property
  OPTIONS {indexConfig: {`vector.dimensions`: 384, `vector.similarity_function`: 'cosine',
                         `vector.hnsw.ef_search`: 100}}

CREATE CONSTRAINT [name] [IF NOT EXISTS]
  FOR (n:Label) REQUIRE n.property IS UNIQUE  -- or REQUIRE (n.a, n.b) IS UNIQUE

DROP INDEX name [IF EXISTS]
DROP CONSTRAINT name [IF EXISTS]

SHOW [FULLTEXT | RANGE | VECTOR] INDEXES
SHOW CONSTRAINTS
```

- Indexes and constraints share one namespace of names. Without a name, `CREATE INDEX` and
  `CREATE CONSTRAINT` make one of what they are on (`index_Card_number`,
  `constraint_Door_building_number`).
- `IF NOT EXISTS` makes `CREATE` do nothing when the name is taken. Otherwise a taken name is an
  error. `IF EXISTS` does the same for `DROP`. `DROP INDEX` of a constraint (or `DROP CONSTRAINT`
  of an index) is an error.
- A full-text node index covers the nodes with any of the labels; a relationship index covers
  the relationships of any of the types. `CREATE` indexes what the graph holds already. From then
  on, every change keeps the index current, in the transaction that makes it.
  `fulltext.eventually_consistent` is accepted in `indexConfig` and has no effect, since ZypherDB's
  indexes are always current.
- A `RANGE` index (a `TEXT` index, or one with no kind, is the same) is on one label and one
  property, or one relationship type and one property. Queries use it to find nodes by an
  equality on the property (`{id: $id}`, `WHERE n.id = $id`), or by a range of numbers, strings,
  dates, times or date-times (`WHERE n.age > 60`), when the pattern's node has the label; a node without a label is found
  by reading every node, as in Neo4j. A relationship's index serves equalities on a relationship
  with that single type. An index on several properties is refused: create one per property. Its
  `OPTIONS` are ignored.
- **Document fields** (a ZypherDB extension): `ON (n.emergency.relation)` indexes the field
  `relation` of the map in `n.emergency`, at any depth. A node whose property is not a map, or
  has no such field, is not in the index. `WHERE n.emergency.relation = $r` and ranges on the
  field use it.
- A uniqueness constraint's own index also serves lookups on the constraint's first property.
- Long values are indexed by their first 512 bytes and checked whole, so any value can be
  indexed. For the size limits on names and values, see
  [storage: limits](storage.md#limits).
- **Uniqueness constraints** are on one node label, and one property or several together. A
  write that would give a node of that label the same values as another (by `CREATE`, `SET`,
  `MERGE`, a new label, or the Python and C write functions) fails with a constraint violation
  (`ConstraintViolationError` in Python, error code 10), and its query writes nothing. A node
  without one of the properties is not concerned. The check is made at each write, so swapping
  two nodes' values in one query fails. `CREATE CONSTRAINT` fails if the graph already has
  duplicates. Neo4j 4's `CREATE CONSTRAINT ON (n:Label) ASSERT n.p IS UNIQUE` is accepted too.
  Other constraints (`IS NOT NULL`, `IS NODE KEY`, on relationships) are not supported.
- `SHOW INDEXES` returns one row per index: `name`, `type` (`FULLTEXT`, `RANGE` or `VECTOR`; a `TEXT` index
  is listed as `RANGE`, since it is one), `entityType`
  (`NODE` or `RELATIONSHIP`), `labelsOrTypes`, `properties`, `owningConstraint`, `options`. As in
  Neo4j 5, a uniqueness constraint's own index is listed: a `RANGE` index named as the
  constraint, with the constraint's name in `owningConstraint` (null for the others), on the
  constraint's first property (the one its keys hold); `DROP INDEX` refuses it, `DROP CONSTRAINT`
  drops both. `SHOW VECTOR INDEXES` adds three columns: `state` (`POPULATING`, `ONLINE` or
  `FAILED`), `populationPercent` (100 once online) and `failureMessage` (null but for a failed
  index). `SHOW CONSTRAINTS` returns `name`, `type` (`UNIQUENESS`), `entityType`,
  `labelsOrTypes`, `properties`, `ownedIndex`.

## Full-text search

A full-text index keeps the words of a node's or relationship's text properties. A property is
indexed when it holds a string or a list of strings; other values are skipped.

**Analyzers** decide what the words are:

| Analyzer | Words |
| --- | --- |
| `standard` (the default) | split at anything not a letter, digit or mark; case-folded; accents and compatibility forms removed (`Contención` → `contencion`, `ﬁ` → `fi`, `ß` → `ss`) |
| `spanish` | as `standard`, without Spanish stop words (`de`, `la`, `los`…), each word reduced to its stem (`contenciones` → `contencion`) |
| `english` | as `standard`, without English stop words (`the`, `of`…), each word reduced to its stem (`running` → `run`) |

- An apostrophe between letters stays inside a word (`O'Neill`).
- The stemmers are Snowball's: Porter2 for English, and Snowball's Spanish algorithm.
- A query is analyzed with its index's analyzer.

**Query syntax** is the part of Lucene's that Neo4j accepts:

| Query | Matches |
| --- | --- |
| `contención biológica` | either word: clauses are optional by default |
| `"nivel 3"` | the phrase, its words in a row in one property (a stop word in it leaves its gap) |
| `conten*` | words that start with `conten` |
| `contencion~`, `contencion~1` | words up to 2 (or 1) edits away; compared stem to stem in a language index |
| `+bsl -animal` | `bsl` required, `animal` excluded |
| `a AND b`, `a OR b`, `NOT a` (also `&&`, `\|\|`, `!`) | the same with words |
| `title:contención` | in the property `title` only |
| `(a OR b) AND c` | a group |
| `contención^2` | the clause's score doubled |
| `\:`, `\"`, `\(`… | a special character as itself |

- Clauses combine as in Lucene's boolean queries. When the query has required clauses, a match
  has all of them, and the optional ones only add to its score. Otherwise a match has at least
  one optional clause. An excluded clause removes what it matches.
- A word the analyzer splits in two (`nivel-3`) is a phrase.
- `?` wildcards and wildcards inside a word are not supported. A query that does not parse fails
  with a message saying why.

**Scores** are BM25, with Lucene's parameters (k1 = 1.2, b = 0.75):

- a word counts more the rarer it is in the index, and the more often it occurs in the entity;
- a short entity scores higher than a long one with the same occurrences;
- a phrase scores as a word whose idf is the sum of its words';
- a prefix or fuzzy clause scores an entity by its best expansion, and a fuzzy one loses a share
  for each edit.

Results come best first.

## Vector search

A vector index finds the nodes (or relationships) whose vector is closest to a given one: the
embeddings of texts or images, compared by meaning. It is on one label (or relationship type)
and one property, which holds a list of numbers:

```cypher
CREATE VECTOR INDEX documents FOR (d:Document) ON d.embedding
OPTIONS {indexConfig: {`vector.dimensions`: 384, `vector.similarity_function`: 'cosine'}}

CALL db.index.vector.queryNodes('documents', 10, $question_embedding) YIELD node, score
RETURN node.title, score
```

Or, inside a query, with the `SEARCH` clause, which keeps the closest **among the entities that
match** a pattern and any condition:

```cypher
MATCH (a:Author {name: $author})-[:WROTE]->(d:Document)
WHERE d.year >= 2020
SEARCH d IN (VECTOR INDEX documents FOR $question_embedding WHERE d.language = 'es' LIMIT 10)
SCORE AS score
RETURN d.title, score
```

- `vector.dimensions` (1 to 4096) is required: how many numbers each vector has.
  `vector.similarity_function` is `'cosine'` (the default) or `'euclidean'`, in any case.
  `vector.hnsw.ef_search` (at least 1, 100 by default) is how many candidates a search looks at:
  more finds more of the true nearest, and costs more.
- **A wrong vector is an error, not a skip.** A write that would give an indexed node (one with
  the label) or relationship (of the type) something else in the property fails with a
  constraint violation (`ConstraintViolationError` in Python, error code 10) and writes nothing:
  a value that is not a list of numbers, a list of another length, NaN or infinity, or all zeros
  under cosine (which has no direction). Neo4j leaves such entities out of the index instead, so
  that a change of embedding model shows up only as missing results; here it shows up at the
  first write. An entity without the property is simply not in the index.
- **Populated in the background.** `CREATE VECTOR INDEX` returns at once, having indexed what it
  could in about 20 ms (on a small graph, all of it); the rest is indexed by a thread of the open
  database, in batches of about 20 ms that writes run between. Writes keep the index current
  meanwhile. Until it is done, `SHOW VECTOR INDEXES` shows it `POPULATING` with its
  `populationPercent`, and querying it is an error that says how far it got (error code 15,
  `IndexPopulatingError` in Python): retry later, or wait first. `CALL db.awaitIndexes()` waits
  until no vector index is populating, for at most 300 seconds (`CALL db.awaitIndexes(60)`: 60);
  still populating then, it is the same error. It is the whole query, and not in a write
  transaction, since population needs the writer; on a replica it waits for the replica's own
  indexes. Closed (or killed) before the end, the database goes on from there when it is opened again;
  population only moves while some process has the database open. If population meets a value
  that is not a vector the index takes, the index is `FAILED`: `failureMessage` names the entity
  and what is wrong, writes no longer keep or check it, and querying it is an error. Correct the
  data, then `DROP INDEX` and create it again; `db.awaitIndexes()` meeting a failed index is that
  error too. A replica populates its own copy of each index the
  same way, so it can be `ONLINE` on the master and still `POPULATING` on a replica.
- **Rebuilt in the background.** Removed entities stay in the graph as dead ends until they
  outnumber the live ones; the index is then rebuilt without them by the same thread, in
  batches, while queries keep using it as it was and it stays `ONLINE`. `DROP INDEX` returns at
  once too: the index's storage is freed by that thread afterwards.
- The index keeps each vector as 32-bit floats (normalized under cosine); the property keeps the
  numbers as they were written.
- **Scores** are Neo4j's, between 0 and 1, higher is closer: cosine `(1 + cos(a, b)) / 2`,
  euclidean `1 / (1 + d²)`, where `d` is the distance. Results come best first; equal scores by
  id.
- The search is approximate (an HNSW graph, as in Neo4j, Memgraph and FalkorDB): it looks at
  `max(k, ef)` candidates, `ef` being the index's `vector.hnsw.ef_search`, and finds nearly all
  of the true `k` nearest. The index follows every
  write in the transaction that makes it, as the other indexes do. Replicas keep their own: each
  moves an entity in its indexes as it applies the write that changed it.
- **`SEARCH`** follows a `MATCH` or `OPTIONAL MATCH` (and its `WHERE`). Its variable is a node
  or relationship that this `MATCH` binds, of the index's label or type; for each row of the
  clauses before the `MATCH`, it keeps the `k` entities closest to the vector among those the
  pattern, the `MATCH`'s `WHERE` and the `WHERE` inside `SEARCH` give, best first, and every row
  of the `MATCH` with one of them goes on. So `k` come out whenever at least `k` match: the
  condition chooses among the candidates, it does not remove results after the search. Any
  condition works, on any variable in scope. `SCORE AS s` binds the score. A `WHERE` after
  `SCORE AS` filters the rows after the search (it can use the score), so fewer than `k` may be
  left. With `OPTIONAL MATCH`, a row that keeps no entity goes on once, with nulls.
- The vector, `LIMIT` and `OPTIONS` are evaluated for each row, from the variables before the
  `MATCH` (or parameters). The vector is checked like a written one; `null` is an error.
  `OPTIONS {ef: 400}` overrides the index's `vector.hnsw.ef_search` for this search.
- When few entities match (up to about `10 × ef`, more on a large index), `SEARCH` measures
  each one: the answer is exact. When many match, it searches the HNSW graph, checking each
  entity it meets, and if that leaves fewer than `k` it measures all those that match. `PROFILE`
  says how many rows took each way. Deciding means listing the matches up to that bound, so a
  condition no index answers reads entities of the label until it reaches it.
- Neo4j's `SEARCH` applies the pattern and the `MATCH`'s `WHERE` after the search, so it may
  return fewer than `k`, and its inner `WHERE` only takes properties named when the index was
  created. A query written for Neo4j returns here the same rows plus those missing up to `k`.
- `vector.similarity.cosine(a, b)` and `vector.similarity.euclidean(a, b)` score two lists of
  numbers of the same length the same way, with no index. They return `null` if either is
  `null`, or under cosine if one is all zeros; lists of other lengths, empty lists, or elements
  that are not finite numbers are an error.

## Graph algorithms

Algorithms are procedures in the `algo` namespace. They read the graph where it is stored, inside
the query's read transaction: they see one consistent snapshot, never block a writer, and need no
copy of the graph (the memory they use is a few arrays with one slot per node). They only return
rows; to keep a result, write it back with `SET`.

```cypher
CALL algo.pageRank({label: 'Person', type: 'KNOWS', iterations: 20, damping: 0.85})
YIELD node, score
RETURN node.name, score ORDER BY score DESC LIMIT 10
```

`algo.pageRank` takes one optional map:

| Option | Default | Meaning |
| --- | --- | --- |
| `label` | every node | only nodes with this label take part |
| `type` | every type | only relationships of this type count |
| `iterations` | 20 | rounds to run, at least 1 |
| `damping` | 0.85 | the damping factor, from 0 up to, not including, 1 |

The scores add up to 1. A node with no outgoing relationships (among those that take part) shares
its score equally among all the nodes. Parallel relationships each count. The rows come in node-id
order; use `ORDER BY` to rank them. An unknown option, or one of the wrong type, is an error.

```cypher
CALL algo.weaklyConnectedComponents({label: 'Person', type: 'KNOWS'})
YIELD node, component
RETURN component, count(*) AS size ORDER BY size DESC
```

`algo.weaklyConnectedComponents` groups the nodes that are joined by a path of relationships,
ignoring their direction. It takes one optional map with `label` and `type`, which mean the same
as in `algo.pageRank`. `component` is the smallest node id in the node's component, so a node
alone in the graph is its own component. The rows come in node-id order.

```cypher
MATCH (a:City {name: 'Madrid'}), (b:City {name: 'Oslo'})
CALL algo.dijkstra({source: a, target: b, weight: 'km', type: 'ROAD', direction: 'both'})
YIELD node, distance, path
RETURN distance, [n IN nodes(path) | n.name]
```

`algo.dijkstra` finds the cheapest way from `source` to other nodes. It takes one map:

| Option | Default | Meaning |
| --- | --- | --- |
| `source` | required | the node to start from (a node, not an id) |
| `target` | none | stop at this node and return only it, with its `path` |
| `weight` | none | the relationship property that holds the cost; without it every relationship costs 1 |
| `label` | every node | only nodes with this label take part |
| `type` | every type | only relationships of this type are crossed |
| `direction` | `'out'` | `'out'`, `'in'` or `'both'`: which way the search may cross a relationship |

Without `target` there is one row per node that can be reached, the source included (distance 0),
in node-id order, and `path` is `null`. With `target` there is one row, or none if the target
cannot be reached. `distance` is an integer without `weight` and a float with it. A weight must be
a number that is not negative: a relationship that has no such property, or has a negative or
non-numeric one, is an error when the search reaches it. The check covers every relationship the
search looks at, also one that leads back to a node already settled. With `target` the search
stops once the target is settled, so a relationship it never gets to is not checked: this is not a
validation of the whole graph, which would cost a pass over all relationships. The time it takes
depends on the nodes the search reaches, not on how many nodes the graph has.

```cypher
CALL algo.degree({label: 'Person', type: 'KNOWS', direction: 'both'})
YIELD node, degree
RETURN node.name, degree ORDER BY degree DESC LIMIT 10
```

`algo.degree` counts the relationships of each node. It takes one optional map:

| Option | Default | Meaning |
| --- | --- | --- |
| `label` | every node | only nodes with this label take part |
| `type` | every type | only relationships of this type count |
| `direction` | `'out'` | `'out'`, `'in'` or `'both'`: which relationships count |

There is one row per node that takes part, in node-id order; `degree` is an integer, and a node
with no relationships has 0. A relationship counts only if its other end takes part too. Parallel
relationships each count, and with `'both'` a relationship from a node to itself counts twice.

```cypher
CALL algo.louvain({label: 'Person', type: 'KNOWS', weight: 'strength', resolution: 1.0})
YIELD node, community, modularity
RETURN community, count(*) AS size ORDER BY size DESC
```

`algo.louvain` and `algo.leiden` find groups of nodes that are tied more tightly to each other than
to the rest, by maximising modularity. Relationships count in both directions. Both take one
optional map:

| Option | Default | Meaning |
| --- | --- | --- |
| `label` | every node | only nodes with this label take part |
| `type` | every type | only relationships of this type count |
| `weight` | none | the relationship property that holds the weight; without it every relationship weighs 1 |
| `resolution` | 1.0 | a number above 0; higher values give smaller communities |

There is one row per node that takes part, in node-id order. `community` is the smallest node id
in the node's community, so a node with no relationships is its own community. `modularity` is the
modularity of the whole result, the same in every row. A weight must be a number that is not
negative, with the same errors as in `algo.dijkstra`. Parallel relationships add their weights.

`algo.leiden` adds a refinement step that guarantees every community is connected, which Louvain
does not. Neither uses randomness: nodes are visited in id order and ties go to the smaller
community, so the same graph always gives the same result. Unlike the other algorithms, these keep
a weighted copy of the adjacency in memory (it grows with the number of relationships).

```cypher
CALL algo.betweenness({label: 'Person', type: 'KNOWS', direction: 'both'})
YIELD node, score
RETURN node.name, score ORDER BY score DESC LIMIT 10
```

`algo.betweenness` measures how much each node lies on the shortest paths between other nodes:
for every pair of other nodes, a node gets the share of the pair's shortest paths that pass
through it. It takes one optional map:

| Option | Default | Meaning |
| --- | --- | --- |
| `label` | every node | only nodes with this label take part, as ends of a path or on it |
| `type` | every type | only relationships of this type are crossed |
| `direction` | `'out'` | `'out'`, `'in'` or `'both'`: which way a path may cross a relationship |
| `weight` | none | the relationship property that holds the cost; without it every relationship costs 1 |
| `samples` | every node | how many nodes to search from, an integer of at least 1 |

There is one row per node that takes part, in node-id order; `score` is a float and is not
normalised. With `'both'` relationships have no direction and each pair of nodes counts once.
Parallel relationships are distinct paths, so a pair joined through them counts each one. A weight
must be a number greater than 0: a relationship that has no such property, or has a zero, negative
or non-numeric one, is an error (0 is refused because a cycle of zero cost would give a pair
infinitely many shortest paths). A weight so small next to a path's length that adding it does not
change the distance is refused for the same reason. Every relationship between nodes that take
part is checked.

The exact result runs one search from every node, so its time grows with nodes times
relationships. `samples` searches from that many nodes only, spread evenly over the nodes in id
order (the same nodes every time), and multiplies the scores by the number of nodes divided by
`samples`, so they estimate the exact ones. A `samples` as large as the number of nodes, or
larger, gives the exact result. Like Louvain and Leiden, it keeps a copy of the adjacency in memory
(it grows with the number of relationships), since every search reads all of it.

## EXPLAIN and PROFILE

`EXPLAIN query` returns the plan of the query without running it; `PROFILE query` runs the query
(its writes commit, as they would without `PROFILE`) and returns the plan with what each operator
did. Both take a query or a `UNION`, not a schema command. The result is one row per operator:

| Column | What it holds |
| --- | --- |
| `depth` | how deep the operator is: the chain an operator runs (an `OPTIONAL MATCH`'s, a subquery's) is one level deeper than the operator |
| `operator` | its name (below) |
| `details` | what it works on, as Cypher: a pattern, a predicate, a projection |
| `estimated_rows` | how many rows it makes per run of its chain: a guess from the label and relationship-type counts, `null` when they say nothing |
| `rows` | `PROFILE`: how many rows it made, over all runs; `null` in `EXPLAIN` |
| `time_ms` | `PROFILE`: the time spent in the operator itself (not in the ones it hands rows to), in milliseconds; `null` in `EXPLAIN` |

The first row is the result; each operator gets its rows from the one below it, down to where
they start. A chain an operator runs follows it, one level deeper; a pattern or subquery inside an
expression follows the operator that evaluates it, under a row naming it (`Exists`, `Count`,
`PatternPredicate`, `PatternComprehension`). On a graph with an index on `:Person(id)`, where a
person is in five groups on average (and `g` has no label to count by):

```text
MATCH (p:Person {id: $id})-[:MEMBER_OF]->(g)<-[:MEMBER_OF]-(q) RETURN count(DISTINCT q)

depth  operator        details                                    estimated_rows
0      Return          count(DISTINCT q)                          1
0      Aggregation     count(DISTINCT q)                          1
0      Expand(All)     (g)<-[:MEMBER_OF]-(q)                      null
0      Expand(All)     (p:Person {id: $id})-[:MEMBER_OF]->(g)     5
0      NodeIndexSeek   (p:Person {id: $id})                       1
```

| Operator | What it does |
| --- | --- |
| `NodeIndexSeek` | finds a pattern's first node by an equality on an indexed property (`{id: $id}`, `WHERE n.id = $id`) |
| `NodeIndexRangeSeek` | finds it by a range of an indexed number or date property (`WHERE n.age > 60`) |
| `NodeIndexRangeCount` | counts the nodes in a range of an indexed property from the index alone (`MATCH (n:Person) WHERE n.age > 60 RETURN count(n)`); the operators above it run only when the index cannot tell |
| `NodeByLabelScan`, `AllNodesScan` | reads every node with the label, or every node |
| `RelationshipIndexSeek` | finds a single relationship's ends by an equality on its indexed property |
| `BoundNode` | a node bound before the pattern: checks its labels and properties |
| `Expand(All)`, `Expand(Into)` | follows a relationship to each neighbour, or to a node bound already |
| `VarLengthExpand(All)`, `VarLengthExpand(Into)` | follows a variable-length relationship (`*1..3`) |
| `ShortestPath`, `AllShortestPaths` | `shortestPath(...)`, `allShortestPaths(...)` |
| `ProjectPath` | binds a path variable (`p = ...`) |
| `Filter` | keeps the rows its predicate holds for (a `WHERE`) |
| `Optional` | `OPTIONAL MATCH`: runs its chain from each row |
| `Apply` | `CALL { }`: runs the subquery from each row |
| `Unwind`, `LoadCSV`, `ProcedureCall` | `UNWIND`, `LOAD CSV`, `CALL procedure` |
| `Projection` | a `WITH` or `RETURN` projecting each row (and a `WITH`'s `WHERE`) |
| `Aggregation` | a `WITH` or `RETURN` with aggregates: groups the rows and computes them |
| `Distinct`, `Sort`, `Skip`, `Limit` | `DISTINCT`, `ORDER BY`, `SKIP`, `LIMIT` of the `WITH` or `RETURN` above them, applied to all its rows at once |
| `Top` | `ORDER BY` with a `LIMIT`: keeps only the first `SKIP + LIMIT` rows, in order (`LIMIT 1 + 3` for `SKIP 1 LIMIT 3`), then `Skip` drops the skipped ones |
| `Return` | the query's result; alone when the `RETURN` only projects (a projection, aggregation or stages then show below it) |
| `Create`, `Merge`, `Set`, `Delete`, `DetachDelete`, `Remove`, `Foreach` | the writing clauses |
| `Eager` | in a query that writes: every row goes through the clause before it before any goes on |
| `EmptyResult` | the end of a query without `RETURN` |
| `Union`, `UnionAll` | the parts of a `UNION`, one level deeper |

## Not supported

ZypherDB does not implement these parts of openCypher (and of common Neo4j extensions):

- procedures other than those [listed](#procedures); `CALL { … } IN TRANSACTIONS`, and `UNION`
  inside `CALL { … }`; `LOAD CSV` from URLs other than `file:` in the import directory;
- constraints other than uniqueness on nodes (`IS NOT NULL`, `IS NODE KEY`, relationship
  constraints); `TEXT`, `POINT` and `LOOKUP` indexes (`CREATE INDEX` makes a range
  index, `CREATE FULLTEXT INDEX` a full-text one); `SEARCH` over a full-text index (use
  `db.index.fulltext.queryNodes`).

The openCypher Technology Compatibility Kit (TCK) measures everything else; `tests/tck/REPORT.md`
gives the current pass rate per area.
