#!/usr/bin/env python3
"""Fault study: after the start-up test, how often does a DMA copy go wrong with
nobody told? One stuck-at-0/1 fault per run, on the output of one gate of the
synthesised network, tile interfaces or gateway (Yosys netlists of the RTL,
which is not changed).

    python3 benchmarks/run_fault_study.py build MESH       # netlists and simulators for a MESH x MESH network
    python3 benchmarks/run_fault_study.py single MESH [N]  # N random faults per block (default 1000)
    python3 benchmarks/run_fault_study.py detour MESH [N]  # the router and self-test faults that did nothing
                                                           # alone, again with each link dead
    python3 benchmarks/run_fault_study.py pairs MESH       # every pair of links silent from power-up (all RTL)
    python3 benchmarks/run_fault_study.py flips MESH       # every link flipping a bit of each flit from power-up,
                                                           # and one flit corrupted on each link 5 times (all RTL)

See tb/tb_fault.v for one run and tb/fault_vpi.c for how a fault is applied.
Raw results: build/fs/*.jsonl (an interrupted run resumes). The sample is drawn
with a fixed seed, so the runs repeat exactly.
"""
import itertools
import json
import math
import os
import random
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from cooklib import BUILD, REPO, sh

FS = BUILD / "fs"
R, I = "rtl/router", "rtl/network_interface"
SRC = {"router": ("noc_router", [f"{R}/noc_router.v"]), "bist": ("bist_node", [f"{R}/bist_node.v"]),
       "link": ("link_buffer", [f"{R}/link_buffer.v"]),
       "ni": ("ni", [f"{I}/ni.v", f"{I}/address_decoder.v"]),
       "gw": ("gw_ni", ["rtl/dma_ddr/gw_ni.v", f"{I}/address_decoder.v"])}
NAMES = {"router": "router", "bist": "self-test circuit", "link": "link buffer", "ni": "tile interface",
         "gw": "gateway"}
# the parameters noc_mesh.v and tb_fault.v set, and the test that picks the gate-level instance
PARAMS = {"router": "MY_X MY_Y PORT_EXISTS WD_PRESCALE_W WD_LOCK_LIMIT WD_STARVE_LIMIT", "bist":
          "PORT_EXISTS MY_ID PHASE_CYCLES NVEC", "link": "DEPTH FAULT FBIT FVAL", "ni": "MY_ID GW_ID RD_PROTECT",
          "gw": "MY_ID ZONE_EN"}
PICK = {"router": "MY_Y*`NOC_MESH_X + MY_X == `GATE_RT", "bist": "MY_ID == `GATE_BI", "link": "`GATE_LB",
        "ni": "MY_ID == `GATE_NI", "gw": "`GATE_GW"}
SEED = 20261203


def instances(block, n):
    """Instances of a block on an n x n mesh that can be the gate-level one."""
    return {"router": range(n*n), "bist": range(n*n), "link": [0], "ni": range(n*n - 1), "gw": [0]}[block]


def params(block, inst, n):
    x, y = inst % n, inst // n
    exists = 16 + 8*(x > 0) + 4*(x < n-1) + 2*(y < n-1) + (y > 0)
    return {"router": {"MY_X": x, "MY_Y": y, "PORT_EXISTS": f"5'd{exists}"},
            "bist": {"MY_ID": inst, "PORT_EXISTS": f"5'd{exists}"}, "link": {},
            "ni": {"MY_ID": inst, "GW_ID": n*n - 1, "RD_PROTECT": 1},
            "gw": {"MY_ID": n*n - 1, "ZONE_EN": int(n == 2)}}[block]


