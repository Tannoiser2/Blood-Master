# Sfida a coppie speculari tra BloodAI e la versione di riferimento (tests/ai_baseline.gd):
# stessa partita giocata due volte con le IA scambiate di squadra.
# LINEUP=0..9 GAMES=200 SCEN=libero|frontale godot --headless -s tests/ai_duel.gd
# ASYM=1: squadre diverse tra loro; SELF=1: la nuova IA contro se stessa (durata delle partite, stalli)
extends SceneTree
# REF=1: contro una copia di riferimento della nuova IA (tests/ai_ref.gd: scripts/ai.gd senza la riga class_name), per provare un ritocco
var OldAI=load("res://tests/ai_ref.gd" if OS.get_environment("REF")!="" and FileAccess.file_exists("res://tests/ai_ref.gd") else "res://tests/ai_baseline.gd")
const LINEUPS=[["gascor","anteos","ut","shannon"],["nuchra","ramok","zenyo","shaara"],["kylvia","zak","gascor","anteos"],
	["gandy","thorn","gascor","anteos"],["sanguinaria","ziggy","shannon","ramok"],["gandy","ziggy","sanguinaria","thorn"],
	["gascor","sanguinaria","anteos","gandy","kylvia","zak"],["ut","nuchra","gandy","thorn","zenyo","shaara","kylvia","zak"],
	["gascor","anteos","shannon","ramok","zenyo","shaara"],["ut","nuchra","sanguinaria","ziggy","gascor","anteos","kylvia","zak"]]
# squadre speculari (gli stessi personaggi da una parte e dall'altra): conta solo come si gioca
const MIRROR=[["gascor","ut"],["zenyo","ramok","nuchra"],["gandy","gascor","anteos"],["thorn","shannon","ut"],["sanguinaria","ziggy","gascor"],
	["kylvia","gascor","ut"],["gandy","sanguinaria","gascor","shannon"],["ut","gascor","shannon","zenyo"],["ziggy","thorn","anteos","zak"],["nuchra","shaara","ramok","anteos","kylvia"]]
func _init() -> void:
	var only=OS.get_environment("LINEUP");var n=int(OS.get_environment("GAMES")) if OS.get_environment("GAMES")!="" else 120
	var scen=OS.get_environment("SCEN") if OS.get_environment("SCEN")!="" else "libero"
	var self_play=OS.get_environment("SELF")!=""   # la nuova IA contro se stessa (durata delle partite)
	var per={};var new_wins=0;var old_wins=0;var draws=0;var turns=0;var t0=Time.get_ticks_msec()
	for g in n:
		var pair=g/2+1+int(OS.get_environment("SEED0"))
		var asym=OS.get_environment("ASYM")!=""
		var li=pair%(LINEUPS.size() if asym else MIRROR.size()) if only=="" else int(only)
		var chars=LINEUPS[li] if asym else []
		if not asym:
			for c in MIRROR[li]:chars.append(c);chars.append(c)
		var new_team=g%2
		var r=BloodRules.new();var roster=[]
		for i in chars.size():roster.append({"character":chars[i],"team":i%2,"controller":"ai"})
		r.new_game(roster,scen,pair,8)
		var steps=0
		while r.state.phase!="finished" and r.state.turn<45 and steps<20000:
			steps+=1
			match r.state.phase:
				"deploy":
					var i=int(r.state.active);var team=int(r.state.fighters[i].team)
					if team==new_team or self_play:
						var d=BloodAI.deploy(r,i);r.deploy(d.cell,d.facing)
					elif OldAI.has_method("deploy"):
						var d=OldAI.deploy(r,i);r.deploy(d.cell,d.facing)
					else:
						var entries=r.entry_cells(team);r.deploy(entries[i%entries.size()],0 if team==0 else 3)
				"planning":
					for i in r.needs_plan():
						var nw=int(r.state.fighters[i].team)==new_team or self_play
						r.plan(i,BloodAI.choose_move(r,i) if nw else OldAI.choose_move(r,i))
					r.reveal()
				"draw":r.draw_next()
				"acting":
					var a=int(r.state.active);var fa=r.state.fighters[a]
					var tm=int(fa.team) if int(fa.get("controller_by",-1))<0 else int(r.state.fighters[int(fa.controller_by)].team)
					var c=BloodAI.command(r,a) if tm==new_team or self_play else OldAI.command(r,a)
					if not r.act(c):
						push_error("comando rifiutato: %s %s %s"%[fa.character,fa.current,c]);r.act({"pass":true,"facing":int(fa.facing)})
				"opportunity":
					var j=int(r.state.pending.reactors[0])
					r.opportunity(BloodAI.opportunity(r,j) if int(r.state.fighters[j].team)==new_team or self_play else OldAI.opportunity(r,j))
				"reaction":
					var j=int(r.state.pending.reactors[0])
					r.react(BloodAI.reaction(r,j) if int(r.state.fighters[j].team)==new_team or self_play else OldAI.reaction(r,j))
				"stumble":
					var j=int(r.state.pending.actor)
					r.choose_stumble(BloodAI.stumble(r) if int(r.state.fighters[j].team)==new_team or self_play else (OldAI.stumble(r) if OldAI.has_method("stumble") else r.state.pending.path.back()))
				"upkeep":r.advance_effect(BloodAI.effect_facing(r))
		var key=str(li);if not per.has(key):per[key]=[0,0,0]
		turns+=int(r.state.turn)
		if r.state.phase=="finished" and int(r.state.winner)==new_team:new_wins+=1;per[key][0]+=1
		elif r.state.phase=="finished" and int(r.state.winner)>=0:old_wins+=1;per[key][1]+=1
		else:draws+=1;per[key][2]+=1
	var ks=per.keys();ks.sort()
	for k in ks:print("formazione %s %s: nuova %d, vecchia %d, altre %d"%[k,"/".join(LINEUPS[int(k)] if OS.get_environment("ASYM")!="" else MIRROR[int(k)]),per[k][0],per[k][1],per[k][2]])
	print("NUOVA IA vince %d, vecchia %d, altre %d su %d (%.0f%%) · turni medi %.1f · %.1f s" % [new_wins,old_wins,draws,n,100.0*new_wins/maxf(1.0,new_wins+old_wins),float(turns)/n,(Time.get_ticks_msec()-t0)/1000.0])
	quit()
