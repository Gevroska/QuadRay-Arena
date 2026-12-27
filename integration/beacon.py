# SPDX-License-Identifier: GPL-2.0-or-later
"""Original synthetic Relay agent settings."""
def files():
    cfg={"scripts/bots.txt":'{ name Beacon model relay/default headmodel relay/default aifile bots/beacon.c gender neuter }'}
    def insert(k,v):cfg["botfiles/"+k]=v
    for name in ("syn","match","rnd","rchat"):insert(name+".c","// No language rules for this offline bot.\n")
    insert("bots/signals.c",'chat "relay" { type "game_enter" { "Link established."; } }')
    traits={0:'"Beacon"',1:'"it"',2:0.74,3:'"bots/arm.wt"',4:0.45,5:240.0,6:0.18,
            21:'"bots/signals.c"',22:'"relay"',23:300,36:0.08,37:0.2,38:0.0,39:0.0,40:'"bots/route.wt"',
            41:0.91,42:0.43,43:0.67,44:0.05,45:0.6,46:0.93,47:0.89,48:0.0}
    for i in range(7,21):traits[i]=0.79
    block="\n".join(f"{i} {traits.get(i,0.0)}" for i in range(49))
    character="\n".join(f"skill {j} {{\n{block}\n}}" for j in (1,2,3,4,5))
    for k in ("bots/beacon.c","bots/default_c.c"):insert(k,character)
    arms=[];weights=[]
    for number,name,inv,ammo,speed,damage,radius,rate,score in (
            (1,"fork",4,0,0,50,0,.4,4),
            (2,"rivet",6,19,0,7,0,.1,65),
            (3,"scatter",5,18,0,10,0,1.0,78),
            (5,"boost",8,23,900,100,120,.8,99),
            (8,"pulse",11,21,2000,20,20,.1,87)):
        arms.append(f'projectileinfo {{ name "p{number}" damage {damage} radius {radius} damagetype {3 if radius else 1} }}')
        arms.append(f'weaponinfo {{ number {number} name "{name}" weaponindex {inv} projectile "p{number}" numprojectiles {11 if number==3 else 1} speed {speed} ammoamount {int(ammo>0)} ammoindex {ammo} reload {rate} offset {{ 14, 0, 0 }} }}')
        when=f"return {score};"
        if ammo:when=f"switch({ammo}) {{ case 1: return 0; default: {when} }}"
        weights.append(f'weight "{name}" switch({inv}) {{ case 1: return 0; default: {when} }}')
    insert("weapons.c","\n".join(arms))
    insert("bots/arm.wt","\n".join(weights))
    items=[];logic=[]
    for classname,index,inventory,seconds,score,ceiling in (
        ("item_armor_shard",1,1,25,40,170),("item_armor_combat",2,1,25,92,155),
        ("item_health",5,29,35,102,100),("item_health_large",6,29,35,118,100),
        ("weapon_rocketlauncher",12,8,5,150,1),("weapon_plasmagun",15,11,5,102,1),
        ("weapon_shotgun",9,5,5,95,1),("ammo_rockets",23,23,40,75,18),
        ("ammo_shells",18,18,40,40,15),("ammo_cells",21,21,40,45,95),
        ("weapon_machinegun",10,6,5,60,1),("ammo_bullets",19,19,40,60,100)):
        items.append(f'iteminfo "{classname}" {{ name "{classname}" modelindex {index} index {inventory} respawntime {seconds} mins {{ -15, -15, -15 }} maxs {{ 15, 15, 15 }} }}')
        logic.append(f'weight "{classname}" switch({inventory}) {{ case {ceiling}: return {score}; default: return 0; }}')
    insert("items.c","\n".join(items))
    insert("bots/route.wt","\n".join(logic))
    return {k:(v+"\n").encode("ascii") for k,v in cfg.items()}
