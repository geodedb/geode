#!/usr/bin/env python3
"""Random MATCH patterns whose property maps read variables, with the answers a
small reference matcher gives (ISO/IEC 39075:2024 16.3 SR 21: `{k: v}` is the
condition `element.k = v`; 19.3: a null makes it Unknown).

    gen_pattern_map_corpus.py [--seed N] [--graphs N] [--queries N] > tests/data/pattern_map_corpus.txt

A line `q<TAB>query` is a statement; `=<TAB>row|row|..` after it is the sorted
rows it must give, cells joined by a comma, or `none`. `$p` is 2 in every statement.
tests/test_audit_pattern_map_corpus.zig runs the file on one server. The output
depends on the arguments alone.
"""

import argparse
import random

LIT, PARAM, VAR, PROP = "lit", "param", "var", "prop"


class Element:
    """A node or an edge of the graph; `i` identifies it."""

    def __init__(self, i, k, w):
        self.i, self.k, self.w = i, k, w


class Part:
    """A node or edge pattern."""

    def __init__(self, name, label=None, props=(), direction=None, hops=None):
        self.name, self.label, self.props = name, label, list(props)
        self.direction, self.hops = direction, hops


def cell(v):
    return "null" if v is None else str(v)


# Expressions are tuples: evaluated by `value`, spelled by `text`.
def value(x, env):
    kind = x[0]
    if kind == LIT:
        return x[1]
    if kind == PARAM:
        return 2
    if kind == VAR:
        return env.get(x[1])
    if kind == PROP:
        owner = env.get(x[1])
        return None if owner is None else getattr(owner, x[2])
    a = value(x[1], env)
    if kind == "abs":
        return None if a is None else abs(a)
    if kind == "coalesce":
        return value(x[2], env) if a is None else a
    if kind == "index":
        return a
    if kind == "case":
        return 1 if a is None else a
    b = value(x[2], env)
    if a is None or b is None:
        return None
    return a + b if kind == "+" else a - b


def text(x):
    kind = x[0]
    if kind == LIT:
        return str(x[1])
    if kind == PARAM:
        return "$p"
    if kind == VAR:
        return x[1]
    if kind == PROP:
        return f"{x[1]}.{x[2]}"
    a = text(x[1])
    if kind == "abs":
        return f"abs({a})"
    if kind == "coalesce":
        return f"coalesce({a}, {text(x[2])})"
    if kind == "index":
        return f"[{a}, 9][0]"
    if kind == "case":
        return f"CASE WHEN {a} IS NULL THEN 1 ELSE {a} END"
    return f"{a} {kind} {text(x[2])}"


def reads_variable(x):
    return x[0] in (VAR, PROP) or any(isinstance(y, tuple) and reads_variable(y) for y in x[1:])


def rename(x, old, new):
    if x[0] == PROP and x[1] == old:
        return (PROP, new, x[2])
    return tuple(rename(y, old, new) if isinstance(y, tuple) else y for y in x)


def part_text(part, g):
    label = f":{part.label}{g}" if part.label else ""
    hops = f"*{part.hops[0]}..{part.hops[1]}" if part.hops else ""
    props = " {" + ", ".join(f"{k}: {text(e)}" for k, e in part.props) + "}" if part.props else ""
    inner = f"{part.name or ''}{label}{hops}{props}".strip()
    if part.direction is None:
        return f"({inner})"
    return {">": f"-[{inner}]->", "<": f"<-[{inner}]-", "-": f"-[{inner}]-"}[part.direction]


def pattern_text(chains, g):
    return ", ".join("".join(part_text(p, g) for p in chain) for chain in chains)


class Graph:
    def __init__(self, rng):
        self.nodes, self.edges = [], []
        for i in range(rng.randint(3, 6)):
            node = Element(i, rng.choice([1, 1, 2, 2, 2, None]), rng.choice([1, 1, 2, None]))
            node.labels = rng.choice(["A", "B", "A", "B", "AB"])
            node.stores_null = rng.random() < 0.5
            self.nodes.append(node)
        for j in range(rng.randint(3, 9)):
            edge = Element(100 + j, rng.choice([1, 2, None]), rng.choice([1, 1, 2, 2, None]))
            edge.type = rng.choice("RRS")
            edge.source, edge.target = rng.sample(self.nodes, 2)
            self.edges.append(edge)

    def hops(self, node, part):
        for e in self.edges:
            if part.label and e.type != part.label:
                continue
            if part.direction in ">-" and e.source is node:
                yield e, e.target
            if part.direction in "<-" and e.target is node:
                yield e, e.source


