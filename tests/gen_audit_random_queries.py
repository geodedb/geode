# Random queries over small graphs with NULLs, hops, NEXT, LET and WITH, each
# answered by a plain evaluator of its own (the independent reference).
# Writes the cases tests/test_audit_random_queries.zig runs:
#   python3 tests/gen_audit_random_queries.py tests/audit_random_queries.txt [seed graphs per_graph]
import random
import sys

random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 5122026)
R = random.choice
GRAPHS, PER = (int(sys.argv[3]), int(sys.argv[4])) if len(sys.argv) > 4 else (4, 60)
out = []


def lit(x):
    if x is None:
        return "null"
    if x is True:
        return "true"
    if x is False:
        return "false"
    if isinstance(x, list):
        return "[" + ", ".join(map(lit, x)) + "]"
    return str(x)


# expressions: (text, fn(env)); env maps node var->id, scalar var->value
def prop(v, p):
    return f"{v}.{p}", lambda e: PR[e[v]].get(p)


def num(nv, sv, d=1):
    k = random.random()
    if sv and k < 0.4:
        s = R(sv)
        return s, lambda e: e[s]
    if nv and k < 0.8 or (d == 0 and nv):
        return prop(R(nv), R(["k", "k", "g", "i"]))
    if d == 0 or k < 0.87:
        c = random.randint(0, 4)
        return str(c), lambda e: c
    a, b = num(nv, sv, 0), num(nv, sv, 0)
    z = R("+c")
    if z == "+":
        return f"({a[0]} + {b[0]})", lambda e: None if a[1](e) is None or b[1](e) is None else a[1](e) + b[1](e)
    return f"coalesce({a[0]}, {b[0]})", lambda e: b[1](e) if a[1](e) is None else a[1](e)


def cond(nv, sv, d=1):
    k = random.random()
    if d and k < 0.3:
        a, b = cond(nv, sv, 0), cond(nv, sv, 0)
        z = R(["AND", "OR"])

        def f(e):
            x, y = a[1](e), b[1](e)
            if z == "AND":
                return False if x is False or y is False else None if x is None or y is None else True
            return True if x or y else None if x is None or y is None else False

        return f"({a[0]} {z} {b[0]})", f
    if d and k < 0.4:
        a = cond(nv, sv, 0)
        return f"NOT ({a[0]})", lambda e: None if a[1](e) is None else not a[1](e)
    if k < 0.5:
        a = num(nv, sv, 0)
        n = R([0, 1])
        return f"{a[0]} IS {'NOT ' if n else ''}NULL", lambda e: (a[1](e) is None) != bool(n)
    a, b = num(nv, sv), num(nv, sv, 0)
    o = R(["<", ">", "=", "<>", "<=", ">="])
    F = {
        "<": lambda x, y: x < y,
        ">": lambda x, y: x > y,
        "=": lambda x, y: x == y,
        "<>": lambda x, y: x != y,
        "<=": lambda x, y: x <= y,
        ">=": lambda x, y: x >= y,
    }[o]
    return f"{a[0]} {o} {b[0]}", lambda e: None if a[1](e) is None or b[1](e) is None else F(a[1](e), b[1](e))


def pats(names, outer, maxn=2):
    """pattern list text + matcher generator(env)"""
    parts = []
    new = []
    for _ in range(random.randint(1, maxn)):
        a = R(outer + new) if (outer + new) and random.random() < 0.4 else names.pop(0)
        if a not in outer + new:
            new.append(a)
        if random.random() < 0.5:
            parts.append(("n", a))
            continue
        b = names.pop(0) if random.random() < 0.85 or not new else R(new)
        if b not in outer + new:
            new.append(b)
        d = R("rlu")
        q = R([None, None, (1, 2), (0, 1)])
        parts.append(("e", a, b, d, q))
    t = []
    for p in parts:
        if p[0] == "n":
            t.append(f"({p[1]}{':V@' if p[1] not in outer else ''})")
            continue
        left, r = {"r": ("-", "->"), "l": ("<-", "-"), "u": ("-", "-")}[p[3]]
        t.append(
            f"({p[1]}{':V@' if p[1] not in outer else ''}){left}[:T@{'' if not p[4] else f'*{p[4][0]}..{p[4][1]}'}]{r}({p[2]}{':V@' if p[2] not in outer else ''})"
        )

    def run(env, i=0):
        if i == len(parts):
            yield env
            return
        p = parts[i]
        for a in [env[p[1]]] if p[1] in env else range(1, N + 1):
            e = {**env, p[1]: a}
            if p[0] == "n":
                yield from run(e, i + 1)
                continue
            for b in walk(a, p[3], p[4]):
                if p[2] in e:
                    if e[p[2]] == b:
                        yield from run(e, i + 1)
                else:
                    yield from run({**e, p[2]: b}, i + 1)

    return ", ".join(t), run, new


