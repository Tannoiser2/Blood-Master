class_name BloodAI
extends RefCounted

# L'IA legge solo ciò che è pubblico: posizioni, orientamenti, pedine rivelate, ferite, fatica e magia.
# Non guarda mai i piani segreti degli altri, il sacchetto altrui o il generatore di numeri casuali.
#
# Ogni scelta (pedina segreta, bersaglio, casella, fronte) passa dallo stesso conto, in "ferite":
#   quello che faccio subito (ferite attese, eliminazioni, sbilanciamenti, effetti delle magie)
# + quello che potrò fare da dove finisco (colpire al turno dopo, tirare, avere bersagli a portata)
# + la squadra (bersaglio comune, restare vicini, coprire maghi e arcieri, soccorrere chi è nei guai)
# - quello che rischio lì (chi può raggiungermi, con che attacco, da che lato, con la difesa della pedina)
# + fatica e magia spese o recuperate.
#
# Squadra: tutti calcolano lo stesso bersaglio comune (il nemico che la squadra abbatte prima),
# i nemici si dividono l'attenzione tra chi hanno a portata (chi va avanti da solo rischia per tutti),
# i combattenti si mettono tra i nemici e i propri maghi e arcieri, che restano a distanza.

const POSITIONAL=[0,1,3,5,3,1]
const FRONT=[5,0,1]
const MOVE_IDS=["advance","dodge","run","charge","float","load","concentrate","roll","rise"]
# pesi (ritoccabili dai test con BM_K="rischio=1.1,pot=.6")
static var K={"risk":.6,"pot":.62,"kill":7.0,"fat":1.5,"magic":.85,"adv":1.1,"coh":.45,"focus":.7,"unb":4.0,"guardw":.3,"avail":.72,"fall":6.0,"opp":2.0,"spread":.8,"cover":1.1,"react":1.8,"death":9.0,"lag":.6,"lead":.0,"idle":2.6,"gang":.9}
static var _k_loaded=false
static var _c={}            # appunti della singola decisione
static var _wcache={}
static var _dbg_scores={}
static var _as_melee=false  # valuta la posizione come se avesse già ripreso l'arma da mischia

static func _load_k() -> void:
	if _k_loaded:return
	_k_loaded=true
	for part in OS.get_environment("BM_K").split(",",false):
		var kv=part.split("=")
		if kv.size()==2 and K.has(kv[0]):K[kv[0]]=float(kv[1])

# ------------------------------------------------------------------ chi c'è in campo
static func _team(game: BloodRules,i: int) -> int:
	# chi è sotto controllo mentale agisce per la squadra del mago che lo controlla
	var p=game.state.fighters[i];var c=int(p.get("controller_by",-1))
	return int(game.state.fighters[c].team) if c>=0 and c<game.state.fighters.size() else int(p.team)
static func _enemies(game: BloodRules,i: int) -> Array:
	var team=_team(game,i);var out=[]
	for j in game.state.fighters.size():
		var b=game.state.fighters[j]
		if j!=i and game.living(b) and not b.get("pieces",false) and int(b.team)!=team and b.cell!="":out.append(j)
	return out
static func _allies(game: BloodRules,i: int) -> Array:
	var team=_team(game,i);var out=[]
	for j in game.state.fighters.size():
		var b=game.state.fighters[j]
		if j!=i and game.living(b) and not b.get("pieces",false) and int(b.team)==team and b.cell!="":out.append(j)
	return out
static func _begin(game: BloodRules,i: int) -> void:
	_load_k()
	_c={"i":i,"en":_enemies(game,i),"al":_allies(game,i)}
	_c["press"]=_pressure(game,i)
static var _mem={}
static func _pressure(game: BloodRules,i: int) -> float:
	# quanto spingere: 0 = prudenza normale. Cresce se da qualche turno nessuno si fa male (niente stalli:
	# qualcuno deve andare avanti) e se la mia squadra è più forte di quella avversaria (chi è in vantaggio incalza)
	if not game.state.get("war",true):return 0.0
	var key=str(game.state.get("seed",0));var turn=int(game.state.get("turn",0));var tot=0;var mine=0.0;var theirs=0.0
	var team=_team(game,i)
	for p in game.state.fighters:
		if not p.alive:continue
		tot+=int(p.hp)*7+int(p.fatigue)*0+(1 if p.down else 0)
		if p.get("frog",false) or p.get("pieces",false):continue
		if int(p.team)==team:mine+=float(p.hp)
		else:theirs+=float(p.hp)
	if not _mem.has(key) or int(_mem[key][1])>turn:_mem[key]=[tot,turn]
	if int(_mem[key][0])!=tot:_mem[key]=[tot,turn]
	var press=clampf(float(turn-int(_mem[key][1])-1)*.2,0.0,1.6)
	if theirs>0.0 and mine/theirs>1.15:press+=minf(.7,(mine/theirs-1.0)*.8)
	# contro maghi e arcieri il tempo lavora per loro: chi combatte a contatto deve chiudere la distanza
	if not _ranged(game,game.state.fighters[i]):
		for j in _c.en:
			if _ranged(game,game.state.fighters[j]):press+=.3;break
	return minf(press,2.2)
static func _health(p: Dictionary) -> float:
	return clampf(float(p.hp)/maxf(1.0,float(p.max_hp)),0,1)
static func _kind(game: BloodRules,p: Dictionary) -> String:
	return str(game.definition(p).get("kind",""))
static func _is_mage(game: BloodRules,p: Dictionary) -> bool:
	return bool(game.definition(p).get("mage",false))
static func _shooter(game: BloodRules,p: Dictionary) -> bool:
	# arciere con l'arco in mano (o da incoccare) e frecce nella faretra
	return game.definition(p).moves.has("shoot") and int(p.get("arrows",-1))!=0 and not "shoot" in p.lost and not "load" in p.lost
static func _ranged(game: BloodRules,p: Dictionary) -> bool:
	return _is_mage(game,p) or _shooter(game,p)
static func _trouble(game: BloodRules,i: int) -> float:
	# 0 = in forma, 1 = messo malissimo: poche ferite rimaste, tanta fatica, nemici addosso
	var p=game.state.fighters[i];var t=(1.0-_health(p))*.75+clampf((float(p.fatigue)+float(p.permanent))/12.0,0,1)*.35
	var adj=0
	for j in _enemies(game,i):
		if BloodRules.distance(p.cell,game.state.fighters[j].cell)==1:adj+=1
	if adj>=2:t+=.25
	if p.unbalanced or p.down:t+=.2
	return clampf(t,0,1)
static func _in_view(game: BloodRules,p: Dictionary,cell: String,facing: int,k: String) -> bool:
	if _kind(game,p)=="ziggy" or k==cell:return true
	var delta=BloodRules.coord(k)-BloodRules.coord(cell)
	var vec=Vector2(1.5*delta.x,sqrt(3.0)*(delta.y+delta.x*.5))
	return absf(Vector2.UP.rotated(facing*PI/3).angle_to(vec))<=PI/3+.001

# ------------------------------------------------------------------ tabella del combattimento
static func _tab(total: int) -> int:
	var w=clampi(total-10,0,10)
	if total>20:w=mini(16,10+int(ceil((total-20)/2.0)))
	return w
static func _arm(n: int,arm: Array) -> float:
	if n<=0:return 0.0
	if arm.is_empty():return float(n)
	var s=0.0
	for r in range(1,7):s+=float(maxi(0,n-r)) if r>=int(arm[0]) and r<=int(arm[1]) else float(n)
	return s/6.0
static func _wounds(base: int,arm: Array=[]) -> float:
	# ferite attese con "base + dado": il 6 aggiunge un altro dado (doppio sei: fuori combattimento), poi l'armatura
	var key=base*100+(int(arm[0])*10+int(arm[1]) if not arm.is_empty() else 0)
	if _wcache.has(key):return _wcache[key]
	var acc=0.0
	for d in range(1,6):acc+=_arm(_tab(base+d),arm)
	var six=0.0
	for e in range(1,7):six+=22.0 if e==6 else _arm(_tab(base+6+e),arm)
	acc=(acc+six/6.0)/6.0
	_wcache[key]=acc
	return acc
static func _dvp(b: Dictionary,mm: Dictionary,side: int,shield: bool,feint:=false) -> int:
	# difesa della pedina mm vista dal lato "side", più il modificatore di posizione (come nelle regole)
	var dv=int(mm.get("defense",0))
	if shield:dv=-15
	var blue: Array=mm.get("blue",[])
	if not blue.is_empty() and (not side in blue or feint):dv=int(mm.get("secondary",dv))
	return dv+(POSITIONAL[side] if not side in mm.get("red",[]) else 0)
static func _plausible(game: BloodRules,j: int) -> Array:
	# le pedine che j può giocare al prossimo turno (pubblico: scheda, mosse perse, magia, arco)
	var key="pl%d"%j
	if _c.has(key):return _c[key]
	var b=game.state.fighters[j];var d=game.definition(b);var out=[]
	for id in d.moves:
		if id in b.lost or id in ["unbalanced","down","pieces","again"]:continue
		if (id in ["rise","roll"])!=bool(b.down):continue
		var mm=d.moves[id]
		if mm.get("spell",false) and int(b.magic)<int(mm.get("cost",0)):continue
		if b.get("bow",false) and ((mm.get("attack")!=null and id!="shoot") or not mm.get("blue",[]).is_empty()):continue
		if id=="shoot" and not b.get("loaded",false):continue
		out.append(mm)
	_c[key]=out
	return out
