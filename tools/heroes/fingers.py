"""Aggiunge le ossa delle dita a un personaggio riggato da Meshy (24 ossa, mani senza dita).

Il rig automatico si ferma al polso. Qui, per ogni mano:
 1. oltre la linea delle nocche si separano i pezzi della mano che non si toccano fra loro: il blocco delle quattro
    dita (o le dita una per una, se il modello le ha staccate) e il pollice;
 2. di ogni pezzo si misura la distanza lungo la superficie dalla base alla punta: dà la linea di mezzo anche se il
    dito è già curvo, e da che parte sta il palmo (il lato interno della curva);
 3. lungo quella linea si mettono tre ossa (tre falangi), figlie dell'osso della mano, e si ripartiscono i pesi dei
    vertici tra la mano e le tre falangi con passaggi morbidi sulle articolazioni.
Ogni osso ha l'asse X sull'articolazione: ruotarlo attorno a X chiude il dito verso il palmo.

Nomi: <Lato>Finger<n>_<1..3> per i pezzi delle dita (n=0 il più grande), <Lato>Thumb_<1..3> per il pollice.
Scheletro, pesi del resto del corpo, animazioni e texture non cambiano.

uso: python3 tools/heroes/fingers.py rig.glb --out rig_dita.glb
"""
import argparse, heapq, struct
import numpy as np
import pygltflib

CT = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
NC = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}
JOINTS = (.04, .42, .72)        # dove cadono le tre articolazioni lungo il dito (frazione della lunghezza, dalla membrana)
JOINTS_THUMB = (.04, .45, .75)


def view(g, blob, acc_i):
    a = g.accessors[acc_i]; bv = g.bufferViews[a.bufferView]
    dt = np.dtype(CT[a.componentType]); n = NC[a.type]
    off = (bv.byteOffset or 0) + (a.byteOffset or 0); stride = bv.byteStride or dt.itemsize * n
    return np.ndarray((a.count, n), dtype=dt, buffer=blob, offset=off, strides=(stride, dt.itemsize)), a


def comps(n, edges, keep):
    par = np.arange(n)
    def find(a):
        while par[a] != a:
            par[a] = par[par[a]]; a = par[a]
        return a
    for a, b in edges:
        if keep[a] and keep[b]:
            ra, rb = find(a), find(b)
            if ra != rb: par[ra] = rb
    return np.array([find(i) if keep[i] else -1 for i in range(n)])


def geodesic(n, edges, P, seeds, mask):
    adj = [[] for _ in range(n)]
    for a, b in edges:
        if mask[a] and mask[b]:
            w = float(np.linalg.norm(P[a] - P[b])); adj[a].append((b, w)); adj[b].append((a, w))
    g = np.full(n, np.inf); h = []
    for s in seeds: g[s] = 0.0; heapq.heappush(h, (0.0, int(s)))
    while h:
        dd, a = heapq.heappop(h)
        if dd > g[a]: continue
        for b, w in adj[a]:
            if dd + w < g[b]: g[b] = dd + w; heapq.heappush(h, (g[b], b))
    return g


def smooth(e0, e1, x):
    t = np.clip((x - e0) / max(e1 - e0, 1e-9), 0, 1); return t * t * (3 - 2 * t)


def mat_quat(R):
    t = np.trace(R)
    if t > 0:
        s = np.sqrt(t + 1) * 2; q = [(R[2, 1] - R[1, 2]) / s, (R[0, 2] - R[2, 0]) / s, (R[1, 0] - R[0, 1]) / s, .25 * s]
    elif R[0, 0] > R[1, 1] and R[0, 0] > R[2, 2]:
        s = np.sqrt(1 + R[0, 0] - R[1, 1] - R[2, 2]) * 2; q = [.25 * s, (R[0, 1] + R[1, 0]) / s, (R[0, 2] + R[2, 0]) / s, (R[2, 1] - R[1, 2]) / s]
    elif R[1, 1] > R[2, 2]:
        s = np.sqrt(1 + R[1, 1] - R[0, 0] - R[2, 2]) * 2; q = [(R[0, 1] + R[1, 0]) / s, .25 * s, (R[1, 2] + R[2, 1]) / s, (R[0, 2] - R[2, 0]) / s]
    else:
        s = np.sqrt(1 + R[2, 2] - R[0, 0] - R[1, 1]) * 2; q = [(R[0, 2] + R[2, 0]) / s, (R[1, 2] + R[2, 1]) / s, .25 * s, (R[1, 0] - R[0, 1]) / s]
    q = np.array(q); return (q / np.linalg.norm(q)).tolist()


