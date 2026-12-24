extends SceneTree
func _init() -> void:
	var worst=0.0;var tot=0.0;var n=0;var worst_c=0.0
	for seed_n in range(1,5):
		var chars=["ut","nuchra","gandy","thorn","sanguinaria","ziggy","kylvia","zak","zenyo","shaara","gascor","anteos"]
		var r=BloodRules.new();var roster=[]
		for i in chars.size():roster.append({"character":chars[i],"team":i%2,"controller":"ai"})
		r.new_game(roster,"frontale",seed_n,8);var steps=0
		while r.state.phase!="finished" and r.state.turn<30 and steps<20000:
			steps+=1
			match r.state.phase:
				"deploy":
					var d=BloodAI.deploy(r,int(r.state.active));r.deploy(d.cell,d.facing)
				"planning":
					for i in r.needs_plan():
						var t=Time.get_ticks_usec();var mv=BloodAI.choose_move(r,i);var dt=(Time.get_ticks_usec()-t)/1000.0
						worst=maxf(worst,dt);tot+=dt;n+=1;r.plan(i,mv)
					r.reveal()
				"draw":r.draw_next()
				"acting":
					var a=int(r.state.active);var t=Time.get_ticks_usec();var c=BloodAI.command(r,a);worst_c=maxf(worst_c,(Time.get_ticks_usec()-t)/1000.0)
					if not r.act(c):print("RIFIUTATO ",r.state.fighters[a].character," ",r.state.fighters[a].current," ",c);r.act({"pass":true,"facing":int(r.state.fighters[a].facing)})
				"opportunity":r.opportunity(BloodAI.opportunity(r,int(r.state.pending.reactors[0])))
				"reaction":r.react(BloodAI.reaction(r,int(r.state.pending.reactors[0])))
				"stumble":r.choose_stumble(BloodAI.stumble(r))
				"upkeep":r.advance_effect(BloodAI.effect_facing(r))
		print("seme ",seed_n," fase ",r.state.phase," turno ",r.state.turn," vincitore ",r.state.get("winner",-9))
	print("scelta pedina: media %.1f ms, peggiore %.1f ms; comando peggiore %.1f ms (%d scelte)"%[tot/maxf(1,n),worst,worst_c,n])
	quit()
