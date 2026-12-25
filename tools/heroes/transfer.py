"""Monta un personaggio nuovo (rig Meshy, con o senza ossa delle dita) al posto di quello che c'è nel gioco.

Dal modello attuale del gioco prende le mosse e il punto in cui l'arma sta in mano; dal rig nuovo corpo, pesi e
scheletro; da un terzo file, se c'è, l'arma nuova.
 - Mosse: i due scheletri hanno le stesse ossa ma proporzioni e posa di riposo diverse. Ogni osso riceve la stessa
   rotazione nello spazio che aveva nel modello vecchio, corretta della differenza di direzione a riposo: gli arti
   puntano dove puntavano. Il bacino si sposta in proporzione alla statura. Le ossa delle dita non hanno tracce.
 - Arma: resta orientata nello spazio come quella vecchia in ogni mossa; la nuova viene sovrapposta alla vecchia
   (asta sull'asta, testa sulla testa, stessa lunghezza) nel riferimento del nodo "Arma".
 - Texture ricodificate in JPEG, dati inutilizzati tolti dal file.

uso: python3 tools/heroes/transfer.py --rig nuovo_rig.glb --old assets/models/<id>/<id>.glb [--weapon arma.glb]
        --out assets/models/<id>/<id>.glb [--name Nuchra] [--tex 2048] [--wtex 1024] [--wlen 1.0] [--grip dx,dy,dz]
"""
import argparse, io
import numpy as np
import pygltflib
from pygltflib import GLTF2
from PIL import Image

CT = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
NC = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


def read(g, blob, i):
    a = g.accessors[i]; bv = g.bufferViews[a.bufferView]; dt = np.dtype(CT[a.componentType]); n = NC[a.type]
    off = (bv.byteOffset or 0) + (a.byteOffset or 0); stride = bv.byteStride or dt.itemsize * n
    arr = np.ndarray((a.count, n), dtype=dt, buffer=blob, offset=off, strides=(stride, dt.itemsize)).copy()
    if a.normalized and dt != np.float32: return arr.astype(np.float64) / np.iinfo(dt).max
    return arr


class Out:
    """accoda dati nuovi al file: ogni blocco ha la sua vista e il suo accessor"""
    def __init__(self, g): self.g = g; self.blob = bytearray(g.binary_blob())
    def view(self, data, target=None):
        while len(self.blob) % 4: self.blob.append(0)
        off = len(self.blob); self.blob.extend(data)
        self.g.bufferViews.append(pygltflib.BufferView(buffer=0, byteOffset=off, byteLength=len(data), target=target))
        return len(self.g.bufferViews) - 1
    def acc(self, arr, typ, ct=5126, minmax=False, target=None, normalized=None):
        arr = np.ascontiguousarray(arr.astype(CT[ct])); bv = self.view(arr.tobytes(), target)
        a = pygltflib.Accessor(bufferView=bv, componentType=ct, count=len(arr), type=typ)
        if normalized: a.normalized = True
        if minmax:
            a.min = [float(x) for x in np.atleast_1d(arr.min(0))]; a.max = [float(x) for x in np.atleast_1d(arr.max(0))]
        self.g.accessors.append(a); return len(self.g.accessors) - 1
    def done(self): self.g.buffers[0].byteLength = len(self.blob); self.g.set_binary_blob(bytes(self.blob))


def qmat(q):
    x, y, z, w = q
    return np.array([[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)], [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)], [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]])


def mquat(R):
    t = np.trace(R)
    if t > 0:
        s = np.sqrt(t + 1) * 2; q = [(R[2, 1] - R[1, 2]) / s, (R[0, 2] - R[2, 0]) / s, (R[1, 0] - R[0, 1]) / s, .25 * s]
    elif R[0, 0] > R[1, 1] and R[0, 0] > R[2, 2]:
        s = np.sqrt(1 + R[0, 0] - R[1, 1] - R[2, 2]) * 2; q = [.25 * s, (R[0, 1] + R[1, 0]) / s, (R[0, 2] + R[2, 0]) / s, (R[2, 1] - R[1, 2]) / s]
    elif R[1, 1] > R[2, 2]:
        s = np.sqrt(1 + R[1, 1] - R[0, 0] - R[2, 2]) * 2; q = [(R[0, 1] + R[1, 0]) / s, .25 * s, (R[1, 2] + R[2, 1]) / s, (R[0, 2] - R[2, 0]) / s]
    else:
        s = np.sqrt(1 + R[2, 2] - R[0, 0] - R[1, 1]) * 2; q = [(R[0, 2] + R[2, 0]) / s, (R[1, 2] + R[2, 1]) / s, .25 * s, (R[1, 0] - R[0, 1]) / s]
    q = np.array(q); return q / np.linalg.norm(q)