def bind(env, name, element):
    """`env` with `name` bound, or None when it is bound to another element."""
    if name is None:
        return env
    if name in env:
        return env if env[name] is element else None
    return dict(env, **{name: element})


def walks(graph, chain, at, node, env, checks):
    """The bindings of chain[at:] from `node`, with the (element, map) pairs
    that must hold once everything is bound."""
    if at == len(chain):
        yield env, checks
        return
    hop, end = chain[at], chain[at + 1]

    def land(target, env, checks):
        if end.label and end.label not in target.labels:
            return
        bound = bind(env, end.name, target)
        if bound is not None:
            yield from walks(graph, chain, at + 2, target, bound, checks + [(target, end.props)])

    if hop.hops is None:
        for edge, target in graph.hops(node, hop):
            bound = bind(env, hop.name, edge)
            if bound is not None:
                yield from land(target, bound, checks + [(edge, hop.props)])
        return
    low, high = hop.hops

    def reach(node, depth, seen, checks):
        if depth >= low:
            yield node, checks
        if depth < high:
            for edge, target in graph.hops(node, hop):
                if target not in seen:
                    yield from reach(target, depth + 1, seen | {target}, checks + [(edge, hop.props)])

    for target, more in reach(node, 0, frozenset([node]), checks):
        yield from land(target, env, more)


def matches(graph, chains, env, where=None):
    def go(at, env, checks):
        if at == len(chains):
            if all(holds(e, props, env) for e, props in checks) and (where is None or where(env)):
                yield env
            return
        first = chains[at][0]
        for node in graph.nodes:
            if first.label and first.label not in node.labels:
                continue
            bound = bind(env, first.name, node)
            if bound is None:
                continue
            for out, more in walks(graph, chains[at], 1, node, bound, checks + [(node, first.props)]):
                yield from go(at + 1, out, more)

    def holds(element, props, env):
        for key, x in props:
            a, b = getattr(element, key), value(x, env)
            if a is None or b is None or a != b:
                return False
        return True

    yield from go(0, env, [])


