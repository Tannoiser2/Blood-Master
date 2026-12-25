# Quanto ci mette l'IA ad arrivare a contatto: turno del primo contatto e della prima ferita, e quante pedine
# "ferme" gioca (guardia in attesa, parate e schivate sul posto). SCEN=frontale GAMES=20 godot --headless -s tests/ai_contact.gd
extends SceneTree
const TEAMS=[["gascor","ut","shannon"],["anteos","ramok","nuchra"],["gascor","kylvia","zenyo","ut"],["anteos","zak","shaara","nuchra"],["gandy","gascor","shannon"],["thorn","anteos","ramok"]]
func _init() -> void:
	var n=int(OS.get_environment("GAMES")) if OS.get_environment("GAMES")!="" else 20
	var scen=OS.get_environment("SCEN") if OS.get_environment("SCEN")!="" else "frontale"
	var contact=0.0;var wound=0.0;var idle=0;var acts=0;var turns=0.0;var war=0.0
	for g in n:
		var a=TEAMS[(g%3)*2];var b=TEAMS[(g%3)*2+1];var r=BloodRules.new();var roster=[]
		for i in a.size():roster.append({"character":a[i],"team":0,"controller":"ai"});roster.append({"character":b[i],"team":1,"controller":"ai"})
		r.new_game(roster,scen,g+1,8);var steps=0;var c_turn=-1;var w_turn=-1;var hp0=-1;var war_turn=-1
		while r.state.phase!="finished" and r.state.turn<40 and steps<20000:
			steps+=1
			if war_turn<0 and r.state.get("war",true) and r.state.phase=="planning":war_turn=int(r.state.turn)
			match r.state.phase:
				"deploy":
					var d=BloodAI.deploy(r,int(r.state.active));r.deploy(d.cell,d.facing)
				"planning":
					for i in r.needs_plan():r.plan(i,BloodAI.choose_move(r,i))
					r.reveal()
				"draw":r.draw_next()
				"acting":
					var i=int(r.state.active);var p=r.state.fighters[i];var c=BloodAI.command(r,i);var before=str(p.cell)
					acts+=1
					if c.get("wait",false) or c.get("pass",false) or (str(c.get("target",""))==before and r.move(p).get("attack")==null and not r.move(p).get("spell",false)):idle+=1
					if not r.act(c):r.act({"pass":true,"facing":int(p.facing)})
				"opportunity":r.opportunity(BloodAI.opportunity(r,int(r.state.pending.reactors[0])))
				"reaction":r.react(BloodAI.reaction(r,int(r.state.pending.reactors[0])))
				"stumble":r.choose_stumble(BloodAI.stumble(r))
				"upkeep":r.advance_effect(BloodAI.effect_facing(r))
			var hp=0
			for p in r.state.fighters:hp+=int(p.hp) if p.alive else 0
			if hp0<0 or r.state.phase=="deploy":hp0=hp
			if w_turn<0 and hp<hp0:w_turn=int(r.state.turn)
			if c_turn<0 and r.state.phase!="deploy":
				for x in r.state.fighters:
					for y in r.state.fighters:
						if x.alive and y.alive and x.cell!="" and y.cell!="" and int(x.team)!=int(y.team) and BloodRules.distance(x.cell,y.cell)==1:c_turn=int(r.state.turn)
		contact+=float(c_turn if c_turn>0 else 40);wound+=float(w_turn if w_turn>0 else 40);turns+=float(r.state.turn);war+=float(war_turn)
	print("guerra dal turno %.1f · primo contatto al turno %.1f · prima ferita al turno %.1f · partita di %.1f turni · azioni ferme %d%%"%[war/n,contact/n,wound/n,turns/n,100*idle/maxi(1,acts)])
	quit()