static func _avg_dvp(game: BloodRules,j: int,side: int,feint: bool) -> float:
	var key="ad%d_%d_%d"%[j,side,int(feint)]
	if _c.has(key):return _c[key]
	var b=game.state.fighters[j];var s=0.0;var n=0
	for mm in _plausible(game,j):s+=float(_dvp(b,mm,side,false,feint));n+=1
	var out=s/float(n) if n>0 else float(_dvp(b,game.move(b),side,bool(b.get("shield",false)),feint))
	_c[key]=out
	return out
static var _last_base=0
static func _hit(game: BloodRules,i: int,j: int,m: Dictionary,from: String,guess: bool,bonus: int=0,power: int=-1) -> float:
	# ferite attese di i su j colpendo dalla cella "from". guess: la pedina di j è ancora segreta
	# (metà delle volte vale quella che ha davanti, metà una di quelle che può scegliere). power>=0: colpo magico
	var a=game.state.fighters[i];var b=game.state.fighters[j]
	var side=posmod(BloodRules.direction(b.cell,from)-int(b.facing),6)
	var atk=0
	if power>=0:atk=power
	else:
		var base=int(m.attack) if m.get("attack")!=null else 0
		atk=(base*2 if a.get("meditated",false) else base)+bonus
		if m.get("id","")=="shoot":atk=15-BloodRules.distance(from,b.cell)
		atk-=int(a.fatigue)+int(a.permanent)
	var feint=bool(m.get("feint",false))
	var extra=int(b.fatigue)+int(b.permanent)
	var cur=_dvp(b,game.move(b),side,bool(b.get("shield",false)),feint)+int(b.get("sprint_mod",0))
	var arm: Array=[] if power>=0 else game.definition(b).get("armor",[])
	_last_base=atk+cur+extra
	if not guess or b.done:return _wounds(atk+cur+extra,arm)
	var avg=roundi(_avg_dvp(game,j,side,feint))
	_last_base=atk+roundi((float(cur)+float(avg))/2.0)+extra
	return .5*_wounds(atk+cur+extra,arm)+.5*_wounds(atk+avg+extra,arm)
static func _power(game: BloodRules,j: int) -> float:
	# quanto è pericoloso j: il suo colpo migliore, o la magia che ha
	var st=_std(game,j)
	if st.mage:return 6.0+minf(8.0,float(game.state.fighters[j].magic))
	return float(st.atk)
static func _tv(game: BloodRules,i: int,j: int) -> float:
	# quanto pesa ogni ferita inflitta a j: di più su chi è malridotto, sul bersaglio comune, su maghi e arcieri,
	# e su chi sta addosso a un compagno in difficoltà
	var key="tv%d"%j
	if _c.has(key):return _c[key]
	var b=game.state.fighters[j];var v=1.0+(1.0-_health(b))*.5
	if j==_focus(game,i):v+=float(K.focus)
	if _ranged(game,b):v+=.2
	for k in _c.al:   # chi è già alle prese con un compagno si colpisce più volentieri: due contro uno
		if BloodRules.distance(game.state.fighters[k].cell,b.cell)==1:v+=.3;break
	for k in _c.al:
		var al=game.state.fighters[k]
		if BloodRules.distance(al.cell,b.cell)==1:v+=_trouble(game,k)*.3+(.25 if _ranged(game,al) else 0.0)
	_c[key]=v
	return v
static func _dmg_value(game: BloodRules,i: int,j: int,w: float) -> float:
	var b=game.state.fighters[j]
	if _kind(game,b)=="skeleton":return 0.0   # le ferite non lo toccano: va sbilanciato
	var hp=float(b.hp);var v=minf(w,hp+2.0)*_tv(game,i,j)
	var kill=float(K.kill)+_power(game,j)*.3
	if w>=hp:v+=kill
	elif w>=hp*.55:v+=kill*(w-hp*.55)/(hp*.45)*.6
	return v
static func _unb_value(game: BloodRules,i: int,j: int,m: Dictionary,charge_imb: int=0) -> float:
	# sbilanciare: la "S" della tabella (21 o più) o il tiro di sbilanciamento della pedina. Chi viene
	# sbilanciato perde l'azione se non ha ancora agito, resta scoperto e può finire a terra
	var b=game.state.fighters[j];var kind=_kind(game,b)
	if kind=="ziggy":return 0.0
	var base=_last_base
	var p_pos=clampf(float(base-4)/6.0,0,1);var p_s=clampf(float(base-14)/6.0,0,1)
	var p_imb=0.0
	if m.get("imbalance")!=null:
		p_imb=p_pos*clampf(float(1+int(game.definition(game.state.fighters[i]).get("size",4))+int(m.imbalance)+charge_imb-int(game.definition(b).get("size",4)))/6.0,0,1)
	var p=1.0-(1.0-p_s)*(1.0-p_imb)
	if kind=="skeleton":return p*8.0
	if kind=="golem":return 0.0 if game.hr("golem") else p*18.0
	var v=float(K.unb)*(.7 if b.done else 1.0)+(2.0 if b.unbalanced else 0.0)
	if b.down:v=1.0
	return p*v*_tv(game,i,j)
static func _life_value(game: BloodRules,i: int,w: float) -> float:
	# quanto mi costano w ferite attese: di più se sono già malridotto o se bastano a mettermi fuori
	var p=game.state.fighters[i];var hp=float(p.hp)
	var v=w*(1.0+(1.0-_health(p))*.8)
	if w>hp*.45:v+=float(K.death)*clampf((w-hp*.45)/(hp*.55),0,1)
	return v

# ------------------------------------------------------------------ profilo di attacco di ciascuno
static func _std(game: BloodRules,j: int) -> Dictionary:
	# come colpisce di solito j: media dei due attacchi migliori, armi lunghe, arco, corsa, magia
	var key="st%d"%j
	if _c.has(key):return _c[key]
	var b=game.state.fighters[j];var d=game.definition(b);var vals=[];var toks=[]
	var bow=bool(b.get("bow",false)) and _shooter(game,b)
	var prev=game.move(b);var tired=bool(b.unbalanced) or (prev.get("attack")!=null and int(prev.get("fatigue",0))>0)
	for id in d.moves:
		var mm=d.moves[id]
		if id in b.lost or mm.get("attack")==null or mm.get("spell",false) or id in ["charge","shoot","guard"]:continue
		if int(mm.get("fatigue",0))>0 and tired:continue
		vals.append(int(mm.attack));toks.append(mm)
	if vals.is_empty() and d.moves.has("guard") and not "guard" in b.lost:vals.append(int(d.moves.guard.attack));toks.append(d.moves.guard)
	var order=range(vals.size());order.sort_custom(func(x,y):return vals[x]>vals[y])
	var top=[];var s=0.0
	for n in mini(2,order.size()):top.append(toks[order[n]]);s+=float(vals[order[n]])
	var atk=(s/float(top.size()) if not top.is_empty() else 0.0)-float(b.fatigue)-float(b.permanent)
	var reach=game.hr("reach") and (str(b.character) in BloodRules.SPEARS or bool(d.get("reach",false))) and (d.moves.has("thrust") or d.moves.has("charge"))
	var out={"atk":atk,"top":top,"reach":reach,"bow":bow,"loaded":bool(b.get("loaded",false)),"sprint":int(d.get("sprint",1)),"mage":bool(d.get("mage",false)),"charge":d.moves.has("charge") and not "charge" in b.lost}
	_c[key]=out
	return out
static func _std_w(game: BloodRules,a: int,j: int,from: String="") -> float:
	# ferite attese del colpo abituale di a su j (dalla cella from, o da dove si trova)
	var A=game.state.fighters[a];var st=_std(game,a)
	var cell=from if from!="" else str(A.cell)
	var key="sw%d_%d_%s_%d"%[a,j,cell,int(_as_melee)]
	if _c.has(key):return _c[key]
	var out=0.0
	if st.mage:out=_hit(game,a,j,{},cell,true,0,13)*clampf(float(A.magic)/5.0,.25,1.0)
	elif st.bow and not _as_melee:out=_hit(game,a,j,{"id":"shoot","attack":15},cell,true)*.6   # un tiro ogni due turni
	elif not st.top.is_empty():
		for mm in st.top:out+=_hit(game,a,j,mm,cell,true)
		out/=float(st.top.size())
	_c[key]=out
	return out
static func _focus(game: BloodRules,i: int) -> int:
	# il bersaglio comune: il nemico a cui la squadra toglie più vita per turno (chi è vicino pesa di più),
	# con una preferenza per maghi, arcieri, chi è a terra e chi minaccia i nostri tiratori. Tutti i compagni
	# fanno lo stesso conto sugli stessi dati e arrivano allo stesso nome
	if _c.has("focus"):return _c.focus
	_c["focus"]=-1
	var best=-INF;var out=-1;var mates=[i]+_c.al
	for j in _c.en:
		var b=game.state.fighters[j];var s=0.0
		for a in mates:
			var A=game.state.fighters[a]
			if A.down:continue
			var d=game.walk_distance(A.cell,b.cell)
			var r=1.0 if d<=1 else (.6 if d==2 else (.35 if d==3 else (.2 if d==4 else .08)))
			if _ranged(game,A) and d<=6:r=maxf(r,.6)
			s+=r*_std_w(game,a,j)
		s/=maxf(1.0,float(b.hp))
		if _kind(game,b)=="skeleton":s=.15
		if _ranged(game,b):s+=.12
		if b.unbalanced or b.down:s+=.12
		for a in _c.al:
			var A=game.state.fighters[a]
			if BloodRules.distance(A.cell,b.cell)<=2 and _ranged(game,A):s+=.1
		if s>best:best=s;out=j
	_c["focus"]=out
	return out