def fingers(P, edges, W, F, log=print):
    """dita come "creste" della distanza dal polso misurata lungo la superficie: ogni punta è un massimo, e il dito
    è tutto quello che sta sopra il punto in cui la sua cresta si unisce a quella di un altro dito (la membrana)"""
    n = len(P); d0 = (W - F) / np.linalg.norm(W - F); t = (P - W) @ d0
    seeds = np.nonzero(t <= np.percentile(t, 6))[0]
    G = geodesic(n, edges, P, seeds, np.ones(n, bool)); G[~np.isfinite(G)] = 0.0; L = G.max(); minp = .10 * L
    adj = [[] for _ in range(n)]
    for a, b in edges: adj[a].append(b); adj[b].append(a)
    order = np.argsort(-G); PALM = -2
    def crests(pair_min):
        comp = np.full(n, -1); top = {}; members = {}; frozen = {}; PALM = -2
        for v in order:
            near = set(int(comp[u]) for u in adj[v] if comp[u] != -1)
            if PALM in near or any(c in frozen for c in near):
                for c in near:   # chi tocca il palmo o un dito già chiuso si chiude qui
                    if c != PALM and c not in frozen:
                        if top[c] - G[v] >= minp: frozen[c] = G[v]
                        else:
                            for u in members[c]: comp[u] = PALM
                comp[v] = PALM; continue
            if not near: comp[v] = v; top[v] = G[v]; members[v] = [v]; continue
            near = sorted(near, key=lambda c: -top[c]); keep = near[0]
            long = [c for c in near if top[c] - G[v] >= pair_min]
            if len(long) >= 2:   # due creste lunghe si incontrano: è la membrana tra due dita
                for c in near:
                    if c in long: frozen[c] = G[v]
                    else:
                        for u in members[c]: comp[u] = PALM
                comp[v] = PALM; continue
            for c in near[1:]:
                for u in members[c]: comp[u] = keep
                members[keep] += members[c]; del members[c]
            comp[v] = keep; members[keep].append(v)
        return frozen, members, top
    # primo giro per sapere quanto è lungo un dito; nel secondo due creste che si incontrano troppo presto (dita
    # che si toccano di fianco) vengono unite invece di essere tagliate lì: si muoveranno insieme
    frozen, members, top = crests(minp)
    if frozen:
        lf = max(top[c] - g0 for c, g0 in frozen.items()); frozen, members, top = crests(max(minp, .62 * lf))
    out = []
    for c, base_g in frozen.items():
        idx = np.array(members[c]); g = G[idx] - base_g
        if len(idx) < 12: continue
        K = 8; qs = np.quantile(g, np.linspace(0, 1, K + 1)); sl = [(g >= qs[j]) & (g <= qs[j + 1]) for j in range(K)]
        if any(x.sum() == 0 for x in sl): continue
        line = np.array([P[idx][x].mean(0) for x in sl]); gm = np.array([g[x].mean() for x in sl])
        arc = np.concatenate([[0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))]); Ln = arc[-1]
        if Ln < 1e-6: continue
        out.append(dict(idx=idx, s=np.interp(g, gm, arc), L=Ln, line=line, arc=arc, base=base_g))
    return out, L