def wrap(block, pl):
    """The module under its own name: gates for the picked instance, RTL for the rest."""
    mod = SRC[block][0]
    par = PARAMS[block].split()
    wid = lambda q: "[4:0] " if q == "PORT_EXISTS" else ""
    default = {"PORT_EXISTS": "5'b11111", "WD_PRESCALE_W": 2, "WD_LOCK_LIMIT": 8, "WD_STARVE_LIMIT": 64,
               "PHASE_CYCLES": 32, "NVEC": "`NOC_LB_DEPTH", "DEPTH": "`NOC_LB_DEPTH"}
    decl = ",\n".join(f"    {d} wire [{w - 1}:0] {q}" for q, d, w in pl)
    rtl = ", ".join(f".{q}({q})" for q, d, w in pl)
    gate = ", ".join(f".{q}({q})" if w == 1 else ", ".join(f".\\{q}[{i}] ({q}[{i}])" for i in range(w))
                     for q, d, w in pl if not q.startswith("cap_"))
    return (f"module {mod} #({', '.join(f'parameter {wid(q)}{q} = {default.get(q, 0)}' for q in par)}) (\n{decl}\n);\n"
            f"generate if ({PICK[block]}) begin : g\n    {mod}_g u ({gate});\nend else begin : r\n"
            f"    {mod}_rtl #({', '.join(f'.{q}({q})' for q in par)}) u ({rtl});\nend endgenerate\nendmodule\n")


def build_one(n, block, inst):
    """Simulator with one block as gates. Leaves <dir>/sim.out and <dir>/sites.json."""
    d = FS / f"{n}x{n}_{block}{inst}"
    if (d / "sites.json").exists():
        return d
    d.mkdir(parents=True, exist_ok=True)
    mod, files = SRC[block]
    D = f"-DNOC_MESH_X={n} -DNOC_MESH_Y={n}"
    read = f"read_verilog -sv {D} -Irtl/include {' '.join(files)}\n"
    chp = "".join(f"chparam -set {k} {v} {mod}\n" for k, v in params(block, inst, n).items())
    (d / "gates.ys").write_text(
        f"{read}{chp}hierarchy -top {mod}\nproc\nflatten\nwrite_json {d}/ports.json\n"
        + ("delete -port w:cap_*\n" if block == "router" else "") +
        "opt\nmemory -nomap\nopt\n" + ("" if block == "ni" else "memory_map\nopt\n") +
        f"techmap\nopt\nabc -g AND,OR,XOR,MUX\nopt_clean -purge\nrename -top {mod}_g\nsplitnets -ports\n"
        f"opt_clean -purge\nrename -enumerate -pattern fg%\nwrite_json {d}/gates.json\nwrite_verilog -noattr {d}/gates.v\n")
    sh(["yosys", "-q", "-l", str(d / "gates.log"), str(d / "gates.ys")], cwd=REPO)
    # every RTL module keeps its text; only the module name changes
    text, seen = "", set()
    for b, (m, fl) in SRC.items():
        for f in fl:
            if f not in seen:
                seen.add(f)
                t = (REPO / f).read_text()
                text += re.sub(rf"(?m)^module {m}\b", f"module {m}_rtl", t) if f == fl[0] else t
    macros = {"RT": -1, "BI": -1, "LB": 0, "NI": -1, "GW": 0}
    macros[{"router": "RT", "bist": "BI", "link": "LB", "ni": "NI", "gw": "GW"}[block]] = 1 if block in ("link", "gw") else inst
    for b in SRC:                                        # wrappers need every block's port list
        pj = d / f"ports_{b}.json"
        chp = "".join(f"chparam -set {k} {v} {SRC[b][0]}; " for k, v in params(b, 0, n).items())
        sh(["yosys", "-q", "-p", f"read_verilog -sv {D} -Irtl/include {' '.join(SRC[b][1])}; {chp}"
            f"hierarchy -top {SRC[b][0]}; proc; flatten; write_json {pj}"], cwd=REPO)
        top = next(m for m in json.loads(pj.read_text())["modules"].values() if int(m["attributes"].get("top", "0"), 2))
        pl = [(q, p["direction"], len(p["bits"])) for q, p in top["ports"].items()]
        w = wrap(b, pl)
        if b != block:                                   # no gates for this block: RTL only
            w = re.sub(r"generate if .*?end else begin : r", "generate if (1) begin : r", w, flags=re.S)
        text += w
    (d / "wrap.v").write_text(text)
    compile_sim(d, n, macros, "sim.out")
    sh(["vvp", "-n", "-M", str(FS), "-m", "fault_vpi", str(d / "sim.out"), f"+list={d}/nets.txt"])
    # fault sites: the outputs of every gate, register and memory of the netlist
    m = json.loads((d / "gates.json").read_text())["modules"][f"{mod}_g"]
    nets = {}
    for q, v in m["netnames"].items():
        if len(v["bits"]) == 1:
            nets.setdefault(v["bits"][0], q)
    outs = {nets[b] for c in m["cells"].values() for p, bits in c["connections"].items()
            if c["port_directions"][p] == "output" for b in bits if b in nets}
    clean = lambda s: s.replace("\\", "").replace(" ", "")
    outs = {clean(o) for o in outs}
    ids = []
    for i, line in enumerate((d / "nets.txt").read_text().splitlines()):
        path, _, name = clean(line).partition(".g.u.")
        if name in outs:
            ids.append(i)
    inst_count = len(ids) / max(1, len(outs))
    (d / "sites.json").write_text(json.dumps({"ids": ids, "gates": len(outs), "found": inst_count}))
    for f in [d / "gates.json", *d.glob("ports*.json")]:   # large, and only needed above
        f.unlink()
    return d