# ------------------------------------------------------------------ rischio in una cella
static func _spell_threat(game: BloodRules,j: int,k: String,i: int,dv: int) -> float:
	# la magia peggiore che il mago j può tirarmi addosso se sto in k (in ferite equivalenti)
	var e=game.state.fighters[j];var me=game.state.fighters[i];var d0=BloodRules.distance(e.cell,k);var best=0.0
	var d=maxi(1,d0-1)   # il mago può fare un passo prima di lanciare: conta un esagono in più di portata (ma vale meno)
	var size=float(game.definition(me).get("size",4));var extra=int(me.fatigue)+int(me.permanent)
	for id in game.definition(e).moves:
		var mm=game.definition(e).moves[id]
		if not mm.get("spell",false) or id in e.lost or int(e.magic)<int(mm.get("cost",0)):continue
		var w=0.0
		match str(mm.get("id",id)):
			"firestaff":w=_wounds(13+dv+extra)+2.0 if d<=1 else 0.0
			"fireball":w=_wounds(15+dv+extra)+2.0 if d<=8 else 0.0
			"lightning":w=_wounds(15+dv+extra) if d<=7 else 0.0
			"pustules":w=_wounds((15 if d==1 else 10)+dv+extra) if d<=2 else 0.0
			"shock":w=3.5 if d<=1 else 0.0
			"drain":w=4.5 if d<=2 else 0.0
			"sleep":w=maxf(0.0,10.5-size)*1.1 if d<=3 else 0.0
			"age":w=6.0 if d<=4 else 0.0
			"plague":w=8.0 if d<=5 and int(me.get("plague",-1))<0 else 0.0
			"transform":w=10.0 if d<=1 else 0.0
			"abyss":w=float(me.hp)/3.0+2.0 if d<=3 else 0.0
			"control":w=2.0 if d<=4 else 0.0
			"fear":w=3.0 if d<=5 else 0.0
			"livingfire":w=4.0 if d<=3 else 0.0
			"vortex":w=2.5 if d<=5 else 0.0
		best=maxf(best,w)
	if _c.has("sp_in"):_c["sp_in"]=best>0.0
	return best*(1.0 if d0==d or d0<=1 else .6)
static func _share(game: BloodRules,j: int,i: int,d: int) -> float:
	# un nemico colpisce uno solo per turno: se ha a portata anche dei miei compagni, la minaccia si divide
	var key="sh%d_%d"%[j,d]
	if _c.has(key):return _c[key]
	var e=game.state.fighters[j];var n=0
	for a in _c.al:
		if BloodRules.distance(e.cell,game.state.fighters[a].cell)<=maxi(1,d):n+=1
	_c[key]=1.0/(1.0+.6*float(n))
	return _c[key]
static func _risk(game: BloodRules,i: int,k: String,f: int,mm: Dictionary,extra_dv: int=0,shield:=false) -> float:
	# ferite attese stando in k girato verso f con la pedina mm davanti, fino alla mia prossima pedina
	var rkey="rk%s_%d_%s_%d_%d"%[k,f,str(mm.get("id","")),extra_dv,int(shield)]
	if _c.has(rkey):return _c[rkey]
	var me=game.state.fighters[i];var arm: Array=game.definition(me).get("armor",[]);var tot=0.0
	var mine=extra_dv+int(me.fatigue)+int(me.permanent)
	for j in _c.en:
		var e=game.state.fighters[j]
		if e.get("frog",false):continue
		var d=BloodRules.distance(e.cell,k)
		var side=posmod(BloodRules.direction(k,e.cell)-f,6)
		var dv=_dvp(me,mm,side,shield)
		var st=_std(game,j);var w=0.0
		if st.mage:
			w=_spell_threat(game,j,k,i,dv+extra_dv)*(.3 if e.done else .65)*_share(game,j,i,5)
			if e.down:w*=.2
			if d==1 and float(st.atk)>0.0:w=maxf(w,.4*_wounds(roundi(float(st.atk))+dv+mine,arm))
		elif st.bow:
			if d<=10 and game.clear_shot(e.cell,k):
				var pr=(.7 if st.loaded else .3)*(1.0 if _in_view(game,e,e.cell,int(e.facing),k) else .5)
				w=pr*_wounds(15-d+dv+mine,arm)*_share(game,j,i,d)
		else:
			var pr=0.0
			var wd=game.walk_distance(e.cell,k) if d>1 else d
			if wd==1:
				# a contatto: mi colpisce se ha preparato un attacco o una guardia; di fianco o alle spalle deve prima girarsi
				var arc=posmod(BloodRules.direction(e.cell,k)-int(e.facing),6)
				pr=.6 if arc in FRONT else (.42 if arc in [2,4] else .25)
			elif wd==2:
				pr=.28
				if st.reach:   # l'arma lunga arriva a due esagoni, ma solo in linea retta davanti a sé
					pr=.15
					for dd in 6:
						if BloodRules.neighbor(BloodRules.neighbor(e.cell,dd),dd)==k:
							pr=.5 if posmod(dd-int(e.facing),6) in FRONT else .25
			elif wd<=1+int(st.sprint) and st.charge:pr=.14
			if pr<=0.0:continue
			if e.down:pr*=.15
			elif e.unbalanced:pr*=.5
			if e.done:pr*=.75
			if wd>1:   # chi è già impegnato con un mio compagno difficilmente si sgancia per venire da me
				for a in _c.al:
					if BloodRules.distance(e.cell,game.state.fighters[a].cell)==1:pr*=.6;break
			w=pr*_wounds(roundi(float(st.atk))+(1 if wd>1 else 0)+dv+mine,arm)*_share(game,j,i,wd)
		tot+=w
	if not game.state.get("war",true):tot*=.35   # in pace nessuno attacca: conta solo dove ci si farà trovare
	_c[rkey]=tot
	return tot

# ------------------------------------------------------------------ quanto vale stare in una cella
static func _potential(game: BloodRules,i: int,k: String,f: int,loaded:=false,boost: float=1.0) -> float:
	var key="pt%s_%d_%d_%d_%d"%[k,f,int(loaded),int(boost*10.0),int(_as_melee)]
	if not _c.has(key):_c[key]=_potential_raw(game,i,k,f,loaded,boost)
	return _c[key]
static func _potential_raw(game: BloodRules,i: int,k: String,f: int,loaded: bool,boost: float) -> float:
	# quello che potrò fare al prossimo turno da k guardando verso f
	var p=game.state.fighters[i];var st=_std(game,i);var best=0.0;var second=0.0
	if st.mage:
		# il mago vuole bersagli a portata delle sue magie (2-5 esagoni), non a contatto
		var n=0.0
		for j in _c.en:
			var d=BloodRules.distance(k,game.state.fighters[j].cell)
			if d>=2 and d<=5:n+=1.0 if _in_view(game,p,k,f,game.state.fighters[j].cell) else .6
			elif d==6 or d==7:n+=.4
		return minf(n,2.5)*1.3*clampf(float(p.magic)/4.0,.3,1.0)
	if _shooter(game,p) and not _as_melee:
		for j in _c.en:
			var b=game.state.fighters[j]
			if not game.clear_shot(k,b.cell):continue
			var v=_dmg_value(game,i,j,_hit(game,i,j,{"id":"shoot","attack":15},k,true))
			v*=(1.0 if _in_view(game,p,k,f,b.cell) else .45)*(.9 if loaded else .5)
			if BloodRules.distance(k,b.cell)<=1:v*=.8
			if v>best:second=best;best=v
			elif v>second:second=v
		return best+second*.2
	for j in _c.en:
		var b=game.state.fighters[j];var d=game.walk_distance(k,b.cell)
		var w=_std_w(game,i,j,k)*(boost if d<=2 else 1.0)   # la meditazione raddoppia solo il colpo del turno dopo
		var g=1.0
		if d==1:
			if not posmod(BloodRules.direction(k,b.cell)-f,6) in FRONT:g=.55
		elif d==2:g=.72 if st.reach and b.cell==BloodRules.neighbor(BloodRules.neighbor(k,f),f) else .5
		elif d==3:g=.32
		else:g=maxf(.05,.26-.05*float(d-4))
		if b.down:g*=1.15
		var v=_dmg_value(game,i,j,w)*g
		if v>best:second=best;best=v
		elif v>second:second=v
	return best+second*.25
static func _pickup_value(game: BloodRules,i: int,k: String) -> float:
	var p=game.state.fighters[i]
	if game.pickup(k)=="" or p.character=="golem":return 0.0
	return minf(float(int(p.max_hp)-int(p.hp)),3.5)*(1.0+(1.0-_health(p)))+float(p.fatigue)*float(K.fat)