def step(n, d):
    for a, b in E:
        if d != "l" and a == n:
            yield b
        if d != "r" and b == n and not (d == "u" and a == b):
            yield a


def walk(n, d, q):
    if not q:
        yield from step(n, d)
        return
    st = [[n]]
    while st:
        x = st.pop()
        if len(x) - 1 >= q[0]:
            yield x[-1]
        if len(x) - 1 < q[1]:
            for m in step(x[-1], d):
                if m not in x:
                    st.append(x + [m])


def sub(outer, nm):
    t, run, new = pats(nm, outer, 3)
    c = cond(outer + new, []) if random.random() < 0.8 else None

    def cnt(e):
        return sum(1 for b in run({v: e[v] for v in outer}) if c is None or c[1](b) is True)

    return f"{{ MATCH {t}{' WHERE ' + c[0] if c else ''} }}", cnt


def lst(nv, sv, d=1):
    k = random.random()
    if k < 0.5:
        a, b = random.randint(-1, 2), random.randint(0, 5)
        s = R([None, None, 2, -1])
        v = list(range(a, b, s or 1))
        return f"range({a}, {b}{f', {s}' if s else ''})", lambda e: v
    if k < 0.65:
        x = num(nv, sv, 0)
        return f"range(0, {x[0]})", lambda e: None if x[1](e) is None else list(range(0, x[1](e)))
    if k < 0.8 or not d:
        xs = [num(nv, sv, 0) for _ in range(random.randint(0, 3))]
        return "[" + ", ".join(x[0] for x in xs) + "]", lambda e: [x[1](e) for x in xs]
    return comp(nv, sv, 0)


VC = [0]


def fresh():
    VC[0] += 1
    return f"x{VC[0]}"


def comp(nv, sv, d=1):
    s = lst(nv, sv, d)
    x = fresh()
    c = cond(nv, sv + [x]) if random.random() < 0.6 else None
    m = num(nv, sv + [x]) if not d or random.random() < 0.7 else comp(nv, sv + [x], 0)

    def f(e):
        got = s[1](e)
        if got is None:
            return []
        return [m[1]({**e, x: y}) for y in got if c is None or c[1]({**e, x: y}) is True]

    return f"[{x} IN {s[0]}{' WHERE ' + c[0] if c else ''} | {m[0]}]", f


def quant(nv, sv):
    q = R(["all", "any", "none", "single"])
    s = lst(nv, sv)
    x = fresh()
    c = cond(nv, sv + [x])

    def f(e):
        got = s[1](e)
        if got is None:
            return q in ("all", "none")
        n = sum(1 for y in got if c[1]({**e, x: y}) is True)
        return {"all": n == len(got), "any": n > 0, "none": n == 0, "single": n == 1}[q]

    return f"{q}({x} IN {s[0]} WHERE {c[0]})", f


def pcomp(nv):
    a = R(nv)
    b, r = fresh(), fresh()
    d = R("rlu")
    q = R([None, (1, 2)])
    left, rr = {"r": ("-", "->"), "l": ("<-", "-"), "u": ("-", "-")}[d]
    c = cond([a, b], []) if random.random() < 0.5 else None
    m = R([r, f"[{b}.k, {r}]", "1", b])
    t = f"size([({a}){left}[{r}:T@{'*1..2' if q else ''}]{rr}({b}:V@){' WHERE ' + c[0] if c else ''} | {m}])"
    return t, lambda e: sum(1 for y in walk(e[a], d, q) if c is None or c[1]({**e, b: y}) is True)