def compile_sim(d, n, macros, out):
    sh(["iverilog", "-g2012", f"-DNOC_MESH_X={n}", f"-DNOC_MESH_Y={n}", *[f"-DGATE_{k}={v}" for k, v in macros.items()],
        "-Irtl/include", "-s", "tb_fault", "-o", str(d / out), "tb/tb_fault.v", "tb/axi_dma_model.v",
        "rtl/integrated/mesh/noc_mesh.v", f"{R}/end_buff.v", str(d / "wrap.v"), str(d / "gates.v")], cwd=REPO)


def rtl_sim(n):
    """The gateway build compiled with every block as RTL, for the link checks."""
    d = build_one(n, "gw", 0)
    if not (d / "rtl.out").exists():
        compile_sim(d, n, {"RT": -1, "BI": -1, "LB": 0, "NI": -1, "GW": 0}, "rtl.out")
    return d


def vpi():
    FS.mkdir(parents=True, exist_ok=True)
    sh(["cp", str(REPO / "tb/fault_vpi.c"), str(FS)])
    subprocess.run(["iverilog-vpi", "fault_vpi.c"], cwd=FS, capture_output=True)


def build(n):
    vpi()
    jobs = [(n, b, i) for b in SRC for i in instances(b, n)]
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for (nn, b, i), d in zip(jobs, pool.map(lambda j: build_one(*j), jobs)):
            s = json.loads((d / "sites.json").read_text())
            print(f"{n}x{n} {b}{i}: {s['gates']} gate outputs, simulator copies of each: {s['found']:.2f}")


FIELDS = re.compile(r"FS ready=(\S+) bist=(\S+) rts=(\S+) dead=(\S+) avail=(\S+) told=(\S+) right=(\S+) cmp=(\S+) "
                    r"stray=(\d+) ni=(\S+) rt=(\S+) cyc=(\d+) lim=(\S+) hit=(\S+)\s+FL ([\d ]+)")


def sim(d, net=None, stuck=0, fault="0", args=(), exe="sim.out"):
    cmd = ["vvp", "-n", "-M", str(FS), "-m", "fault_vpi", str(d / exe), f"+fault={fault}", *args]
    if net is not None:
        cmd += [f"+net={net}", f"+stuck={stuck}"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=3600)
    except subprocess.TimeoutExpired:
        return None
    m = FIELDS.search(r.stdout)
    if not m:
        return None
    r = dict(zip("ready bist rts dead avail told right cmp stray ni rt cyc lim hit fl".split(), m.groups()))
    r["fl"] = [int(x) for x in r["fl"].split()]
    return r


def classify(r, gold):
    """(what the start-up test said, what happened to the copies)"""
    if r is None:
        return "no result", "no result"
    if r["ready"] != "1":
        return "never starts", "none made"
    test = "healthy" if all(r[k] == gold[k] for k in ("bist", "rts", "dead", "avail")) else "caught"
    false_done = [i for i, (t, g) in enumerate(zip(r["told"], r["right"])) if t == "1" and g != "1"]
    ni, rt = r["ni"].strip("0") != "", r["rt"].strip("0") != ""
    flag = "flag in an interface" if ni else "flag in a router only" if rt else "silent"
    if false_done:
        return test, f"wrong data, told done: {flag}"
    if int(r["stray"]):
        return test, f"other memory changed: {flag}"
    if r["told"].count("1") != len(r["told"]):
        return test, "requester knew"
    return test, "harmless"