static func _area_mage(game: BloodRules) -> bool:
	# un mago nemico con magia per una palla di fuoco, un fulmine o le pustole: meglio non stare a grappolo
	if _c.has("area"):return _c.area
	var out=false
	for j in _c.en:
		var e=game.state.fighters[j]
		if not _is_mage(game,e):continue
		for id in ["fireball","lightning","pustules","shock"]:
			var mm=game.definition(e).moves.get(id,{})
			if not mm.is_empty() and not id in e.lost and int(e.magic)>=int(mm.get("cost",0)):out=true
	_c["area"]=out
	return out
static func _team_pos(game: BloodRules,i: int,k: String) -> float:
	var key="tp%s_%d"%[k,int(_as_melee)]
	if not _c.has(key):_c[key]=_team_pos_raw(game,i,k)
	return _c[key]
static func _team_pos_raw(game: BloodRules,i: int,k: String) -> float:
	# la squadra: restare a portata dei compagni, coprire maghi e arcieri, avanzare sul bersaglio comune
	var p=game.state.fighters[i];var s=0.0;var near=0;var adj=0
	var ranged=_ranged(game,p) and not _as_melee
	for a in _c.al:
		var d=BloodRules.distance(k,game.state.fighters[a].cell)
		if d<=2:near+=1
		if d==1:adj+=1
	s+=float(K.coh)*float(mini(near,2))
	if _area_mage(game):s-=float(K.spread)*float(adj)
	var focus=_focus(game,i)
	if focus!=-1 and not ranged:
		var dk=game.walk_distance(k,game.state.fighters[focus].cell)
		s-=float(K.adv)*(1.0+2.0*float(_c.press))*float(dk)
		# in linea con i compagni: né restare indietro mentre gli altri combattono, né correre avanti da soli
		var ref=99
		for a in _c.al:
			var al=game.state.fighters[a]
			if _ranged(game,al) or al.down:continue
			ref=mini(ref,game.walk_distance(al.cell,game.state.fighters[focus].cell))
		if ref<99:
			s-=float(K.lag)*float(maxi(0,dk-ref-1))
			if float(_c.press)<.5:s-=float(K.lead)*float(maxi(0,ref-dk-1))
	if not ranged:
		# attacco coordinato: addosso allo stesso nemico dei compagni (meglio se è il bersaglio comune), da lati diversi
		for j in _c.en:
			var e=game.state.fighters[j]
			if BloodRules.distance(k,e.cell)!=1:continue
			var mates=0;var same_side=false
			for a in _c.al:
				var al=game.state.fighters[a]
				if BloodRules.distance(al.cell,e.cell)==1 and not al.down:
					mates+=1
					if BloodRules.distance(al.cell,k)<=1:same_side=true
			if mates>0:s+=float(K.gang)*float(mini(mates,2))*(1.3 if j==focus else 1.0)+(0.0 if same_side else .5)
			elif j==focus:s+=float(K.gang)*.5
	if focus!=-1 and ranged:   # maghi e arcieri: a portata di tiro del bersaglio comune, non oltre
		s-=float(K.adv)*(1.0+2.0*float(_c.press))*float(maxi(0,BloodRules.distance(k,game.state.fighters[focus].cell)-(4 if _is_mage(game,p) else 5)))
	if not ranged:
		for a in _c.al:
			var al=game.state.fighters[a]
			if not _ranged(game,al):continue
			for j in _c.en:
				var e=game.state.fighters[j]
				if _ranged(game,e) or e.down:continue
				var de=BloodRules.distance(e.cell,al.cell)
				if de>4:continue
				# mi metto addosso a chi minaccia il mio tiratore, o in mezzo
				if BloodRules.distance(k,e.cell)==1:s+=float(K.cover)*(1.0 if de<=2 else .6)
				elif BloodRules.distance(e.cell,k)+BloodRules.distance(k,al.cell)<=de and BloodRules.distance(k,al.cell)<=2:s+=float(K.cover)*.5
	else:
		# tiratori e maghi: dietro i compagni rispetto ai nemici
		for j in _c.en:
			var e=game.state.fighters[j]
			if _ranged(game,e):continue
			var dk=BloodRules.distance(e.cell,k)
			if dk>5:continue
			for a in _c.al:
				var al=game.state.fighters[a]
				if _ranged(game,al) or al.down:continue
				if BloodRules.distance(e.cell,al.cell)<dk:s+=.5;break
	s+=_pickup_value(game,i,k)
	if not game.hazard(k).is_empty():s-=25.0
	for e in game.state.effects:   # gorghi e fuochi viventi nemici si spostano a fine turno: meglio non stargli accanto
		if str(e.kind) in ["vortex","livingfire"] and int(game.state.fighters[int(e.owner)].team)!=_team(game,i):
			var d=BloodRules.distance(str(e.cell),k)
			if d<=3:s-=3.0/float(maxi(1,d))
	return s
static func _zoc_cost(game: BloodRules,i: int,k: String) -> float:
	# ZOC: sganciarsi da chi può ancora colpire costa un colpo
	var p=game.state.fighters[i]
	if not game.hr("zoc") or k==p.cell or _kind(game,p)=="ziggy":return 0.0
	var s=0.0;var arm: Array=game.definition(p).get("armor",[])
	for j in _c.en:
		var e=game.state.fighters[j]
		if e.done or e.down or e.unbalanced or BloodRules.distance(e.cell,p.cell)!=1 or BloodRules.distance(e.cell,k)==1:continue
		var em=game.move(e)
		if em.get("attack")==null or em.get("spell",false) or e.get("bow",false):continue
		if posmod(BloodRules.direction(e.cell,p.cell)-int(e.facing),6) in em.get("red",[]):
			s+=_life_value(game,i,_wounds(int(em.attack)-int(e.fatigue)-int(e.permanent)+int(p.fatigue)+int(p.permanent)+2,arm))*.8
	return s
static func _econ(game: BloodRules,i: int,m: Dictionary,adjacent: int) -> float:
	# fatica spesa o recuperata con questa pedina
	var p=game.state.fighters[i];var s=-float(m.get("fatigue",0))*float(K.fat)
	if m.get("rest",false) and int(p.fatigue)>0:
		var rec: Array=game.definition(p).get("recovery",[1,1,2,2,3,3]);var e=0.0
		for d in 6:e+=float(mini(int(p.fatigue),int(rec[d])))
		s+=e/6.0*float(K.fat)*(.6 if adjacent>0 else 1.0)
	return s
static func _place(game: BloodRules,i: int,k: String,f: int,m: Dictionary,extra_dv: int=0,loaded:=false,boost: float=1.0) -> float:
	# valore complessivo del finire il turno in k verso f con la pedina m davanti
	var shield=str(m.get("id",""))=="shield"
	return float(K.pot)*_potential(game,i,k,f,loaded,boost)+_team_pos(game,i,k)-float(K.risk)/(1.0+float(_c.press))*_life_value(game,i,_risk(game,i,k,f,m,extra_dv,shield))
static func _facings(p: Dictionary,rot: int) -> Array:
	var out=[int(p.facing)]
	for d in range(1,rot+1):
		out.append(posmod(int(p.facing)+d,6))
		if d<3:out.append(posmod(int(p.facing)-d,6))
	return out
static func _best_place(game: BloodRules,i: int,k: String,m: Dictionary,rot: int,extra_dv: int=0,loaded:=false,boost: float=1.0) -> Array:
	# [valore, fronte] migliore in k tra i fronti consentiti (a parità resta quello attuale)
	var p=game.state.fighters[i];var best=-INF;var bf=int(p.facing)
	for f in _facings(p,rot):
		var v=_place(game,i,k,f,m,extra_dv,loaded,boost)
		if v>best+.01:best=v;bf=f
	return [best,bf]
static func _rot(id: String,wait:=false) -> int:
	if id in ["dematerialize","weapon","roll","charge"]:return 0
	if id in ["rise","meditate","teleport","float"] or (id=="guard" and wait):return 3
	return 1

# ------------------------------------------------------------------ bersagli di un colpo da una cella
static func _attack_cells(game: BloodRules,i: int,m: Dictionary,from: String,facing: int) -> Array:
	var p=game.state.fighters[i];var out=[];var team=_team(game,i)
	for j in game.state.fighters.size():
		var t=game.state.fighters[j]
		if j==i or not game.living(t) or int(t.team)==team or t.get("pieces",false) or t.cell=="" or not game.hazard(t.cell,"vortex").is_empty():continue
		if m.id=="shoot":
			if _in_view(game,p,from,facing,t.cell) and game.clear_shot(from,t.cell):out.append(j)
		elif BloodRules.distance(from,t.cell)==1 and posmod(BloodRules.direction(from,t.cell)-facing,6) in m.get("red",[]):out.append(j)
		elif game.spear_reach(p,m) and t.cell==BloodRules.neighbor(BloodRules.neighbor(from,facing),facing):out.append(j)
	return out
static func _strike_value(game: BloodRules,i: int,j: int,m: Dictionary,from: String,guess: bool,bonus: int=0,charge_imb: int=0) -> float:
	var w=_hit(game,i,j,m,from,guess,bonus)
	var v=_dmg_value(game,i,j,w)+_unb_value(game,i,j,m,charge_imb)
	if m.get("double",false):v+=_dmg_value(game,i,j,_hit(game,i,j,m,from,guess,bonus-2))*.8
	return v