def item(nv, sv):
    k = random.random()
    if k < 0.2:
        return num(nv, sv)
    if k < 0.4 and nv:
        s = sub(nv, [f"s{i}" for i in range(9)])
        return "COUNT " + s[0], s[1]
    if k < 0.5 and nv:
        s = sub(nv, [f"s{i}" for i in range(9)])
        return "EXISTS " + s[0], lambda e: s[1](e) > 0
    if k < 0.7:
        return comp(nv, sv)
    if k < 0.85:
        return quant(nv, sv)
    if nv:
        return pcomp(nv)
    return comp(nv, sv)


def where(nv, sv):
    k = random.random()
    if k < 0.5 or not nv:
        return cond(nv, sv)
    if k < 0.75:
        s = sub(nv, [f"s{i}" for i in range(9)])
        z = R(["", "NOT "])
        return f"{z}EXISTS {s[0]}", lambda e: (s[1](e) > 0) == (z == "")
    return quant(nv, sv)


def one():
    kind = R(["ret", "ret", "ret", "agg", "call", "with", "with", "sp", "next", "opt", "let", "wm"])
    nm = ["a", "b", "c", "d", "e", "f"]
    t, run, nv = pats(nm, [], 2)
    w = where(nv, []) if random.random() < 0.6 else None
    head = f"MATCH {t}" + (f" WHERE {w[0]}" if w else "")
    B = [e for e in run({}) if w is None or w[1](e) is True]
    if len(B) > 300:
        return
    if kind == "opt":
        o = nm.pop(0)
        p = R(nv)
        c = cond([p, o], [])
        B2 = []
        for e in B:
            m = [{**e, o: y} for y in step(e[p], "r") if c[1]({**e, o: y}) is True]
            B2 += m or [{**e, o: 0}]
        its = [prop(o, "i"), prop(p, "i"), num([p, o], [])]
        return head + f" OPTIONAL MATCH ({p})-[:T@]->({o}:V@) WHERE {c[0]} RETURN " + ", ".join(
            f"{x[0]} AS r{i}" for i, x in enumerate(its)
        ), [[x[1](e) for x in its] for e in B2]
    if kind == "ret":
        its = [prop(R(nv), "i")] + [item(nv, []) for _ in range(R([1, 2]))]
        return head + " RETURN " + ", ".join(f"{x[0]} AS r{i}" for i, x in enumerate(its)), [
            [x[1](e) for x in its] for e in B
        ]
    if kind in ("agg", "call"):
        x = num(nv, [])
        vals = [x[1](e) for e in B]
        nn = [v for v in vals if v is not None]
        f = R(["count", "min", "max", "sum"]) if nn else "count"
        val = {"count": len(nn), "min": min(nn) if nn else None, "max": max(nn) if nn else None, "sum": sum(nn)}[f]
        if kind == "agg":
            return head + f" RETURN {f}({x[0]}) AS c, count(*) AS n", [[val, len(B)]]
        z = random.random()
        # An unaliased column is named after its function; only COUNT of
        # these is a name a later clause can write.
        h = f if f == "count" else "v"
        al = "" if f == "count" else " AS v"
        if z < 0.4:
            return f"CALL {{ {head} RETURN {f}({x[0]}){al} }} RETURN {h}", [[val]]
        if z < 0.7:
            return f"CALL {{ {head} RETURN {f}({x[0]}){al} }} WITH {h} WHERE {h} > 1 RETURN {h}", [
                [val]
            ] if val is not None and val > 1 else []
        p = R(nv)
        return f"CALL {{ {head} RETURN {p}.k, {x[0]} AS y }} RETURN y, k", [[x[1](e), PR[e[p]].get("k")] for e in B]
    if kind == "with":
        p = R(nv)
        x = item(nv, [])
        xl = isinstance(x[1](B[0]), list) if B else True
        c = cond([p], [] if xl else ["y"]) if not (B and isinstance(x[1](B[0]), bool)) else cond([p], [])
        dup = R(["", f", {p}", f", {p}.i + 1, {p}.i + 2"])
        q = head + f" WITH {p}, {x[0]} AS y{dup} WHERE {c[0]}"
        S = [{p: e[p], "y": x[1](e)} for e in B]
        S = [e for e in S if c[1](e) is True]
        if random.random() < 0.5:
            return q + f" RETURN {p}.i, y", [[PR[e[p]]["i"], e["y"]] for e in S]
        s = sub([p], [f"s{i}" for i in range(9)])
        return q + f" RETURN {p}.i, COUNT {s[0]} AS z", [[PR[e[p]]["i"], s[1](e)] for e in S]
    if kind == "next":
        p = R(nv)
        u = cond(["w"], ["k"])
        return head + f" RETURN {p}.k NEXT MATCH (w:V@) WHERE {u[0]} RETURN k, w.i", [
            [PR[e[p]].get("k"), y] for e in B for y in range(1, N + 1) if u[1]({"k": PR[e[p]].get("k"), "w": y}) is True
        ]
    if kind == "let":
        p = R(nv)
        x = num(nv, [])
        y = num(nv, ["y"], 1)
        return head + f" LET y = {x[0]}, b0 = {p} RETURN y, b0.i AS r0, {y[0]} AS r1", [
            [x[1](e), PR[e[p]]["i"], y[1]({**e, "y": x[1](e)})] for e in B
        ]
    if kind == "wm":
        p = R(nv)
        o = nm.pop(0)
        u = cond([p, o], [])
        S = [{p: e[p]} for e in B]
        B2 = [{**e, o: y} for e in S for y in step(e[p], "r") if u[1]({**e, o: y}) is True]
        return (
            head + f" WITH {p} MATCH ({p})-[:T@]->({o}:V@) WHERE {u[0]} LET b0 = {p} RETURN b0.i AS r0, {o}.i AS r1",
            [[PR[e[p]]["i"], PR[e[o]]["i"]] for e in B2],
        )
    if kind == "sp":
        a, b = random.sample(range(1, N + 1), 2)
        fr = [a]
        dist = {a: 0}
        while fr:
            n = fr.pop(0)
            for m in step(n, "r"):
                if m not in dist:
                    dist[m] = dist[n] + 1
                    fr.append(m)
        L = dist.get(b)
        lo = random.randint(0, 3)
        ok = L is not None and lo < L
        r = R([("count(*)", int(ok)), ("count(*) + 1", int(ok) + 1), ("count(p)", int(ok)), ("length(p)", None)])
        return (
            f"MATCH p = shortestPath((a:V@ {{i: {a}}})-[:T@*]->(b:V@ {{i: {b}}})) WHERE length(p) > {lo} RETURN {r[0]}",
            ([[L]] if ok else []) if r[1] is None else [[r[1]]],
        )


n = 0
for g in range(GRAPHS):
    N = R([3, 4, 5])
    PR = {0: {}}
    for i in range(1, N + 1):
        PR[i] = {"i": i}
        if random.random() < 0.7:
            PR[i]["k"] = random.randint(0, 4)
        if random.random() < 0.7:
            PR[i]["g"] = random.randint(0, 2)
        out.append(("S", f"CREATE (:V{g} {{" + ", ".join(f"{a}: {b}" for a, b in PR[i].items()) + "})", ""))
    E = [(random.randint(1, N), random.randint(1, N)) for _ in range(random.randint(3, 6))]
    for a, b in E:
        out.append(("S", f"MATCH (a:V{g} {{i:{a}}}),(b:V{g} {{i:{b}}}) CREATE (a)-[:T{g}]->(b)", ""))
    m = 0
    while m < PER:
        x = one()
        if not x:
            continue
        m += 1
        n += 1
        out.append(("Q", x[0].replace("@", str(g)), "|".join(sorted(", ".join(map(lit, r)) for r in x[1]))))
n = sum(o[0] == "Q" for o in out)
with open(sys.argv[1], "w") as dst:
    dst.write("".join("\t".join(o).rstrip("\t") + "\n" for o in out))
print(n)
