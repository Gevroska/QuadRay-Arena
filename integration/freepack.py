# SPDX-License-Identifier: GPL-2.0-or-later
"""Assemble a local synthetic Free test from approved inputs in memory."""
from pathlib import Path
import math,io,zipfile,os,wave,random,hashlib,struct,sys,re
import beacon

if not __debug__:
    raise RuntimeError("Enable validation.")

def effect(name):
    """Brief mechanical transients, no sampled audio or music."""
    bass=any(k in name for k in ("boom","expl","rocket","death"))
    metallic=any(k in name for k in ("pickup","item","weapon","ar1","shot"))
    span=.36 if bass else (.145 if metallic else .09)
    rng=random.Random(name)
    stream=io.BytesIO()
    with wave.open(stream,"wb") as w:
        w.setparams((1,2,22050,0,"NONE","not compressed"))
        raw=bytearray()
        low=prev=0.0
        for n in range(int(22050*span)):
            t=n/22050
            u=t/span
            x=rng.uniform(-1,1)
            low+= (.086 if bass else .34)*(x-low)
            click=math.sin((95 if bass else (850 if metallic else 180))*math.tau*t*(1-.38*u))
            snap=(x-prev)*.08
            prev=x
            out=math.exp(-6*u)*(low+click*.28+snap)
            raw.extend(struct.pack("<h",int(max(-1,min(1,out))*17500)))
        w.writeframes(raw)
    return stream.getvalue()

def pack(folder,lab,build,target):
    assert not os.environ.get("QUADRAY_DATA")
    assert folder.resolve()==folder and not folder.exists()
    sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"tools"))
    import arena,avatars,glyphs
    assets={}
    for group in (arena.resources(),avatars.resources(),glyphs.resources(),beacon.files()):
        for key,value in group.items():
            assert key.lower() not in assets,key
            assets[key.lower()]=value
    for name,value in list(assets.items()):
        if name.startswith("gfx/2d/numbers/") and not name.endswith("_32b.tga"):
            assets[name[:-4]+"_32b.tga"]=value
    nav=build/"relay"/"maps"
    assert nav.resolve()==nav and (nav/"relay.bsp").read_bytes()==assets["maps/relay.bsp"]
    aas=(nav/"relay.aas").read_bytes()
    assert len(aas)>1000 and aas[:4]==b"EAAS"
    assets["maps/relay.aas"]=aas
    vm=lab/"io-build"/"Debug"/"baseq3"/"vm"
    assert vm.resolve()==vm
    for name in ("cgame.qvm","qagame.qvm","ui.qvm"):
        f=vm/name
        assert f.resolve()==f and f.stat().st_nlink==1
        data=f.read_bytes()
        assert len(data)>65536 and struct.unpack_from("<I",data)[0] in (0x12721444,0x12721445)
        assets["vm/"+name]=data
    assets["default.cfg"]=b"seta model relay/default\nseta headmodel relay/default\nseta team_model relay/default\nseta team_headmodel relay/default\nseta bot_nochat 1\nseta s_musicvolume 0\nseta cg_draw3dIcons 0\nseta cg_drawCrosshair 1\nseta cg_brassTime 0\n"
    assets["scripts/relay.arena"]=b'{ map relay longname "Relay" type "ffa" }\n'
    # Extract virtual lookup keys only from the pinned GPL module source.
    # No engine or game data is used as the source for art or sound.
    from integrity import media_sources
    inputs=media_sources(build,target)
    text="\n".join(f.read_text(errors="ignore") for f in inputs)
    names=set(re.findall(r'"((?:models|sound)/[A-Za-z0-9_./-]+\.(?:md3|wav))"',text,re.I))
    for raw in sorted(names):
        name=raw.lower()
        if name in assets or ".." in name or "music" in name:continue
        if name.endswith(".wav"):
            assets[name]=effect(name)
        elif name.startswith("models/weapons2/"):
            kind=next((k for k in ("hand","barrel","flash") if name.endswith("_"+k+".md3")),"weapon")
            assets[name]=avatars.prop(kind)
            if kind=="weapon":
                for k in ("hand","barrel","flash"):assets[name[:-4]+"_"+k+".md3"]=avatars.prop(k)
        else:
            kind=next((k for k in ("health","armor","ammo") if "/"+k+"/" in name),"pickup")
            assets[name]=avatars.prop(kind)
    for label in re.findall(r'"\*([A-Za-z0-9_.-]+\.wav)"',text):
        name="sound/player/relay/"+label.lower()
        assets[name]=effect(name)
    for stem in ("step","clank","splash","wade","swim","flesh","mech","energy","boot"):
        for i in range(1,5):
            name="sound/player/footsteps/"+stem+str(i)+".wav"
            assets[name]=effect(name)
    for s in ("items/damage2","items/airout","player/fry",*(f"misc/menu{i}" for i in range(1,5))):
        name=f"sound/{s}.wav"
        assets[name]=effect(name)
    # Native glow and decal stages use procedural masks, never sampled art.
    definitions=[]
    for typ,shade in (("soft",255),("ink",15)):
        buf=bytearray(struct.pack("<BBB5xHHHHBB",0,0,2,0,0,64,64,32,8))
        for y in range(64):
            for x in range(64):
                r=math.hypot(x-31.5,y-31.5)/32
                buf.extend((shade,shade,shade,int(205*max(0,1-r*r)**2)))
        assets[f"gfx/relay/{typ}.tga"]=bytes(buf)
    for name in ("markShadow","wake","bloodMark","gfx/damage/bullet_mrk","gfx/damage/burn_med_mrk","gfx/damage/hole_lg_mrk","gfx/damage/plasma_mrk","smokePuff","smokePuffRagePro","shotgunSmokePuff","bloodTrail","railCore","railDisc","plasmaBall","rocketExplosion","grenadeExplosion","bulletExplosion","plasmaExplosion","spark","lightningBolt","waterBubble"):
        typ="ink" if name.startswith(("mark","gfx/","blood")) else "soft"
        definitions.append(name+"\n{\n cull disable\n polygonOffset\n {\n clampmap gfx/relay/"+typ+".tga\n blendFunc blend\n rgbGen vertex\n alphaGen vertex\n }\n}\n")
    for name,color in (("sprites/plasma1","0.20 0.83 1.00"),("gfx/misc/tracer","1.00 0.72 0.22"),("bloodExplosion","0.95 0.36 0.05"),("railExplosion","0.31 0.94 1.00"),("bfgExplosion","0.47 0.98 0.30")):
        definitions.append(name+"\n{\n cull disable\n {\n clampmap gfx/relay/soft.tga\n blendFunc GL_SRC_ALPHA GL_ONE\n rgbGen const ( "+color+" )\n alphaGen vertex\n }\n}\n")
    assets["scripts/relay.shader"]="\n".join(definitions).encode("ascii")
    assert not any(name.endswith((".dll",".exe",".so",".ogg",".mp3")) for name in assets)
    folder.mkdir(parents=True)
    file=folder/"relay.pk3"
    with zipfile.ZipFile(file,"x",compression=zipfile.ZIP_DEFLATED) as z:
        for name,value in sorted(assets.items()):
            assert re.fullmatch("[a-z0-9_./-]+",name) and ".." not in name and not name.startswith("/") and value,name
            entry=zipfile.ZipInfo(name)
            entry.compress_type=zipfile.ZIP_DEFLATED
            z.writestr(entry,value)
    with zipfile.ZipFile(file) as z:
        assert z.testzip() is None and set(z.namelist())==set(assets)
    return hashlib.sha256(file.read_bytes()).hexdigest()