def gold_of(n, fault="0"):
    return sim(build_one(n, "gw", 0), fault=fault)


def run_all(jobs, out, gold_by_fault):
    """jobs: dicts with n, block, inst, net, stuck, fault. Appends to `out`, skipping jobs already there."""
    key = lambda j: (j["n"], j["block"], j["inst"], j["net"], j["stuck"], j["fault"])
    done = set()
    if out.exists():
        done = {key(json.loads(l)) for l in out.read_text().splitlines()}
    todo = [j for j in jobs if key(j) not in done]
    print(f"{out.name}: {len(jobs)} runs, {len(todo)} to do", flush=True)

    def one(j):
        r = sim(build_one(j["n"], j["block"], j["inst"]), j["net"], j["stuck"], j["fault"])
        test, what = classify(r, gold_by_fault[j["fault"]])
        return {**j, "test": test, "what": what, "raw": r}
    with ThreadPoolExecutor(os.cpu_count()) as pool, out.open("a") as f:
        for r in pool.map(one, todo):
            f.write(json.dumps(r) + "\n"); f.flush()


def sample(n, block, count):
    pop = [(i, net, v) for i in instances(block, n)
           for net in json.loads((build_one(n, block, i) / "sites.json").read_text())["ids"] for v in (0, 1)]
    rnd = random.Random(f"{SEED}-{n}-{block}")
    return len(pop), rnd.sample(pop, min(count, len(pop)))


def single(n, count=1000):
    build(n)
    g = gold_of(n)
    jobs, pops = [], {}
    for b in SRC:
        pops[b], picks = sample(n, b, count)
        jobs += [dict(n=n, block=b, inst=i, net=net, stuck=v, fault="0") for i, net, v in picks]
    (FS / f"pop{n}.json").write_text(json.dumps(pops))
    random.Random(SEED).shuffle(jobs)                  # so a partial run is an unbiased sample too
    run_all(jobs, FS / f"single{n}.jsonl", {"0": g})