def pieces(P, edges, W, F, body, log=print):
    """-> lista di (nome, indici, s, L, giunti[3x3], tangenti[3x3], direzione del palmo)"""
    fs, L = fingers(P, edges, W, F, log)
    # una "cresta" troppo lunga o troppo grossa non è un dito: è una manica larga o un guanto pesati sulla mano
    bad = [f for f in fs if f["L"] > .46 * L or len(f["idx"]) > .22 * len(P)]
    if bad: log(f"   scartati {len(bad)} pezzi che non sono dita (maniche, guanti)")
    fs = [f for f in fs if not (f["L"] > .46 * L or len(f["idx"]) > .22 * len(P))]
    if len(fs) < 2: log("   mano lasciata senza dita"); return []
    K = len(fs[0]["line"])
    for f in fs:
        f["dir"] = f["line"][-1] - f["line"][0]; f["dir"] /= np.linalg.norm(f["dir"]); f["mid"] = f["line"][K // 2]
    thumb = None
    if len(fs) >= 3:
        # il pollice si stacca dal palmo più vicino al polso degli altri e punta in un'altra direzione
        mean = np.mean([f["dir"] for f in fs], axis=0); mean /= np.linalg.norm(mean)
        score = [(1 - f["dir"] @ mean) + .8 * (1 - f["base"] / max(g["base"] for g in fs)) for f in fs]
        thumb = int(np.argmax(score))
    rest = [f for i, f in enumerate(fs) if i != thumb]
    fdir = np.mean([f["dir"] for f in rest], axis=0); fdir /= np.linalg.norm(fdir)
    # il palmo: le dita stanno in fila su un piano, e il palmo è una delle due facce di quel piano. Quale delle due lo
    # dice il pollice (sta dalla parte del palmo); senza pollice, in posa ad A il palmo guarda il corpo
    pts = np.concatenate([P[f["idx"]] for f in rest]); c = pts - pts.mean(0); c -= np.outer(c @ fdir, fdir)
    w, v = np.linalg.eigh(c.T @ c); palm = v[:, 1] if len(rest) >= 2 else body - pts.mean(0)
    bows = []
    side = (fs[thumb]["line"][-1] - pts.mean(0)) @ palm if thumb is not None else 0.0
    if abs(side) < .08 * L: side = (body - pts.mean(0)) @ palm
    if side < 0: palm = -palm
    palm -= fdir * (palm @ fdir); palm /= np.linalg.norm(palm)
    log("   palmo verso", np.round(palm, 2), "dita verso", np.round(fdir, 2), "curve misurate:", len(bows), [np.round(b, 2).tolist() for b in bows])
    # ordinate dall'indice al mignolo: l'indice è il più vicino al pollice
    if thumb is not None: rest.sort(key=lambda f: np.linalg.norm(f["line"][0] - fs[thumb]["line"][0]))
    out = []
    for i, f in enumerate(rest + ([fs[thumb]] if thumb is not None else [])):
        is_thumb = thumb is not None and i == len(rest)
        if is_thumb:   # il pollice chiude verso le altre dita
            pd = np.mean([g["mid"] for g in rest], axis=0) - f["mid"]
        else: pd = palm
        joints = []; tangs = []
        for jf in (JOINTS_THUMB if is_thumb else JOINTS):
            js = jf * f["L"]; j = min(max(int(np.searchsorted(f["arc"], js)), 1), K - 1)
            w = (js - f["arc"][j - 1]) / max(f["arc"][j] - f["arc"][j - 1], 1e-9); joints.append(f["line"][j - 1] + w * (f["line"][j] - f["line"][j - 1]))
            j2 = min(j + 2, K - 1); tg = f["line"][j2] - f["line"][j - 1]; tangs.append(tg / max(np.linalg.norm(tg), 1e-12))
        p = pd - f["dir"] * (pd @ f["dir"]); p /= max(np.linalg.norm(p), 1e-9)
        name = "Thumb" if is_thumb else "Finger%d" % i
        log(f"   {name}: {len(f['idx'])} vertici, lungo {f['L'] / L * 100:.0f}% della mano")
        out.append((name, f["idx"], f["s"], f["L"], np.array(joints), np.array(tangs), p, JOINTS_THUMB if is_thumb else JOINTS))
    return out


def main():
    ap = argparse.ArgumentParser(); ap.add_argument("glb"); ap.add_argument("--out", required=True)
    o = ap.parse_args()
    g = pygltflib.GLTF2().load(o.glb); blob = bytearray(g.binary_blob())
    skin = g.skins[0]; names = [g.nodes[j].name for j in skin.joints]
    ibm, _ = view(g, blob, skin.inverseBindMatrices)
    ibms = [m.reshape(4, 4).T.astype(np.float64) for m in ibm]
    bind = [np.linalg.inv(m) for m in ibms]
    body = bind[names.index("Hips")][:3, 3]
    new_ibm = []
    for side in ("Right", "Left"):
        hj = names.index(side + "Hand"); Bh = bind[hj]; W = Bh[:3, 3]; F = bind[names.index(side + "ForeArm")][:3, 3]
        scale = np.linalg.norm(Bh[:3, 0])   # il rig lavora in centimetri sotto un nodo scalato
        parts = []; allp = []; tris = []; base = 0
        for mesh in g.meshes:
            for pr in mesh.primitives:
                at = pr.attributes
                if at.JOINTS_0 is None or at.POSITION is None or pr.indices is None: continue
                J, _ = view(g, blob, at.JOINTS_0); Wt, wa = view(g, blob, at.WEIGHTS_0); wt = Wt.astype(np.float64)
                if wa.componentType == 5121: wt /= 255.0
                elif wa.componentType == 5123: wt /= 65535.0
                hand = (wt * (J == hj)).sum(1) > .5
                if not hand.any(): continue
                P, _ = view(g, blob, at.POSITION)
                idx = np.nonzero(hand)[0]; local = -np.ones(len(P), dtype=np.int64); local[idx] = base + np.arange(len(idx))
                I = view(g, blob, pr.indices)[0].reshape(-1, 3).astype(np.int64)
                ok = hand[I].all(1); tris.append(local[I[ok]])
                parts.append((J, Wt, wa, idx, base)); allp.append(P[idx].astype(np.float64)); base += len(idx)
        if not parts: print(side, "nessun vertice"); continue
        allp = np.concatenate(allp); tris = np.concatenate(tris)
        key = np.round(allp / max(np.ptp(allp), 1e-9), 5); uniq, inv = np.unique(key, axis=0, return_inverse=True); inv = inv.ravel()
        Pw = np.zeros((len(uniq), 3)); np.add.at(Pw, inv, allp); Pw /= np.bincount(inv)[:, None]
        tw = inv[tris]; ed = np.concatenate([tw[:, [0, 1]], tw[:, [1, 2]], tw[:, [2, 0]]]); ed = ed[ed[:, 0] != ed[:, 1]]
        edges = np.unique(np.sort(ed, axis=1), axis=0)
        print(f"{side}: {len(Pw)} vertici della mano")
        # pesi nuovi per vertice saldato: colonne = [resto, falange1, falange2, falange3], e a quale pezzo appartiene
        wnew = np.zeros((len(Pw), 4)); wnew[:, 0] = 1.0; piece_first = np.full(len(Pw), -1)
        for name, idx, s, Ln, joints, tangs, palm, jfr in pieces(Pw, edges, W, F, body):
            band = .09 * Ln; a = [smooth(jf * Ln - (band if k else .5 * band), jf * Ln + band, s) for k, jf in enumerate(jfr)]
            wnew[idx, 0] = 1 - a[0]; wnew[idx, 1] = a[0] - a[1]; wnew[idx, 2] = a[1] - a[2]; wnew[idx, 3] = a[2]
            first = len(names)
            piece_first[idx] = first
            parent = [i for i, n in enumerate(g.nodes) if n.name == side + "Hand"][0]; Bp = Bh
            for k in range(3):
                y = tangs[k]; x = np.cross(y, palm); x /= np.linalg.norm(x); z = np.cross(x, y)
                B = np.eye(4); B[:3, 0] = x * scale; B[:3, 1] = y * scale; B[:3, 2] = z * scale; B[:3, 3] = joints[k]
                loc = np.linalg.inv(Bp) @ B; R = loc[:3, :3].copy()
                for c in range(3): R[:, c] /= np.linalg.norm(R[:, c])
                node = pygltflib.Node(name=f"{side}{name}_{k + 1}", translation=loc[:3, 3].tolist(), rotation=mat_quat(R), scale=[1.0, 1.0, 1.0])
                g.nodes.append(node); ni = len(g.nodes) - 1
                g.nodes[parent].children = (g.nodes[parent].children or []) + [ni]
                skin.joints.append(ni); names.append(node.name); new_ibm.append(np.linalg.inv(B)); parent = ni; Bp = B
        # scrive i pesi sui vertici veri (i doppioni delle cuciture ricevono gli stessi)
        for J, Wt, wa, idx, b in parts:
            mx = 255.0 if wa.componentType == 5121 else (65535.0 if wa.componentType == 5123 else 1.0)
            for li, vi in enumerate(idx):
                wv = inv[b + li]; pf = piece_first[wv]
                if pf < 0: continue
                old = {}
                for c in range(4):
                    w0 = float(Wt[vi, c]) / mx
                    if w0 > 0: old[int(J[vi, c])] = old.get(int(J[vi, c]), 0.0) + w0
                tot = sum(old.values()) or 1.0
                mix = {j: w0 / tot * wnew[wv, 0] for j, w0 in old.items()}
                for k in range(3):
                    if wnew[wv, k + 1] > 1e-4: mix[pf + k] = wnew[wv, k + 1]
                top = sorted(mix.items(), key=lambda kv: -kv[1])[:4]; tot = sum(w for _, w in top)
                for c in range(4):
                    if c < len(top): J[vi, c] = top[c][0]; Wt[vi, c] = top[c][1] / tot * mx if mx > 1 else top[c][1] / tot
                    else: J[vi, c] = 0; Wt[vi, c] = 0
                if mx > 1:   # i pesi interi devono sommare esattamente al massimo
                    Wt[vi, 0] += int(mx) - int(Wt[vi].astype(np.int64).sum())
    # matrici di legame: quelle vecchie più le nuove, in un blocco nuovo in fondo al file
    allm = np.array([m.T.reshape(16) for m in ibms + new_ibm]).astype(np.float32)
    while len(blob) % 4: blob.append(0)
    off = len(blob); blob.extend(allm.tobytes())
    g.bufferViews.append(pygltflib.BufferView(buffer=0, byteOffset=off, byteLength=allm.nbytes))
    g.accessors.append(pygltflib.Accessor(bufferView=len(g.bufferViews) - 1, componentType=5126, count=len(allm), type="MAT4"))
    skin.inverseBindMatrices = len(g.accessors) - 1
    g.buffers[0].byteLength = len(blob)
    g.set_binary_blob(bytes(blob)); g.save(o.out)
    print("ossa:", len(skin.joints))


main()
