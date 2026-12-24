# Cronaca di una partita tra IA: pedine scelte, comandi e registro. CHARS=a,b,c,d SEED=3 godot --headless -s tests/ai_trace.gd
extends SceneTree
const OldAI=preload("res://tests/ai_baseline.gd")
func _init() -> void:
	var chars=OS.get_environment("CHARS").split(",") if OS.get_environment("CHARS")!="" else PackedStringArray(["gascor","anteos","ut","shannon"])
	var seed_n=int(OS.get_environment("SEED")) if OS.get_environment("SEED")!="" else 1
	var r=BloodRules.new();var roster=[]
	for i in chars.size():roster.append({"character":chars[i],"team":i%2,"controller":"ai"})
	r.new_game(roster,OS.get_environment("SCEN") if OS.get_environment("SCEN")!="" else "libero",seed_n,8)
	var steps=0;var seen=0;var old=int(OS.get_environment("OLD")) if OS.get_environment("OLD")!="" else -1
	while r.state.phase!="finished" and r.state.turn<45 and steps<12000:
		steps+=1
		match r.state.phase:
			"deploy":
				var i=int(r.state.active);var dd=BloodAI.deploy(r,i);r.deploy(dd.cell,dd.facing)
			"planning":
				var line="== T%d  " % r.state.turn
				for i in r.state.fighters.size():
					var p=r.state.fighters[i]
					if p.alive:line+="%s%d[%s f%d hp%d fa%d m%d%s%s] " % [str(p.character).substr(0,4),int(p.team),p.cell,int(p.facing),int(p.hp),int(p.fatigue),int(p.magic),"U" if p.unbalanced else "","D" if p.down else ""]
				print(line)
				var pl=""
				for i in r.needs_plan():
					var mv=OldAI.choose_move(r,i) if int(r.state.fighters[i].team)==old else BloodAI.choose_move(r,i);r.plan(i,mv);pl+=str(r.state.fighters[i].character).substr(0,4)+":"+mv+" "
				print("   piani: ",pl)
				r.reveal()
			"draw":r.draw_next()
			"acting":
				var a=int(r.state.active);var c=OldAI.command(r,a) if int(r.state.fighters[a].team)==old else BloodAI.command(r,a)
				print("   > ",r.state.fighters[a].character," ",r.state.fighters[a].current," ",c)
				if not r.act(c):print("   !! RIFIUTATO");r.act({"pass":true,"facing":int(r.state.fighters[a].facing)})
			"opportunity":
				var j=int(r.state.pending.reactors[0]);var o=OldAI.opportunity(r,j) if int(r.state.fighters[j].team)==old else BloodAI.opportunity(r,j)
				if o!="pass":print("   * ",r.state.fighters[j].character," interviene: ",o)
				r.opportunity(o)
			"reaction":
				var j=int(r.state.pending.reactors[0]);r.react(OldAI.reaction(r,j) if int(r.state.fighters[j].team)==old else BloodAI.reaction(r,j))
			"stumble":r.choose_stumble(BloodAI.stumble(r))
			"upkeep":r.advance_effect(BloodAI.effect_facing(r))
		while seen<r.state.log.size():
			var s=str(r.state.log[seen]);seen+=1
			if not s.begins_with("Turno") and not "rivela" in s:print("      ",s)
	print("FINE fase ",r.state.phase," vincitore ",r.state.get("winner",-9)," turno ",r.state.turn)
	quit()