static func _attack_value(game: BloodRules,i: int,m: Dictionary,from: String,facing: int,guess: bool) -> Array:
	# [valore, indice del bersaglio migliore] colpendo da "from"; la rotazione e i colpi multipli sommano
	var vals=[];var best=0.0;var who=-1
	for j in _attack_cells(game,i,m,from,facing):
		var v=_strike_value(game,i,j,m,from,guess)
		vals.append(v)
		if v>best:best=v;who=j
	if (m.id=="spin" or m.get("multi",false)) and vals.size()>1:
		vals.sort();vals.reverse();best=0.0
		for n in vals.size():best+=maxf(0.0,vals[n]-float(n)*2.5)
	return [best,who]

# ------------------------------------------------------------------ magie
static func _blocks_enemy(game: BloodRules,i: int,k: String) -> float:
	# quanto la cella k sbarra la strada ai nemici verso un alleato in difficoltà (o verso di me)
	var v=0.0
	for j in _c.en:
		var e=game.state.fighters[j]
		for a in [i]+_c.al:
			var al=game.state.fighters[a];var w=.5+_trouble(game,a)
			var de=BloodRules.distance(e.cell,al.cell)
			if de<=4 and de>1 and BloodRules.distance(e.cell,k)+BloodRules.distance(k,al.cell)<=de:v+=w
	return v
static func _action_value(game: BloodRules,j: int) -> float:
	# quanto vale far perdere a j la sua azione
	var b=game.state.fighters[j]
	if b.done or b.down:return .5
	return 2.0+_power(game,j)*.25
static func _sweep_value(game: BloodRules,i: int,k: String,kind: String) -> float:
	# gorgo e fuoco vivente: a fine turno avanzano di 1-6 esagoni nella direzione che sceglierò
	var best=0.0;var team=_team(game,i)
	for f in 6:
		var cell=k;var v=0.0
		for step in range(1,7):
			cell=BloodRules.neighbor(cell,f)
			if not game.cells.has(cell):break
			var o=game.at(cell)
			if o==-1 or o==i:continue
			var pr=float(7-step)/6.0;var t=game.state.fighters[o]
			var hitv=5.0 if kind=="vortex" else _wounds(15+_dvp(t,game.move(t),0,false)+int(t.fatigue)+int(t.permanent))+2.0
			if kind=="vortex" and (_kind(game,t) in ["ziggy","golem"] or t.down):hitv=0.5
			v+=pr*(hitv if int(t.team)!=team else -hitv*1.4)
		best=maxf(best,v)
	return best*.6   # nel frattempo si muovono
static func _spell_value(game: BloodRules,i: int,m: Dictionary,k: String,guess: bool) -> Array:
	# [valore in ferite equivalenti, punti magia in più] di un incantesimo lanciato sulla cella k
	var p=game.state.fighters[i];var occ=game.at(k);var team=_team(game,i);var s=0.0;var extra=0
	var enemy=occ!=-1 and int(game.state.fighters[occ].team)!=team and game.living(game.state.fighters[occ])
	var friend=occ!=-1 and not enemy
	var spare=int(p.magic)-int(m.get("cost",0))
	match str(m.id):
		"fireball","lightning":
			var hit=[]
			if m.id=="fireball":
				for j in game.state.fighters.size():
					var t=game.state.fighters[j]
					if game.living(t) and t.cell!="" and BloodRules.distance(k,t.cell)<=1:hit.append(j)
			else:
				var here=str(p.cell)
				for step in mini(7,BloodRules.distance(p.cell,k)):
					here=BloodRules.neighbor(here,BloodRules.direction(here,k));var o=game.at(here)
					if o!=-1 and not o in hit:hit.append(o)
				if occ!=-1 and not occ in hit:hit.append(occ)
				var queue=hit.duplicate()
				while not queue.is_empty():
					var u=queue.pop_front()
					for t in game.state.fighters.size():
						if t!=i and not t in hit and game.living(game.state.fighters[t]) and game.state.fighters[t].cell!="" and BloodRules.distance(game.state.fighters[u].cell,game.state.fighters[t].cell)==1:hit.append(t);queue.append(t)
				hit.erase(i)
			var foes=0;var best_s=-INF
			for j in hit:
				if int(game.state.fighters[j].team)!=team:foes+=1
			for x in range(0,mini(3,spare)+1):   # ogni punto in più è +1 al colpo su tutti i colpiti
				var v=-float(x)*float(K.magic)
				for j in hit:
					var t=game.state.fighters[j];var w=_hit(game,i,j,{},str(p.cell),guess,0,15+x)
					if j==i:v-=_life_value(game,i,w)*1.3
					elif int(t.team)!=team:v+=_dmg_value(game,i,j,w)+(1.8 if m.id=="fireball" and not t.burning else 0.0)
					else:v-=(w+2.0)*1.7+(8.0 if w>=float(t.hp) else 0.0)
				if v>best_s:best_s=v;extra=x
			s=best_s if foes>0 else -5.0
			if guess:s*=.8
		"firestaff":
			if enemy:s=_dmg_value(game,i,occ,_hit(game,i,occ,{},str(p.cell),guess,0,13))+(1.8 if not game.state.fighters[occ].burning else 0.0)
		"pustules","shock":
			var hit=[]
			if m.id=="pustules":
				for j in game.state.fighters.size():
					var t=game.state.fighters[j]
					if j!=i and game.living(t) and t.cell!="" and BloodRules.distance(p.cell,t.cell)<=2:hit.append(j)
			else:
				var queue=[i];var seen=[i]
				while not queue.is_empty():
					var u=queue.pop_front()
					for t in game.state.fighters.size():
						if not t in seen and game.living(game.state.fighters[t]) and game.state.fighters[t].cell!="" and BloodRules.distance(game.state.fighters[u].cell,game.state.fighters[t].cell)==1:seen.append(t);queue.append(t)
				seen.erase(i);hit=seen
			for j in hit:
				var t=game.state.fighters[j]
				var w=3.5 if m.id=="shock" else _hit(game,i,j,{},str(p.cell),guess,0,15 if BloodRules.distance(p.cell,t.cell)==1 else 10)
				if int(t.team)!=team:s+=_dmg_value(game,i,j,w)+(1.0 if m.id=="pustules" and w>1.0 else 0.0)
				else:s-=(w+1.0)*1.7+(8.0 if w>=float(t.hp) else 0.0)
			if guess:s*=.8
		"fear":   # chi lo vede entro 5 perde la mossa, chi gli è accanto va sbilanciato
			for j in _c.en:
				var t=game.state.fighters[j];var d=BloodRules.distance(p.cell,t.cell)
				if d<=5 and game.in_view(t,p.cell) and not t.done:s+=_action_value(game,j)*(.55 if guess else 1.0)
				if d==1 and not _kind(game,t) in ["ziggy","golem"]:s+=float(K.unb)*.8
		"sleep":   # 3 dadi meno la stazza diventano fatica; a 9 o più crolla a terra
			if enemy:
				var b=game.state.fighters[occ];var fat=maxf(0.0,10.5-float(game.definition(b).get("size",5)))
				s=fat*1.25*(.55 if _is_mage(game,b) else 1.0)*_tv(game,i,occ)*(.5+.5*_health(b))+(2.0 if fat>=8.0 else 0.0)
				if _kind(game,b) in ["skeleton","golem","ziggy"]:s=fat*.3
		"age":
			if enemy:
				var b=game.state.fighters[occ]
				s=7.5*(.5 if _is_mage(game,b) else 1.0)*(.4+.6*_health(b))*_tv(game,i,occ)
				if _kind(game,b) in ["skeleton","golem"]:s=1.0
		"plague":
			if enemy:
				var b=game.state.fighters[occ]
				s=0.0 if int(b.get("plague",-1))>=0 or _kind(game,b) in ["skeleton"] else minf(float(b.hp),10.0)*_tv(game,i,occ)*.9
		"transform":   # ranocchio: fuori dalla partita finché il mago resta in piedi (uno solo alla volta)
			if enemy:
				var b=game.state.fighters[occ];s=9.0+_health(b)*5.0+_power(game,occ)*.4
				for t in game.state.fighters:
					if int(t.get("frog_owner",-1))==i and t.get("frog",false):s-=8.0+_health(t)*5.0
		"drain":
			if enemy:s=_dmg_value(game,i,occ,3.5)+3.5*(.5+(1.0-_health(p)))
		"control":   # riesce se il dado è <= punti giocati (fino a 4): rende se il controllato ha amici accanto da colpire
			if enemy:
				var b=game.state.fighters[occ];var mates=0
				for t in game.state.fighters.size():
					var q=game.state.fighters[t]
					if t!=occ and game.living(q) and int(q.team)==int(b.team) and q.cell!="" and BloodRules.distance(q.cell,b.cell)==1:mates+=1
				var v=_action_value(game,occ)+(float(_std(game,occ).atk)*.6 if mates>0 else 0.0)
				var best_s=-INF
				for x in range(0,mini(3,spare)+1):
					var val=float(mini(4,1+x))/6.0*v-float(x)*float(K.magic)
					if val>best_s:best_s=val;extra=x
				s=best_s
		"abyss":
			if enemy:
				var b=game.state.fighters[occ];var life=float(b.hp)*.6+float(K.kill)+_power(game,occ)*.3
				s=life/3.0+2.5
				if int(p.magic)>=10 and life*2.0/3.0+1.2-5.0*float(K.magic)>s:s=life*2.0/3.0+1.2-5.0*float(K.magic);extra=1
				if _kind(game,b)=="ziggy":s=life/3.0
			elif friend:s=-20.0
			else:s=minf(_blocks_enemy(game,i,k),2.0)*.8
		"wall":
			if friend or enemy:return [-20.0,0]
			s=minf(_blocks_enemy(game,i,k),2.5)*.7
		"vortex":s=_sweep_value(game,i,k,"vortex")+minf(_blocks_enemy(game,i,k),2.0)*.4
		"livingfire":s=_sweep_value(game,i,k,"livingfire")
		"summon":   # il Golem compare vicino ai nemici, meglio se a contatto
			var nd=99
			for j in _c.en:nd=mini(nd,BloodRules.distance(k,game.state.fighters[j].cell))
			s=13.0-float(nd)*2.5+minf(_blocks_enemy(game,i,k),2.0)
			if nd>4:s=2.0
		"heal":s=3.5*(.4+1.6*(1.0-_health(p)))
		"shield":s=0.0   # vale per il rischio che toglie (difesa -15), contato nel posto
		"teleport":s=0.0 # vale per il posto dove porta
		_:
			if enemy:s=4.0
			elif friend:s=-20.0
	return [s,extra]