def align(a, b):
    """rotazione minima che porta la direzione a su b"""
    a = a / np.linalg.norm(a); b = b / np.linalg.norm(b); v = np.cross(a, b); c = float(a @ b); s = np.linalg.norm(v)
    if s < 1e-9: return np.eye(3)
    k = v / s; K = np.array([[0, -k[2], k[1]], [k[2], 0, -k[0]], [-k[1], k[0], 0]])
    return np.eye(3) + s * K + (1 - c) * (K @ K)


class Rig:
    def __init__(self, g):
        self.g = g; self.idx = {g.nodes[j].name: j for j in g.skins[0].joints}; self.par = {}
        for i, n in enumerate(g.nodes):
            for c in (n.children or []): self.par[c] = i
        self.order = []   # genitori prima dei figli
        def walk(i):
            if i in self.idx.values(): self.order.append(i)
            for c in (g.nodes[i].children or []): walk(c)
        walk(self.idx["Hips"])
        self.rest_q = {i: np.array(g.nodes[i].rotation or [0, 0, 0, 1], float) for i in self.order}
        self.rest_t = {i: np.array(g.nodes[i].translation or [0, 0, 0], float) for i in self.order}
        self.R, self.T = self.fk(self.rest_q, self.rest_t[self.idx["Hips"]])
    def fk(self, q, hips_t):
        R = {}; T = {}; h = self.idx["Hips"]
        for i in self.order:
            if i == h: R[i] = qmat(q[i]); T[i] = np.array(hips_t, float)
            else:
                p = self.par[i]; R[i] = R[p] @ qmat(q[i]); T[i] = T[p] + R[p] @ self.rest_t[i]
        return R, T
    def direction(self, name):
        """dove punta l'osso a riposo: verso il figlio che continua la catena"""
        i = self.idx[name]; kids = [c for c in (self.g.nodes[i].children or []) if c in self.rest_q and "Finger" not in self.g.nodes[c].name and "Thumb" not in self.g.nodes[c].name]
        pick = None
        for want in ("Spine02", "Spine01", "Spine", "neck", "Head", "head_end"):
            for c in kids:
                if self.g.nodes[c].name == want: pick = c
            if pick is not None: break
        if pick is None and len(kids) == 1: pick = kids[0]
        if pick is None: return None
        d = self.T[pick] - self.T[i]; return d / np.linalg.norm(d) if np.linalg.norm(d) > 1e-9 else None


def sample(g, blob, anim, rig, times):
    """rotazioni locali (e posizione del bacino) della clip ai tempi dati"""
    q = {i: np.repeat(rig.rest_q[i][None], len(times), 0) for i in rig.order}; hips = np.repeat(rig.rest_t[rig.idx["Hips"]][None], len(times), 0)
    for ch in anim.channels:
        n = ch.target.node
        if n not in q: continue
        s = anim.samplers[ch.sampler]; tin = read(g, blob, s.input)[:, 0].astype(float); val = read(g, blob, s.output).astype(float)
        if ch.target.path == "rotation":
            k = np.clip(np.searchsorted(tin, times, side="right") - 1, 0, len(tin) - 1); k2 = np.minimum(k + 1, len(tin) - 1)
            f = np.where(tin[k2] > tin[k], (times - tin[k]) / np.maximum(tin[k2] - tin[k], 1e-9), 0.0)[:, None]
            a = val[k]; b = val[k2]; b = np.where((a * b).sum(1, keepdims=True) < 0, -b, b); out = a * (1 - f) + b * f
            q[n] = out / np.linalg.norm(out, axis=1, keepdims=True)
        elif ch.target.path == "translation" and n == rig.idx["Hips"]:
            hips = np.stack([np.interp(times, tin, val[:, c]) for c in range(3)], 1)
    return q, hips