def detour(n=2, count=10**9):
    """Router and self-test faults that did nothing alone, each again with one link dead."""
    rows = [json.loads(l) for l in (FS / f"single{n}.jsonl").read_text().splitlines()]
    quiet = [r for r in rows if r["block"] in ("router", "bist") and r["test"] == "healthy" and r["what"] == "harmless"]
    quiet = quiet[:count]
    links = [f"{1 << (t*4 + d):x}" for t in range(n*n) for d in range(4)
             if 0 <= t % n + (d == 2) - (d == 3) < n and 0 <= t // n + (d == 1) - (d == 0) < n]
    gold = {l: gold_of(n, l) for l in links}
    jobs = [dict(n=n, block=r["block"], inst=r["inst"], net=r["net"], stuck=r["stuck"], fault=l)
            for r in quiet for l in links]
    random.Random(SEED).shuffle(jobs)
    run_all(jobs, FS / f"detour{n}.jsonl", gold)


def links(n):
    """Every directed link: (fault bit tile*4 + d, dead-mask bit of the link it belongs to)."""
    out = []
    for t in range(n*n):
        x, y = t % n, t // n
        for d, ok, bit in ((0, y > 0, 2*(t-n)+1), (1, y < n-1, 2*t+1), (2, x < n-1, 2*t), (3, x > 0, 2*(t-1))):
            if ok:
                out.append((t*4 + d, bit))
    return out


def judge_links(n, r, dead):
    """Links in `dead` (mask bits) are gone from power-up. Tiles still joined to the
    gateway must stay available with every copy right; cut-off tiles must be
    unavailable and never told done. Returns (tiles cut off, list of problems)."""
    if r is None:
        return 0, ["no result"]
    nt, w = n*n, 2*n*n
    alive = {(a, b) for a in range(nt) for b in range(nt) if b == a + 1 and a % n < n-1 and 2*a not in dead
             or b == a + n and 2*a + 1 not in dead}
    conn, todo = {nt - 1}, [nt - 1]
    while todo:
        t = todo.pop()
        for a, b in alive:
            for u, v in ((a, b), (b, a)):
                if u == t and v not in conn:
                    conn.add(v); todo.append(v)
    xdead, dv = sum(1 << b for b in dead), int(r["dead"], 16)
    told, right = r["told"][::-1], r["right"][::-1]        # index 3*tile + copy
    bad = [] if r["ready"] == "1" else ["not ready"]
    bad += [f"router {t} mask" for t in sorted(conn) if (dv >> (w*t)) & ((1 << w) - 1) != xdead][:1]
    if int(r["avail"], 16) != sum(1 << t for t in conn):
        bad.append(f"avail={r['avail']}")
    for k in range(3*(nt - 1)):
        t = k // 3
        if told[k] == "1" and right[k] != "1":
            bad.append(f"WRONG DATA TOLD DONE tile {t} copy {k % 3}")
        elif (told[k] == "1") != (t in conn):
            bad.append(f"tile {t} copy {k % 3} told={told[k]}")
    if r["stray"] != "0":
        bad.append(f"stray={r['stray']}")
    if r["lim"] != "0":
        bad.append("time limit")
    return nt - len(conn), bad


def link_runs(name, jobs, judge):
    """jobs: (fault hex, extra plusargs, what to record); writes FS/<name>.jsonl, prints a summary."""
    n = jobs[0][2]["n"]
    d = rtl_sim(n)
    def one(j):
        r = sim(d, fault=j[0], args=j[1], exe="rtl.out")
        return {**j[2], **judge(r, j[2]), "raw": r}
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        rows = list(pool.map(one, jobs))
    (FS / f"{name}.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
    return rows


def pairs(n):
    """Every pair of directed links silent from power-up."""
    vpi()
    jobs = [(f"{(1 << a) | (1 << b):x}", (), dict(n=n, links=[a, b], dead=sorted({x, y})))
            for (a, x), (b, y) in itertools.combinations(links(n), 2)]
    def judge(r, j):
        cut, bad = judge_links(n, r, set(j["dead"]))
        return {"cut": cut, "bad": bad}
    rows = link_runs(f"pairs{n}", jobs, judge)
    bad = [r for r in rows if r["bad"]]
    print(f"{n}x{n}: {len(rows)} link pairs, {sum(r['cut'] > 0 for r in rows)} cut tiles off: "
          f"{len(rows) - len(bad)} as expected, {len(bad)} not")
    for r in bad[:20]:
        print("  ", r["links"], "; ".join(r["bad"]))


def flips(n, times=5):
    """Every directed link flipping a bit of each flit from power-up; then one flit
    corrupted on each link, `times` times, at flits drawn from those it carries."""
    vpi()
    gold = sim(rtl_sim(n), exe="rtl.out")
    jobs = [(f"{1 << a:x}", ("+flip",), dict(n=n, kind="always", link=a, dead=[x])) for a, x in links(n)]
    for a, x in links(n):
        c = gold["fl"][a]
        for k in random.Random(f"{SEED}-{n}-hit-{a}").sample(range(1, c + 1), min(times, c)):
            jobs.append(("0", (f"+hit={1 << a:x}", f"+hitn={k}"), dict(n=n, kind="once", link=a, flit=k, of=c)))
    def judge(r, j):
        if j["kind"] == "always":
            cut, bad = judge_links(n, r, set(j["dead"]))
            return {"what": "as expected" if not bad else "; ".join(bad)}
        return {"what": classify(r, gold)[1] if r is None or r["hit"] == "1" else "flit never sent"}
    rows = link_runs(f"flips{n}", jobs, judge)
    for kind in ("always", "once"):
        R = [r for r in rows if r["kind"] == kind]
        counts = {}
        for r in R:
            counts[r["what"]] = counts.get(r["what"], 0) + 1
        print(f"{n}x{n} {kind}: {len(R)} runs: " + ", ".join(f"{v} {k}" for k, v in sorted(counts.items())))


def wilson(k, n):
    if n == 0:
        return (0.0, 0.0)
    p, z = k / n, 1.96
    c, h = p + z*z/(2*n), z * math.sqrt(p*(1-p)/n + z*z/(4*n*n))
    return (100*(c-h)/(1+z*z/n), 100*(c+h)/(1+z*z/n))


if __name__ == "__main__":
    {"build": build, "single": single, "detour": detour, "pairs": pairs, "flips": flips}[sys.argv[1]](*map(int, sys.argv[2:]))