static func _best_spell(game: BloodRules,i: int,m: Dictionary,guess: bool) -> Array:
	# [punteggio, comando] dell'incantesimo m
	var p=game.state.fighters[i];var targets=game.targets(i,m.id)
	var stay={"pass":true,"facing":int(p.facing)}
	if m.id=="summon" and game.own_golem(i)>=0:
		# rigiocare Evocazione mantiene il Golem senza spesa (se non resta in campo da solo)
		var pl=_best_place(game,i,p.cell,m,1)
		if game.hr("golem"):return [pl[0]-3.0,{"target":p.cell,"facing":pl[1],"extra":0}]
		var g=game.state.fighters[game.own_golem(i)];var gd=99
		for j in _c.en:gd=mini(gd,BloodRules.distance(g.cell,game.state.fighters[j].cell))
		return [pl[0]+(9.0 if gd<=1 else (6.0 if gd<=3 else 2.5))*(.4+.6*_health(g)),{"target":p.cell,"facing":pl[1],"extra":0}]
	if targets.is_empty():return [-40.0,stay]
	# in pace non si attacca: le regole fermano solo le magie "su un nemico", ma l'IA non usa la pace per colpire
	# con quelle ad area (palla di fuoco, fulmine, abisso, gorgo...): solo protezioni, cure, spostamenti, evocazioni
	if not game.state.get("war",true) and not str(m.id) in ["shield","heal","teleport","summon"]:return [-40.0,stay]
	var best=-INF;var cmd=stay
	var here=_best_place(game,i,p.cell,m,1) if m.id!="teleport" else [0.0,int(p.facing)]
	for k in targets:
		var sv=_spell_value(game,i,m,k,guess);var v=float(sv[0]);var cost=float(m.get("cost",0))
		var facing=int(here[1])
		if m.id=="teleport":
			var d=BloodRules.distance(p.cell,k)
			if d>5:continue
			var pl=_best_place(game,i,k,m,3);cost=float(d);v=float(pl[0]);facing=int(pl[1])
		else:v+=float(here[0])
		v-=cost*float(K.magic)
		if v>best:best=v;cmd={"target":k,"facing":facing,"extra":int(sv[1])}
	if m.id=="teleport":best-=1.0   # si muove solo se ne vale la pena
	return [best,cmd]

# ------------------------------------------------------------------ valutazione di una pedina
static func _reach(game: BloodRules,i: int,id: String,m: Dictionary) -> Dictionary:
	var p=game.state.fighters[i];var d=game.definition(p)
	if id in ["run","charge"]:return game.reachable(i,int(d.sprint),m.get("green",[]))
	if id=="float":return game.reachable(i,int(d.sprint))
	if id in ["concentrate","load","rise"]:return game.reachable(i,1,[])
	if id=="roll":return game.reachable(i,2,[])
	return game.reachable(i,1,m.get("green",[]))
static func _adjacent(game: BloodRules,i: int) -> int:
	var p=game.state.fighters[i];var n=0
	for j in _c.en:
		if BloodRules.distance(p.cell,game.state.fighters[j].cell)==1 and not game.state.fighters[j].down:n+=1
	return n
static func _best(game: BloodRules,i: int,token: String,guess: bool) -> Array:
	# [punteggio, comando] della pedina "token" per il combattente i. guess: si sta scegliendo in segreto
	var r=_best_raw(game,i,token,guess);var cmd: Dictionary=r[1];var p=game.state.fighters[i]
	# Restare fermi senza colpire (guardia in attesa, parata o schivata sul posto, passare) va bene solo con un nemico
	# addosso o per riprendere fiato: altrimenti si va avanti. Maghi e arcieri fermi a tirare non sono "fermi".
	var still=cmd.get("pass",false) or cmd.get("wait",false) or (str(cmd.get("target",""))==str(p.cell) and not cmd.has("step"))
	var m=game.move(p) if token=="again" else game.move(p,token)
	if still and not m.is_empty() and not m.get("spell",false) and not str(m.get("id","")) in ["load","concentrate","weapon","rise","meditate"] and not p.down:
		var near=99
		for j in _c.en:near=mini(near,BloodRules.distance(p.cell,game.state.fighters[j].cell))
		var tired=int(p.fatigue)>=3 and m.get("rest",false)
		if near>1 and not tired and not (_ranged(game,p) and near<=6):
			r[0]=float(r[0])-float(K.idle)*(1.0 if near>2 else .5)*(1.0 if game.state.get("war",true) else .6)
	return r
static func _best_raw(game: BloodRules,i: int,token: String,guess: bool) -> Array:
	var p=game.state.fighters[i];var again=token=="again"
	var m=game.move(p) if again else game.move(p,token)
	var id=str(m.get("id",token));var adjacent=_adjacent(game,i)
	var stay={"pass":true,"facing":int(p.facing)}
	if m.is_empty():return [-99.0,stay]
	var econ=_econ(game,i,m,adjacent)
	if again and id=="concentrate":
		# resta concentrato senza agire: guadagna magia e può lanciare quando vuole durante il turno
		return [_place(game,i,p.cell,int(p.facing),m)+_concentrate_value(game,i)+(.6 if int(p.magic)<10 else 0.0),stay]
	if m.get("spell",false):
		var r=_best_spell(game,i,m,guess)
		if again:   # "Ancora" tiene in campo gorgo e fuoco vivente
			for e in game.state.effects:
				if int(e.owner)==i and str(e.kind) in ["vortex","livingfire"]:r[0]+=_sweep_value(game,i,str(e.cell),str(e.kind))+2.0
		return [r[0]+econ,r[1]]
	if id=="charge":return _best_charge(game,i,m,guess)
	if id in MOVE_IDS:
		var paths=_reach(game,i,id,m);var best=-INF;var cmd=stay
		var sp: Array=game.definition(p).get("sprints",[])
		for k in paths:
			var steps=int(paths[k].size());var extra_dv=0;var v=econ;var mm=m
			if id=="run" and steps>0:
				if steps>sp.size():continue
				var s=sp[steps-1];extra_dv=int(s[0])
				v-=float(s[1])*float(K.fat)*_far(game,i)+float(s[2])/6.0*(float(K.fall)*_far(game,i)+float(adjacent)*2.0)
			if id=="float" and steps>0:
				var hurt=0.0
				for d in range(1,7):hurt+=float(maxi(0,steps-d))
				v-=_life_value(game,i,hurt/6.0)
			if id=="rise" and steps>0:mm=game.definition(p).moves.get("unbalanced",m);v-=2.5   # rialzarsi spostandosi lascia sbilanciati
			v-=_zoc_cost(game,i,k)
			var pl=_best_place(game,i,k,mm,_rot(id),extra_dv,id=="load")
			v+=float(pl[0])
			if id=="rise":v+=6.0 if p.down else -4.0   # "Ancora" su Rialzarsi: in piedi non serve a niente
			if id=="concentrate":v+=_concentrate_value(game,i)
			if id=="load":v+=(1.0 if not p.get("loaded",false) else -1.5)
			if id=="dodge" and adjacent>0:v+=.4
			if k!=p.cell:v-=.15   # a parità non ci si sposta per niente
			if v>best:best=v;cmd={"target":k,"facing":int(pl[1]),"extra":0}
		return [best,cmd]
	if m.get("attack")!=null:return _best_attack(game,i,m,guess,econ)
	# parate, meditazione, cambio d'arma, smaterializzazione: si resta dove si è
	var rot=_rot(id);var best=-INF;var cmd=stay
	if id=="weapon":_as_melee=bool(p.get("bow",false))
	for f in _facings(p,rot):
		var v=_place(game,i,p.cell,f,m,0,false,2.0 if id=="meditate" else 1.0)+econ
		if id.begins_with("parry") and int(m.get("riposte",0))>0:
			for j in _c.en:
				var e=game.state.fighters[j]
				if BloodRules.distance(p.cell,e.cell)==1 and posmod(BloodRules.direction(p.cell,e.cell)-f,6) in m.get("blue",[]):
					v+=.4*_dmg_value(game,i,j,_hit(game,i,j,{"id":"riposte","attack":int(m.riposte)},p.cell,guess))
		if v>best+.01:best=v;cmd={"target":str(p.cell),"facing":f,"extra":0}   # non "passare": cambio d'arma e meditazione valgono solo se la pedina viene eseguita
	_as_melee=false
	if id=="weapon":
		if not p.get("bow",false):best-=3.0     # ha già l'arma in mano
		elif int(p.get("arrows",-1))==0:best+=4.0
	if id=="meditate":
		best-=float(K.pot)*_potential(game,i,p.cell,int(cmd.facing))*.35   # il colpo doppio arriva solo se nessuno mi ferisce prima
		if adjacent>0:best-=2.0
	if id=="dematerialize" and (p.previous=="dematerialize" or p.current=="dematerialize"):best-=6.0
	return [best,cmd]