class Generator:
    KINDS = ["hop", "hop", "hop2", "reversed", "two", "two hops", "nodes", "quantified", "quantified"]
    BEFORE = ["none", "none", "none", "for", "for map", "with", "match with", "match", "let", "next", "for for"]
    MODES = [
        "return",
        "return",
        "optional",
        "optional",
        "exists",
        "not exists",
        "count",
        "aggregate",
        "set",
        "create",
        "merge",
        "where",
        "or",
        "optional where",
        "exists short",
        "delete",
    ]

    def __init__(self, seed):
        self.rng = random.Random(seed)
        self.lines = []
        # The DELETE and shortestPath draws have their own stream, so the
        # other statements do not depend on how many there are.
        self.extra = random.Random(seed + 1)

    def emit(self, query, want=None):
        self.lines.append("q\t" + query)
        if want is not None:
            self.lines.append("=\t" + ("|".join(sorted(want)) or "none"))

    def expression(self, elements, scalars):
        r = self.rng

        def atom():
            if scalars and (not elements or r.random() < 0.5):
                return (VAR, r.choice(scalars))
            name = r.choice(elements)
            return (PROP, name, "w" if name[0] == "r" else r.choice("kkkw"))

        a, z = atom(), r.random()
        if z < 0.72:
            return a
        if z < 0.75:
            return ("+", a, (LIT, 1))
        if z < 0.78:
            return ("-", a, (PARAM,))
        if z < 0.85:
            return ("-", ("+", a, atom()), (LIT, 1))
        if z < 0.89:
            return ("abs", a)
        if z < 0.95:
            return ("coalesce", a, (LIT, 2))
        return ("index", a) if z < 0.97 else ("case", a)

    def pattern(self, kind, elements, scalars):
        r = self.rng

        def label():
            return r.choice(["A", "B", None, None])

        def key(name, own, p):
            return (
                [(name, self.expression(elements + own, scalars))]
                if elements + own + scalars and r.random() < p
                else []
            )

        def edge(name, own, p, hops=None):
            props = key("w", own, p)
            if hops and not props and r.random() < 0.5:
                props = [("w", r.choice([(LIT, 1), (LIT, 2), (PARAM,)]))]
            return Part(name, r.choice(["R", "S", None, None, "R"]), props, r.choice(">><-"), hops)

        n = Part("n", label(), [("k", (LIT, r.choice([1, 2])))] if r.random() < 0.25 else [])
        if (elements or scalars) and r.random() < 0.25:
            n.props = [("k", self.expression(elements, scalars))]
        if kind == "hop":
            return [
                [
                    n,
                    edge(r.choice(["r", "r", None]), ["n"], 0.35),
                    Part(r.choice(["m", "m", None]), label(), key("k", ["n"], 0.5)),
                ]
            ]
        if kind == "reversed":
            return [[Part("n", label(), key("k", ["m"], 0.6)), edge("r", ["n", "m"], 0.35), Part("m", label())]]
        if kind == "hop2":
            return [
                [
                    n,
                    edge(r.choice(["r", None]), ["n"], 0.35),
                    Part(r.choice(["m", None]), label(), key("k", ["n"], 0.3)),
                    edge(r.choice(["r2", None]), ["n"], 0.35),
                    Part("o", label(), key("k", ["n"], 0.45)),
                ]
            ]
        if kind == "two":
            return [
                [n, edge("r", [], 0.3), Part("m", label())],
                [Part(r.choice(["o", None]), label(), key("k", ["n", "m", "r"], 0.7))],
            ]
        if kind == "two hops":
            return [
                [n, edge("r", [], 0.2), Part("m", label())],
                [
                    Part("o", label(), key("k", ["n", "m"], 0.5)),
                    edge(None, ["n", "r"], 0.35),
                    Part(r.choice(["u", "m", None]), None, key("k", ["n"], 0.25)),
                ],
            ]
        if kind == "nodes":
            return [[n], [Part("o", label(), key("k", ["n"], 0.75))]]
        hops = (r.choice([1, 1, 1, 0]), r.choice([2, 3]))
        return [[n, edge(None, ["n", "m"], 0.5, hops), Part("m", label(), key("k", ["n"], 0.4))]]

    def before(self, graph, g):
        """The clauses before the pattern: text, element names, scalar names, rows."""
        r, kind = self.rng, self.rng.choice(self.BEFORE)
        nodes = [n for n in graph.nodes if "A" in n.labels]
        if kind in ("for", "for for"):
            values = [r.choice([1, 2, 3, None, 2]) for _ in range(r.randint(1, 4))]
            clause = "FOR x IN [" + ", ".join("NULL" if v is None else str(v) for v in values) + "] "
            if kind == "for":
                return clause, [], ["x"], [{"x": v} for v in values]
            return clause + "FOR y IN [1, 2] ", [], ["x", "y"], [{"x": v, "y": y} for v in values for y in (1, 2)]
        if kind == "for map":
            maps = [Element(i, r.choice([1, 2, None]), r.choice([1, 2, None])) for i in range(r.randint(1, 3))]
            clause = ", ".join(
                f"{{i: {m.i}, k: {'NULL' if m.k is None else m.k}" + ("" if m.w is None else f", w: {m.w}") + "}"
                for m in maps
            )
            return f"FOR x IN [{clause}] ", ["x"], [], [{"x": m} for m in maps]
        if kind in ("with", "let"):
            v = r.choice([1, 2, 3])
            return (f"WITH {v} AS x " if kind == "with" else f"LET x = {v} "), [], ["x"], [{"x": v}]
        if kind in ("match with", "next"):
            tail = "WITH z, z.k AS x " if kind == "match with" else "RETURN z, z.k AS x NEXT "
            return f"MATCH (z:A{g}) {tail}", ["z"], ["x"], [{"z": n, "x": n.k} for n in nodes]
        if kind == "match":
            return f"MATCH (z:A{g}) ", ["z"], [], [{"z": n} for n in nodes]
        return "", [], [], [{}]

    def setup(self, graph, g):
        self.emit("MATCH (n) DETACH DELETE n")
        for n in graph.nodes:
            k = f", k: {n.k}" if n.k is not None else ", k: NULL" if n.stores_null else ""
            w = f", w: {n.w}" if n.w is not None else ""
            self.emit(f"CREATE (:{':'.join(f'{c}{g}' for c in n.labels)} {{g: {g}, i: {n.i}{k}{w}}})")
        for e in graph.edges:
            k = f", k: {e.k}" if e.k is not None else ""
            w = f", w: {e.w}" if e.w is not None else ""
            self.emit(
                f"MATCH (a {{g: {g}, i: {e.source.i}}}), (b {{g: {g}, i: {e.target.i}}}) CREATE (a)-[:{e.type}{g} {{i: {e.i}{w}{k}}}]->(b)"
            )
        self.emit(
            f"MATCH (n) WHERE n.g = {g} RETURN n.i, n.k, n.w", [f"{n.i},{cell(n.k)},{cell(n.w)}" for n in graph.nodes]
        )
        self.emit(
            f"MATCH (a)-[r]->(b) WHERE a.g = {g} RETURN a.i, r.i, b.i, r.w",
            [f"{e.source.i},{e.i},{e.target.i},{cell(e.w)}" for e in graph.edges],
        )

    def query(self, graph, g):
        r = self.rng
        clause, elements, scalars, rows = self.before(graph, g)
        kind, mode = r.choice(self.KINDS), r.choice(self.MODES)
        after_part = clause.startswith("MATCH") and ("WITH" in clause or "NEXT" in clause)
        if after_part and mode in ("set", "create", "merge", "delete"):
            mode = "return"  # some of these writes are refused (0A000)
        for _ in range(20):
            chains = self.pattern(kind, elements, scalars)
            if any(reads_variable(x) for c in chains for p in c for _, x in p.props):
                break
        nested = mode.startswith(("optional", "exists", "not", "count"))
        if nested and "z" not in elements:
            clause += f"MATCH (z:A{g}) "
            elements = elements + ["z"]
            rows = [dict(row, z=n) for row in rows for n in graph.nodes if "A" in n.labels]
        # An element of no label must stay in this graph.
        for c in chains:
            if c[0].label is None and not (len(c) > 1 and c[1].label):
                c[0].label = r.choice("AB")
        if nested and r.random() < 0.65:
            chains[0][0] = Part("z")
            for c in chains:
                for p in c:
                    p.name = "z" if p.name == "n" else p.name
                    p.props = [(k, rename(x, "n", "z")) for k, x in p.props]

        names = list(dict.fromkeys(p.name for c in chains for p in c if p.name and p.name not in elements))
        columns = elements + scalars + names
        spelled = ", ".join(c if c in scalars else f"{c}.i AS {c}_i" for c in columns) or "count(*) AS c"
        pattern = pattern_text(chains, g)

        def row(env, over):
            return ",".join(cell(env[v].i if isinstance(env.get(v), Element) else env.get(v)) for v in over)

        def found(where=None):
            return [m for env in rows for m in matches(graph, chains, env, where)]

        nodes = [n for n in names if n[0] != "r"]
        last = nodes[-1] if nodes else None
        if mode == "delete":
            self.delete(graph, g, clause, pattern, names, found())
        elif mode == "return" or (mode in ("where", "or", "set", "create", "merge") and last is None):
            self.emit(f"{clause}MATCH {pattern} RETURN {spelled}", [row(m, columns) for m in found()])
        elif mode == "aggregate":
            self.emit(f"{clause}MATCH {pattern} RETURN count(*) AS c", [str(len(found()))])
        elif mode in ("where", "or"):
            a, v, b = r.choice(nodes), r.choice([1, 2, 3]), r.choice([1, 2])
            condition = f"{a}.w = {v}" + (f" OR {a}.k = {b}" if mode == "or" else "")
            kept = found(lambda env: env[a].w == v or (mode == "or" and env[a].k == b))
            self.emit(f"{clause}MATCH {pattern} WHERE {condition} RETURN {spelled}", [row(m, columns) for m in kept])
        elif mode.startswith("optional"):
            where, condition = None, ""
            if mode == "optional where" and last:
                where, condition = (lambda env: env[last].w is not None and env[last].w < 2), f" WHERE {last}.w < 2"
            out = []
            for env in rows:
                out += list(matches(graph, chains, env, where)) or [env]
            self.emit(f"{clause}OPTIONAL MATCH {pattern}{condition} RETURN {spelled}", [row(m, columns) for m in out])
        elif nested:
            if after_part:
                clause += "MATCH (z) "
            counts = [(env, len(list(matches(graph, chains, env)))) for env in rows]
            spelling, keep = {
                "exists": (f"EXISTS {{ MATCH {pattern} }}", lambda c: c > 0),
                "exists short": (f"EXISTS {{ {pattern} }}", lambda c: c > 0),
                "not exists": (f"NOT EXISTS {{ MATCH {pattern} }}", lambda c: c == 0),
                "count": (f"COUNT {{ MATCH {pattern} }} >= 2", lambda c: c >= 2),
            }[mode]
            over = ["z"] + scalars
            self.emit(
                f"{clause}WHERE {spelling} RETURN {', '.join(['z.i AS z_i'] + scalars)}",
                [row(env, over) for env, c in counts if keep(c)],
            )
        else:
            hit = [m[last].i for m in found()]
            if mode == "set":
                self.emit(f"{clause}MATCH {pattern} SET {last}.v = 9")
                self.emit(f"MATCH (n) WHERE n.g = {g} AND n.v IS NOT NULL RETURN n.i", {str(i) for i in hit})
                self.emit(f"MATCH (n) WHERE n.g = {g} REMOVE n.v")
            elif mode == "create":
                self.emit(f"{clause}MATCH {pattern} CREATE (:W{g} {{a: {last}.i}})")
                self.emit(f"MATCH (n:W{g}) RETURN n.a", [str(i) for i in hit])
                self.emit(f"MATCH (n:W{g}) DELETE n")
            else:
                self.emit(f"{clause}MATCH {pattern} MERGE ({last})-[:M{g}]->({last})")
                self.emit(f"MATCH (a)-[r:M{g}]->(b) RETURN a.i, b.i", {f"{i},{i}" for i in hit})
                self.emit(f"MATCH ()-[r:M{g}]->() DELETE r")

    def delete(self, graph, g, clause, pattern, names, found):
        """DELETE of one matched element, the graph after it, and the graph again."""
        edges = [n for n in names if n[0] == "r" and any(isinstance(m[n], Element) for m in found)]
        nodes = [n for n in names if n[0] != "r"]
        nids, eids = {n.i for n in graph.nodes}, {e.i for e in graph.edges}
        if edges:
            name = self.extra.choice(edges)
            self.emit(f"{clause}MATCH {pattern} DELETE {name}")
            eids -= {m[name].i for m in found}
        elif nodes:
            name = self.extra.choice(nodes)
            self.emit(f"{clause}MATCH {pattern} DETACH DELETE {name}")
            gone = {m[name].i for m in found}
            nids -= gone
            eids -= {e.i for e in graph.edges if e.source.i in gone or e.target.i in gone}
        else:
            return
        self.emit(f"MATCH (n) WHERE n.g = {g} RETURN n.i", [str(i) for i in nids])
        self.emit(f"MATCH (a)-[r]->(b) WHERE a.g = {g} RETURN r.i", [str(i) for i in eids])
        self.setup(graph, g)

    def shortest(self, graph, g):
        """shortestPath with a relationship map, in MATCH, OPTIONAL MATCH and RETURN."""
        r = self.extra
        a, b = r.sample(graph.nodes, 2)
        edge_type, direction = r.choice(["R", None]), r.choice(">><-")
        z = r.random()
        if z < 0.3:
            x = (LIT, r.choice([1, 2]))
        elif z < 0.4:
            x = (LIT, "NULL")
        elif z < 0.55:
            x = (PARAM,)
        else:
            x = (PROP, r.choice("ab"), r.choice("kkw"))
            if r.random() < 0.3:
                x = ("coalesce", x, (LIT, 2))
        key = r.choice("wwwk")
        want = None if x == (LIT, "NULL") else value(x, {"a": a, "b": b})
        part = Part(None, edge_type, [], direction)
        step = Graph.hops
        frontier, seen, length = [a], {a}, None
        for depth in range(1, len(graph.nodes)):
            after = []
            for node in frontier:
                for e, target in step(graph, node, part):
                    if want is not None and getattr(e, key) == want and target not in seen:
                        seen.add(target)
                        after.append(target)
            if b in after:
                length = depth
                break
            frontier = after
        inner = (f":{edge_type}{g}" if edge_type else "") + f"* {{{key}: {text(x)}}}"
        rel = {">": f"-[{inner}]->", "<": f"<-[{inner}]-", "-": f"-[{inner}]-"}[direction]
        path = f"shortestPath((a {{g: {g}, i: {a.i}}}){rel}(b {{g: {g}, i: {b.i}}}))"
        form = r.choice(["match", "match", "optional", "count"])
        rows = [] if length is None else [str(length)]
        if "b." in text(x):
            # The end the walk looks for is not known before it: refused.
            self.emit(f"MATCH p = {path} RETURN count(*) AS c", ["0A000"])
        elif form == "match":
            self.emit(f"MATCH p = {path} RETURN size(relationships(p)) AS n", rows)
        elif form == "optional":
            self.emit(f"OPTIONAL MATCH p = {path} RETURN size(relationships(p)) AS n", rows or ["null"])
        else:
            self.emit(f"MATCH p = {path} RETURN count(*) AS c", [str(len(rows))])


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--graphs", type=int, default=20)
    parser.add_argument("--queries", type=int, default=60)
    args = parser.parse_args()
    generator = Generator(args.seed)
    for g in range(args.graphs):
        graph = Graph(generator.rng)
        generator.setup(graph, g)
        for q in range(args.queries):
            generator.query(graph, g)
            if q % 4 == 0:
                generator.shortest(graph, g)
    print(f"# gen_pattern_map_corpus.py --seed {args.seed} --graphs {args.graphs} --queries {args.queries}")
    print("\n".join(generator.lines))


if __name__ == "__main__":
    main()