def frame(P):
    """assi di un'arma dalla sua forma: u lungo l'asta (verso la testa), v nel piano della lama, w lo spessore"""
    c = P.mean(0); w, v = np.linalg.eigh(np.cov((P - c).T)); u = v[:, 2]; t = (P - c) @ u
    lo, hi = t.min(), t.max()
    def spread(m): return np.linalg.norm((P[m] - c) - np.outer(t[m], u), axis=1).max() if m.any() else 0
    if spread(t < lo + .25 * (hi - lo)) > spread(t > hi - .25 * (hi - lo)): u = -u; t = -t; lo, hi = -hi, -lo
    shaft = t < lo + .45 * (hi - lo); axis_pt = (P[shaft] - np.outer(t[shaft], u)).mean(0)   # un punto dell'asse dell'asta
    head = t > hi - .3 * (hi - lo); h = P[head] - axis_pt; h -= np.outer(h @ u, u)
    w2, v2 = np.linalg.eigh(h.T @ h); vv = v2[:, 2]; ww = np.cross(u, vv)
    return u, vv, ww, axis_pt, lo, hi


def grip_local(rig, g, side, gpalm, gfwd):
    """centro del pugno chiuso nelle coordinate dell'osso della mano (a riposo); senza dita, un punto poco oltre il polso"""
    hand = rig.idx[side + "Hand"]; Rh = rig.R[hand]; Th = rig.T[hand]
    j1 = [i for n_, i in rig.idx.items() if n_.startswith(side + "Finger") and n_.endswith("_1")]
    if j1:
        j3 = [rig.idx[g.nodes[i].name[:-1] + "3"] for i in j1]
        lf = float(np.mean([np.linalg.norm(rig.T[b_] - rig.T[a_]) for a_, b_ in zip(j1, j3)])) / .68
        palm = np.mean([rig.R[i][:, 2] for i in j1], axis=0); palm /= np.linalg.norm(palm)
        fdir = np.mean([rig.R[i][:, 1] for i in j1], axis=0); fdir /= np.linalg.norm(fdir)
        w = np.mean([rig.T[i] for i in j1], axis=0) + palm * gpalm * lf + fdir * gfwd * lf
    else:
        d = Th - rig.T[rig.idx[side + "ForeArm"]]; w = Th + d / np.linalg.norm(d) * .3 * np.linalg.norm(d)
    return Rh.T @ (w - Th)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rig", required=True); ap.add_argument("--old", required=True); ap.add_argument("--weapon"); ap.add_argument("--out", required=True)
    ap.add_argument("--name", default=""); ap.add_argument("--tex", type=int, default=2048); ap.add_argument("--wtex", type=int, default=1024)
    ap.add_argument("--wlen", type=float, default=1.0); ap.add_argument("--grip", default="0,0,0"); ap.add_argument("--quality", type=int, default=88)
    ap.add_argument("--gpalm", type=float, default=.2); ap.add_argument("--gfwd", type=float, default=.05); ap.add_argument("--nogrip", action="store_true"); ap.add_argument("--wnode", default="Arma"); ap.add_argument("--nosnap", action="store_true")
    o = ap.parse_args()
    g = GLTF2().load(o.rig); old = GLTF2().load(o.old); oblob = old.binary_blob()
    new = Rig(g); ol = Rig(old); out = Out(g)
    # correzione di direzione a riposo, osso per osso (mani e punte dei piedi seguono l'osso prima)
    A = {}
    for name, i in new.idx.items():
        if name not in ol.idx: continue
        dn = new.direction(name); do = ol.direction(name)
        A[name] = align(dn, do) if dn is not None and do is not None else None
    for name in list(A):
        if A[name] is None:
            p = g.nodes[new.par[new.idx[name]]].name; A[name] = A.get(p) if A.get(p) is not None else np.eye(3)
    hips_n = new.idx["Hips"]; hips_o = ol.idx["Hips"]; ratio = new.rest_t[hips_n][1] / ol.rest_t[hips_o][1]
    # arma a due mani: nelle mosse in cui la sinistra del modello vecchio stava sull'asta, la sinistra di quello nuovo
    # viene riportata sull'asta (alla stessa distanza dalla destra), perché braccia e mani hanno proporzioni diverse
    two = None
    arma = next((i for i, n in enumerate(old.nodes) if n.name in ("Arma", "ArmaAzione") and n.mesh is not None and i in ol.par and old.nodes[ol.par[i]].name == "RightHand"), None)
    if arma is not None and not o.nosnap:
        on = old.nodes[arma]; Po = np.concatenate([read(old, oblob, pr.attributes.POSITION).astype(float) for pr in old.meshes[on.mesh].primitives])
        uo, vo, wo, ao, lo_o, hi_o = frame(Po); sc = float((on.scale or [1, 1, 1])[0])
        two = dict(Wo=qmat(on.rotation or [0, 0, 0, 1]), to=np.array(on.translation or [0, 0, 0], float), u=uo, a=ao * sc,
                   gl_o=grip_local(ol, old, "Left", o.gpalm, o.gfwd), gr_o=grip_local(ol, old, "Right", o.gpalm, o.gfwd),
                   gl_n=grip_local(new, g, "Left", o.gpalm, o.gfwd), gr_n=grip_local(new, g, "Right", o.gpalm, o.gfwd))
        LA, LF, LH, RH = (new.idx[k] for k in ("LeftArm", "LeftForeArm", "LeftHand", "RightHand"))
        l1 = np.linalg.norm(new.rest_t[LF]); l2 = np.linalg.norm(new.rest_t[LH]); snapped = 0
    g.animations = []
    for an in old.animations:
        tmax = max(float(old.accessors[s.input].max[0]) for s in an.samplers); tmin = min(float(old.accessors[s.input].min[0]) for s in an.samplers)
        times = np.arange(tmin, tmax + 1e-6, 1 / 24.0)
        if times[-1] < tmax - 1e-4: times = np.append(times, tmax)
        q, hips = sample(old, oblob, an, ol, times)
        chans = []; samps = []; tacc = out.acc(times[:, None], "SCALAR", minmax=True)
        rot = {name: np.zeros((len(times), 4)) for name in A}
        for f in range(len(times)):
            Ro, To = ol.fk({i: q[i][f] for i in ol.order}, hips[f]); Rn = {}; Tn = {}
            for i in new.order:
                name = g.nodes[i].name
                if name in A: Rn[i] = Ro[ol.idx[name]] @ ol.R[ol.idx[name]].T @ A[name] @ new.R[i]
                else: Rn[i] = Rn[new.par[i]] @ qmat(new.rest_q[i])
                Tn[i] = hips[f] * ratio if i == hips_n else Tn[new.par[i]] + Rn[new.par[i]] @ new.rest_t[i]
            if two is not None:
                orh = ol.idx["RightHand"]; olh = ol.idx["LeftHand"]
                uw = Ro[orh] @ two["Wo"] @ two["u"]; aw = To[orh] + Ro[orh] @ (two["to"] + two["Wo"] @ two["a"])
                go = To[olh] + Ro[olh] @ two["gl_o"]; d = go - aw; off = d - uw * (d @ uw)
                if np.linalg.norm(off) < .16 * np.linalg.norm(ol.T[ol.idx["Head"]] - ol.T[ol.idx["Hips"]]) * 1.6:
                    sep = d @ uw - ((To[orh] + Ro[orh] @ two["gr_o"]) - aw) @ uw
                    grn = Tn[RH] + Rn[RH] @ two["gr_n"]          # l'asta nuova passa per il pugno destro, nella stessa direzione
                    H = grn + uw * sep - Rn[LH] @ two["gl_n"]; S = Tn[LA]; E0 = Tn[LF]; H0 = Tn[LH]
                    v = H - S; dist = min(np.linalg.norm(v), (l1 + l2) * .999); vd = v / max(np.linalg.norm(v), 1e-9); H = S + vd * dist
                    pole = (E0 - S) - vd * ((E0 - S) @ vd)
                    if np.linalg.norm(pole) < 1e-6: pole = np.cross(vd, [0, 0, 1.0])
                    pole /= np.linalg.norm(pole); a_ = (l1 * l1 - l2 * l2 + dist * dist) / (2 * dist); h_ = np.sqrt(max(l1 * l1 - a_ * a_, 0.0))
                    E = S + vd * a_ + pole * h_
                    Rn[LA] = align(E0 - S, E - S) @ Rn[LA]; Rn[LF] = align(H0 - E0, H - E) @ Rn[LF]; snapped += 1
                    # le dita della sinistra restano attaccate alla mano, che non cambia orientamento
            for i in new.order:
                name = g.nodes[i].name
                loc = Rn[i] if i == hips_n else Rn[new.par[i]].T @ Rn[i]
                if name in A:
                    qq = mquat(loc)
                    if f and (qq * rot[name][f - 1]).sum() < 0: qq = -qq
                    rot[name][f] = qq
        for name, arr in rot.items():
            samps.append(pygltflib.AnimationSampler(input=tacc, output=out.acc(arr, "VEC4"), interpolation="LINEAR"))
            chans.append(pygltflib.AnimationChannel(sampler=len(samps) - 1, target=pygltflib.AnimationChannelTarget(node=new.idx[name], path="rotation")))
        samps.append(pygltflib.AnimationSampler(input=tacc, output=out.acc(hips * ratio, "VEC3"), interpolation="LINEAR"))
        chans.append(pygltflib.AnimationChannel(sampler=len(samps) - 1, target=pygltflib.AnimationChannelTarget(node=hips_n, path="translation")))
        g.animations.append(pygltflib.Animation(name=an.name, channels=chans, samplers=samps))
    print("mosse trasferite:", len(g.animations), "· statura", f"{ratio:.2f}", "di quella vecchia" + (f" · sinistra riportata sull'asta in {snapped} fotogrammi" if two is not None else ""))
    # nomi come nel gioco
    if o.name:
        for i, n in enumerate(g.nodes):
            if n.skin is not None: n.name = o.name
            if i in g.scenes[0].nodes: n.name = o.name + "_Rig"
    # armi, scudi, archi: tutto quello che nel modello vecchio è appeso a un osso passa a quello nuovo
    matmap = {}
    def tex_from(src, sblob, ti):
        if ti is None: return None
        im = src.images[src.textures[ti.index].source]; bv = src.bufferViews[im.bufferView]; raw = sblob[bv.byteOffset or 0:(bv.byteOffset or 0) + bv.byteLength]
        g.images.append(pygltflib.Image(bufferView=out.view(raw), mimeType=im.mimeType, extras={"max": o.wtex}))
        if not g.samplers: g.samplers.append(pygltflib.Sampler())
        g.textures.append(pygltflib.Texture(source=len(g.images) - 1, sampler=0)); return len(g.textures) - 1
    def mat_from(src, sblob, mi, key):
        if mi is None: return None
        if (key, mi) in matmap: return matmap[(key, mi)]
        wm = src.materials[mi]; pb = wm.pbrMetallicRoughness or pygltflib.PbrMetallicRoughness()
        mat = pygltflib.Material(name=wm.name or "Arma", doubleSided=True, alphaMode=wm.alphaMode, alphaCutoff=wm.alphaCutoff, pbrMetallicRoughness=pygltflib.PbrMetallicRoughness(baseColorFactor=pb.baseColorFactor, metallicFactor=pb.metallicFactor, roughnessFactor=pb.roughnessFactor))
        t = tex_from(src, sblob, pb.baseColorTexture)
        if t is not None: mat.pbrMetallicRoughness.baseColorTexture = pygltflib.TextureInfo(index=t)
        t = tex_from(src, sblob, pb.metallicRoughnessTexture)
        if t is not None: mat.pbrMetallicRoughness.metallicRoughnessTexture = pygltflib.TextureInfo(index=t)
        t = tex_from(src, sblob, wm.normalTexture)
        if t is not None: mat.normalTexture = pygltflib.NormalMaterialTexture(index=t)
        g.materials.append(mat); matmap[(key, mi)] = len(g.materials) - 1; return matmap[(key, mi)]
    def prim_from(src, sblob, pr, key, P=None, N=None):
        at = pygltflib.Attributes(POSITION=out.acc(P if P is not None else read(src, sblob, pr.attributes.POSITION), "VEC3", minmax=True, target=34962))
        if pr.attributes.NORMAL is not None: at.NORMAL = out.acc(N if N is not None else read(src, sblob, pr.attributes.NORMAL), "VEC3", target=34962)
        if pr.attributes.TEXCOORD_0 is not None: at.TEXCOORD_0 = out.acc(read(src, sblob, pr.attributes.TEXCOORD_0).astype(float), "VEC2", target=34962)
        return pygltflib.Primitive(attributes=at, indices=out.acc(read(src, sblob, pr.indices).astype(np.uint32), "SCALAR", ct=5125, target=34963), material=mat_from(src, sblob, pr.material, key), mode=pr.mode)
    for ni, on in enumerate(old.nodes):
        if on.mesh is None or on.skin is not None or ni not in ol.par or old.nodes[ol.par[ni]].name not in new.idx: continue
        hand = old.nodes[ol.par[ni]].name
        Ro = ol.R[ol.idx[hand]]; Rn = new.R[new.idx[hand]]; C = Rn.T @ A[hand].T @ Ro
        Wn = C @ qmat(on.rotation or [0, 0, 0, 1]); tn = C @ np.array(on.translation or [0, 0, 0], float)
        prims = old.meshes[on.mesh].primitives
        Po = np.concatenate([read(old, oblob, pr.attributes.POSITION).astype(float) for pr in prims])
        uo, vo, wo, ao, lo_o, hi_o = frame(Po)
        # con le ossa delle dita si sa dov'è il pugno: l'asta (o l'elsa, o l'arco) viene spostata di lato finché passa
        # nell'incavo delle dita chiuse; resta orientata com'era e impugnata alla stessa altezza
        j1 = [i for n_, i in new.idx.items() if n_.startswith(hand[:-4] + "Finger") and n_.endswith("_1")] if hand.endswith("Hand") else []
        if j1 and not o.nogrip and on.name in ("Arma", "ArmaAzione", "Spada", "SpadaSinistra", "Arco"):
            j3 = [new.idx[g.nodes[i].name[:-1] + "3"] for i in j1]
            lf = float(np.mean([np.linalg.norm(new.T[b_] - new.T[a_]) for a_, b_ in zip(j1, j3)])) / .68
            palm = np.mean([new.R[i][:, 2] for i in j1], axis=0); palm /= np.linalg.norm(palm)
            fdir = np.mean([new.R[i][:, 1] for i in j1], axis=0); fdir /= np.linalg.norm(fdir)
            grip = np.mean([new.T[i] for i in j1], axis=0) + palm * o.gpalm * lf + fdir * o.gfwd * lf
            sc = float((on.scale or [1, 1, 1])[0]); a_w = new.T[new.idx[hand]] + Rn @ (tn + Wn @ (ao * sc)); u_w = Rn @ Wn @ uo
            d = grip - a_w; d -= u_w * (d @ u_w); tn = tn + Rn.T @ d
            print(f"   {on.name}: spostata di {np.linalg.norm(d):.1f} cm nel pugno ({hand})")
        if on.name == "Arma": tn = tn + np.array([float(x) for x in o.grip.split(",")])
        if o.weapon and on.name == o.wnode:
            wg = GLTF2().load(o.weapon); wb = wg.binary_blob(); wpr = wg.meshes[0].primitives[0]
            Pn = read(wg, wb, wpr.attributes.POSITION).astype(float); Nn = read(wg, wb, wpr.attributes.NORMAL).astype(float)
            un, vn, wn, an_, lo_n, hi_n = frame(Pn)
            M = np.stack([uo, vo, wo], 1) @ np.stack([un, vn, wn], 1).T; s = (hi_o - lo_o) / (hi_n - lo_n) * o.wlen
            co = Po.mean(0); cn = Pn.mean(0)
            butt_o = ao + uo * (lo_o + (co @ uo) - (ao @ uo)); butt_n = an_ + un * (lo_n + (cn @ un) - (an_ @ un))
            mesh = pygltflib.Mesh(name=on.name, primitives=[prim_from(wg, wb, wpr, "w", (Pn - butt_n) @ M.T * s + butt_o, Nn @ M.T)])
            print(f"   {on.name}: arma nuova, lunga {(hi_o - lo_o) * o.wlen:.2f} m")
        else:
            mesh = pygltflib.Mesh(name=on.name, primitives=[prim_from(old, oblob, pr, "o") for pr in prims])
        g.meshes.append(mesh)
        g.nodes.append(pygltflib.Node(name=on.name, mesh=len(g.meshes) - 1, translation=tn.tolist(), rotation=mquat(Wn).tolist(), scale=on.scale))
        hn = new.idx[hand]; g.nodes[hn].children = (g.nodes[hn].children or []) + [len(g.nodes) - 1]
        print("montato", on.name, "su", hand)
    out.done()
    # texture in JPEG alla misura chiesta
    blob = g.binary_blob(); out = Out(g)
    for im in g.images:
        bv = g.bufferViews[im.bufferView]; raw = blob[bv.byteOffset or 0:(bv.byteOffset or 0) + bv.byteLength]
        pic = Image.open(io.BytesIO(raw)); lim = (im.extras or {}).get("max", o.tex); im.extras = None
        if pic.mode in ("RGBA", "LA", "P"):
            pic = pic.convert("RGBA"); bg = Image.new("RGB", pic.size, (128, 128, 128)); bg.paste(pic, mask=pic.split()[3]); pic = bg
        pic = pic.convert("RGB")
        if max(pic.size) > lim: pic = pic.resize((lim * pic.width // max(pic.size), lim * pic.height // max(pic.size)), Image.LANCZOS)
        buf = io.BytesIO(); pic.save(buf, "JPEG", quality=o.quality); im.bufferView = out.view(buf.getvalue()); im.mimeType = "image/jpeg"
    out.done()
    compact(g); g.save(o.out)
    import os
    print("scritto", o.out, f"{os.path.getsize(o.out) / 1e6:.1f} MB")


def compact(g):
    """toglie accessor e viste che nessuno usa più e ricompatta i dati"""
    used = set()
    for m in g.meshes:
        for p in m.primitives:
            for k, v in vars(p.attributes).items():
                if isinstance(v, int): used.add(v)
            if p.indices is not None: used.add(p.indices)
    for s in g.skins:
        if s.inverseBindMatrices is not None: used.add(s.inverseBindMatrices)
    for a in g.animations:
        for s in a.samplers: used.add(s.input); used.add(s.output)
    amap = {o: n for n, o in enumerate(sorted(used))}
    g.accessors = [g.accessors[o] for o in sorted(used)]
    for m in g.meshes:
        for p in m.primitives:
            for k, v in list(vars(p.attributes).items()):
                if isinstance(v, int): setattr(p.attributes, k, amap[v])
            if p.indices is not None: p.indices = amap[p.indices]
    for s in g.skins:
        if s.inverseBindMatrices is not None: s.inverseBindMatrices = amap[s.inverseBindMatrices]
    for a in g.animations:
        for s in a.samplers: s.input = amap[s.input]; s.output = amap[s.output]
    vused = sorted(set([a.bufferView for a in g.accessors if a.bufferView is not None] + [im.bufferView for im in g.images if im.bufferView is not None]))
    blob = g.binary_blob(); nb = bytearray(); vmap = {}; views = []
    for o in vused:
        bv = g.bufferViews[o]
        while len(nb) % 4: nb.append(0)
        off = len(nb); nb.extend(blob[bv.byteOffset or 0:(bv.byteOffset or 0) + bv.byteLength]); bv.byteOffset = off; vmap[o] = len(views); views.append(bv)
    g.bufferViews = views
    for a in g.accessors:
        if a.bufferView is not None: a.bufferView = vmap[a.bufferView]
    for im in g.images:
        if im.bufferView is not None: im.bufferView = vmap[im.bufferView]
    g.buffers[0].byteLength = len(nb); g.set_binary_blob(bytes(nb))


main()