static func _far(game: BloodRules,i: int) -> float:
	# 1 = nemici vicini (la fatica di una corsa si paga subito), .45 = lontani (c'è tempo per riprendersi)
	var p=game.state.fighters[i];var near=99
	for j in _c.en:near=mini(near,BloodRules.distance(p.cell,game.state.fighters[j].cell))
	return 1.0 if near<=3 else (.7 if near==4 else .45)
static func _concentrate_value(game: BloodRules,i: int) -> float:
	# concentrarsi: 2 punti magia a fine turno e la possibilità di lanciare in qualunque momento del turno dopo
	var p=game.state.fighters[i];var need=clampf(1.5-float(p.magic)/8.0,0.0,1.3)
	var v=2.0*float(K.magic)*need+(.8 if int(p.magic)<14 else 0.0)
	for sk in game.state.fighters:   # uno scheletro in pezzi da rigenerare (amico o nemico): ne vale la pena
		if sk.alive and sk.get("pieces",false) and int(p.magic)>=2:v+=9.0;break
	return v
static func _best_charge(game: BloodRules,i: int,m: Dictionary,guess: bool) -> Array:
	# la carica non ruota: serve un nemico dritto davanti alla cella di arrivo
	var p=game.state.fighters[i];var paths=_reach(game,i,"charge",m);var best=-INF
	var cmd={"pass":true,"facing":int(p.facing)}
	var sp: Array=game.definition(p).get("sprints",[]);var f=int(p.facing);var adjacent=_adjacent(game,i)
	for k in paths:
		var steps=int(paths[k].size());var mod=0;var fat=0.0;var fall=0.0;var imb=0
		if steps>0:
			if steps>sp.size():continue
			var s=sp[steps-1];mod=int(s[0]);fat=float(s[1]);fall=float(s[2])/6.0;imb=int(s[3])
		var front=game.at(BloodRules.neighbor(k,f),i)
		if front==-1 and game.spear_reach(p,m):front=game.at(BloodRules.neighbor(BloodRules.neighbor(k,f),f),i)
		var v=-fat*float(K.fat)-float(m.get("fatigue",0))*float(K.fat)-fall*(float(K.fall)+float(adjacent)*2.0)-_zoc_cost(game,i,k)
		if front!=-1 and int(game.state.fighters[front].team)!=_team(game,i) and game.living(game.state.fighters[front]):
			v+=(1.0-fall)*_strike_value(game,i,front,m,k,guess,mod,imb)*(float(K.avail)*.85 if guess else 1.0)
			if guess:v-=(1.0-float(K.avail)*.85)*float(K.unb)   # se si sposta, carica a vuoto e sbilanciato
		else:v-=float(K.unb)+3.0
		v+=_place(game,i,k,f,m,mod)
		if v>best:best=v;cmd={"target":k,"facing":f,"extra":0}
	return [best,cmd]
static func _step_options(game: BloodRules,i: int,m: Dictionary) -> Array:
	var p=game.state.fighters[i];var out=[]
	if m.is_empty() or m.id in MOVE_IDS or m.get("green",[]).is_empty() or p.down or m.get("spell",false):return out
	for g in m.green:
		var k=BloodRules.neighbor(p.cell,int(p.facing)+int(g))
		if game.cells.has(k) and not game.blocked(k,i):out.append(k)
	return out
static func _best_attack(game: BloodRules,i: int,m: Dictionary,guess: bool,econ: float) -> Array:
	var p=game.state.fighters[i];var id=str(m.id);var f0=int(p.facing)
	var avail=float(K.avail) if guess else 1.0
	var best=-INF;var cmd={"pass":true,"facing":f0}
	var here=_attack_value(game,i,m,p.cell,f0,guess)
	var none=_place(game,i,p.cell,f0,m)+econ
	if int(here[1])!=-1:
		var t=game.state.fighters[int(here[1])]
		var av=avail+(.15 if guess and (t.down or t.done) else 0.0)
		var pl=_best_place(game,i,p.cell,m,1)
		# se il colpo non va a segno (o il bersaglio se n'è andato) la fatica della pedina si paga lo stesso
		best=float(here[0])*av+float(pl[0])*av+(none-econ)*(1.0-av)+econ
		cmd={"target":str(t.cell),"facing":int(pl[1]),"extra":0}
		if id=="shoot":best+=1.5   # la freccia incoccata non va sprecata
	elif id=="guard":
		# in guardia senza nessuno davanti: si aspetta girati dalla parte giusta e si colpisce chi arriva
		var bw=-INF;var bf=f0
		for f in _facings(p,3):
			var v=_place(game,i,p.cell,f,m)
			var wait=0.0
			for j in _c.en:
				var e=game.state.fighters[j];var d=BloodRules.distance(p.cell,e.cell)
				if d>3 or e.down or (e.done and not guess):continue
				if d==1 and not guess:continue
				var side=posmod(BloodRules.direction(p.cell,e.cell)-f,6)
				if side in FRONT:wait=maxf(wait,_strike_value(game,i,j,m,p.cell,guess)*(float(K.guardw) if d<=2 else float(K.guardw)*.5))
			v+=wait
			if v>bw+.01:bw=v;bf=f
		best=bw+econ;cmd={"wait":true,"facing":bf}
	else:
		best=none-(1.0 if guess else 0.0)
		if guess:   # un nemico a due passi può venirmi davanti prima che tocchi a me
			var come=0.0
			for j in _c.en:
				var e=game.state.fighters[j]
				if BloodRules.distance(p.cell,e.cell)==2 and not e.down:come=maxf(come,_strike_value(game,i,j,m,p.cell,true)*.12)
			best+=come
	# passo prima o dopo il colpo (pedine con lati verdi, eroi della forgia)
	for c in _step_options(game,i,m):
		var zc=_zoc_cost(game,i,c)
		var from_c=_attack_value(game,i,m,c,f0,guess)
		if int(from_c[1])!=-1:
			var v=float(from_c[0])*avail+_place(game,i,c,f0,m)+econ-zc
			if v>best+.3:best=v;cmd={"target":str(game.state.fighters[int(from_c[1])].cell),"facing":f0,"step":c}
		elif id!="guard":
			var v=_place(game,i,c,f0,m)+econ-zc-.3
			if v>best+.3 and int(here[1])==-1:best=v;cmd={"pass":true,"facing":f0,"step":c}
		if int(here[1])!=-1:
			var v=float(here[0])*avail+_place(game,i,c,f0,m)+econ-zc
			if v>best+.3:best=v;cmd={"target":str(game.state.fighters[int(here[1])].cell),"facing":f0,"step":c,"step_after":true}
	return [best,cmd]

static func _cell_score(game: BloodRules,i: int,k: String,m: Dictionary) -> float:
	# per gli strumenti di analisi (tests/move_stats.gd): valore di finire in k con la pedina m
	_begin(game,i)
	return _place(game,i,k,int(game.state.fighters[i].facing),m)

# ------------------------------------------------------------------ Golem: solo avanzare o colpire
static func _golem_move(game: BloodRules,i: int,legal: Array) -> String:
	var p=game.state.fighters[i];var nearest=99;var adjacent=0
	for j in _c.en:
		var d=BloodRules.distance(p.cell,game.state.fighters[j].cell);nearest=mini(nearest,d)
		if d==1:adjacent+=1
	if not game.targets(i,"guard").is_empty() or adjacent>0:return "guard"
	for k in game.targets(i,"advance"):
		for j in _c.en:
			if BloodRules.distance(k,game.state.fighters[j].cell)<nearest:return "advance"
	return "guard"

# ------------------------------------------------------------------ scelta della mossa segreta
static func choose_move(game: BloodRules,i: int,difficulty: int=1) -> String:
	_begin(game,i)
	var p=game.state.fighters[i];var legal=game.legal_moves(i)
	if legal.is_empty():return ""
	if p.character=="golem" and legal.has("guard") and legal.has("advance"):return _golem_move(game,i,legal)
	var best=-INF;var selected=str(legal[0])
	for id in legal:
		var score=float(_best(game,i,str(id),true)[0])
		if id=="again":score-=.05   # a parità la pedina vera, non "Ancora"
		if difficulty==0:score+=sin(float(i*61+game.state.turn*13+id.hash()%97))*4.0
		if OS.get_environment("BM_AIDBG")==str(p.character):_dbg_scores[id]=snappedf(score,.1)
		if score>best:best=score;selected=str(id)
	return selected

# ------------------------------------------------------------------ esecuzione della mossa
static func command(game: BloodRules,i: int) -> Dictionary:
	_begin(game,i)
	var p=game.state.fighters[i];var m=game.move(p)
	# rotazione e colpi multipli: dopo il primo colpo si scelgono gli altri tra quelli rimasti
	if not game.state.get("spin",{}).is_empty() and int(game.state.spin.actor)==i:
		var best=-INF;var cell=str(game.state.spin.remaining[0])
		for k in game.state.spin.remaining:
			var j=game.at(str(k),i)
			if j==-1:continue
			var v=_strike_value(game,i,j,m,p.cell,false)
			if v>best:best=v;cell=str(k)
		return {"target":cell,"facing":int(p.facing)}
	# un mago che si concentra rigenera uno scheletro in pezzi, se ha abbastanza magia da rischiare il tiro
	if m.id=="concentrate" and int(p.magic)>=2:
		for j in game.state.fighters.size():
			var sk=game.state.fighters[j]
			if sk.alive and sk.get("pieces",false):return {"type":"regenerate","fighter":j}
	if p.character=="golem" and m.id=="advance":
		var best=INF;var cell=str(p.cell)
		for k in game.targets(i):
			var near=99.0
			for j in _c.en:near=minf(near,float(game.walk_distance(k,game.state.fighters[j].cell)))
			if near<best:best=near;cell=k
		var look=int(p.facing)
		if _focus(game,i)!=-1:
			var want=BloodRules.direction(cell,game.state.fighters[_focus(game,i)].cell)
			if want!=look:look=posmod(look+(1 if posmod(want-look,6)<=3 else -1),6)
		return {"target":cell,"facing":look,"extra":0}
	var r=_best(game,i,str(p.current),false)
	var cmd: Dictionary=r[1]
	if cmd.has("target") and not cmd.has("step") and not str(cmd.target) in game.targets(i):
		# per sicurezza: un bersaglio che le regole non accettano diventa un passare
		return {"wait":true,"facing":int(p.facing)} if m.id=="guard" else {"pass":true,"facing":int(p.facing)}
	return cmd

# ------------------------------------------------------------------ reazioni
static func _planned(game: BloodRules,i: int) -> String:
	# la mia pedina di questo turno, ancora nel sacchetto (la mia la conosco)
	for b in game.state.bag:
		if int(b.fighter)==i and str(b.move)!="fall":return str(b.move)
	return ""
static func reaction(game: BloodRules,i: int) -> String:
	# Reagire con una parata costa la mossa preparata: conviene solo se le ferite evitate valgono più di
	# quello che si perde. Se il colpo può mettermi fuori combattimento, si para.
	_begin(game,i)
	var s=game.state.pending;var v=int(game.move(game.state.fighters[s.actor]).get("value",0)) if s.kind=="spell" else 0
	var opts=game.reaction_options(i,v)
	if "counter" in opts:
		# disperdere una magia costa i suoi punti e riesce solo col dado più alto del suo valore (una Palla di fuoco
		# si ferma una volta su sei): conviene se quello che si evita, per la probabilità di riuscirci, vale la spesa
		var c=int(s.actor);var cm=game.move(game.state.fighters[c])
		_begin(game,c)
		var harm=float(_spell_value(game,c,cm,str(s.target),false)[0])
		if str(cm.id)=="summon":harm=9.0
		_begin(game,i)
		var chance=clampf(float(6-v)/6.0,0.0,1.0)
		var left=float(int(game.state.fighters[i].magic)-v)
		return "counter" if harm*chance>float(v)*float(K.magic)*(1.0 if left>=3.0 else 1.3)+.5 else "pass"
	if opts.size()<=1:return "pass"
	var p=game.state.fighters[i];var a=int(s.actor);var attacker=game.state.fighters[a];var m_att=game.move(attacker)
	var keep_cur=str(p.current);var keep_face=int(p.facing)
	var bonus=int(attacker.get("sprint_mod",0))
	var now_w=_hit(game,a,i,m_att,attacker.cell,false,bonus)
	var best="pass";var best_w=now_w
	for id in opts:
		if id=="pass":continue
		p.current=id
		var blue: Array=game.move(p).get("blue",[])
		var side=posmod(BloodRules.direction(p.cell,attacker.cell)-keep_face,6)
		if id.begins_with("parry") and not side in blue:   # come nelle regole: si gira di un lato verso il lato blu
			for d in [1,-1]:
				if posmod(side-d,6) in blue:p.facing=posmod(keep_face+d,6);break
		var w=_hit(game,a,i,m_att,attacker.cell,false,bonus)+(1.0 if id=="dematerialize" else 0.0)
		p.facing=keep_face
		if w<best_w:best_w=w;best=id
	p.current=keep_cur
	if best=="pass":return "pass"
	var saved=_life_value(game,i,now_w)-_life_value(game,i,best_w)
	# quanto vale la mossa che si perderebbe: quella che ho nel sacchetto, giocata adesso
	var planned=_planned(game,i);var keep=1.0
	if planned!="":
		var stay_v=_place(game,i,p.cell,int(p.facing),game.move(p))
		keep=maxf(0.5,float(_best(game,i,planned,false)[0])-stay_v)
		_begin(game,i)
	return best if saved*float(K.react)*1.25>keep else "pass"

static func opportunity(game: BloodRules,i: int) -> String:
	_begin(game,i)
	var p=game.state.fighters[i]
	if p.guarding and not game.targets(i).is_empty():return "guard"
	if p.current=="concentrate":
		# concentrato: può lanciare adesso invece di aspettare. Lo fa se la magia rende più del restare concentrato
		var stay=_place(game,i,p.cell,int(p.facing),game.move(p))+_concentrate_value(game,i)
		var best=stay+float(K.opp);var choice="pass"
		for id in game.legal_moves(i):
			var m=game.move(p,str(id))
			if not m.get("spell",false) or game.targets(i,str(id)).is_empty():continue
			if m.id=="summon" and game.own_golem(i)>=0:continue
			var v=float(_best_spell(game,i,m,false)[0])
			if v>best:best=v;choice=str(id)
		return choice
	return "pass"

# ------------------------------------------------------------------ schieramento e inciampi
static func deploy(game: BloodRules,i: int) -> Dictionary:
	# in formazione: i combattenti davanti (verso gli ingressi avversari), maghi e arcieri dietro, tutti vicini
	var p=game.state.fighters[i];var team=int(p.team);var free=game.entry_cells(team)
	var foes=game.start_cells(1-team)
	if free.is_empty():return {"cell":"","facing":0}
	var ranged=_is_mage(game,p) or game.definition(p).moves.has("shoot")
	var best=-INF;var cell=str(free[0])
	for k in free:
		var near=99.0
		for e in foes:near=minf(near,float(BloodRules.distance(k,e)))
		var v=near*(1.0 if ranged else -1.0)
		for q in game.state.fighters:
			if int(q.team)==team and str(q.cell)!="":v-=float(BloodRules.distance(k,q.cell))*.4
		if v>best:best=v;cell=k
	var facing=0 if team==0 else 3
	return {"cell":cell,"facing":facing}
static func stumble(game: BloodRules) -> String:
	# inciampo nello sprint: tra le celle del percorso, quella dove restare sbilanciati costa meno
	var s=game.state.pending;var i=int(s.actor);_begin(game,i)
	var p=game.state.fighters[i];var mm=game.definition(p).moves.get("unbalanced",game.move(p))
	var best=-INF;var cell=str(s.path.back())
	for k in s.path:
		var v=_place(game,i,str(k),int(p.facing),mm)
		if v>best:best=v;cell=str(k)
	return cell

# ------------------------------------------------------------------ gorgo e fuoco vivente
# A fine turno il mago sposta il suo effetto (gorgo o fuoco vivente) di 1-6 esagoni nella direzione scelta:
# si sceglie quella che in media travolge più nemici e meno amici, altrimenti verso il nemico più vicino.
static func effect_facing(game: BloodRules) -> int:
	var e=game.state.effects[game.state.upkeep[0]];var owner=int(e.owner);var team=_team(game,owner)
	var best=-INF;var choice=int(game.state.fighters[owner].facing)
	for f in 6:
		var score=0.0;var cell=str(e.cell);var path=[]
		for step in 6:
			var nxt=BloodRules.neighbor(cell,f)
			if not game.cells.has(nxt):break
			cell=nxt;path.append(cell)
		if path.is_empty():continue
		for roll in range(1,7):   # media sui sei risultati del dado
			var v=0.0
			for k in mini(roll,path.size()):
				var o=game.at(path[k])
				if o==-1:continue
				var enemy=int(game.state.fighters[o].team)!=team
				v+=(3.0 if enemy else -4.0)
			var end=path[mini(roll,path.size())-1]
			for j in _enemies(game,owner):   # dove si ferma conta: il turno dopo minaccia chi gli sta accanto
				var d=BloodRules.distance(end,game.state.fighters[j].cell)
				if d<=2:v+=1.0/float(d+1)
			score+=v/6.0
		var near=99
		for j in _enemies(game,owner):near=mini(near,BloodRules.distance(path.back(),game.state.fighters[j].cell))
		score-=float(near)*.05
		if score>best:best=score;choice=f
	return choice
