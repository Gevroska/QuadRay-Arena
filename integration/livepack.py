# SPDX-License-Identifier: GPL-2.0-or-later
"""Local compatibility loader. No commercial content copied into the support pack."""
from pathlib import Path
import hashlib,struct,zipfile,os,sys
import re
import beacon

if not __debug__:
    raise RuntimeError("Enable validation.")

def assemble(folder,lab,packs):
    assert not os.environ.get("QUADRAY_DATA")
    assert folder.resolve()==folder and not folder.exists()
    sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"tools"))
    from world import inspect_47
    checked={}
    reticles=set()
    for p in packs:
        assert p.resolve()==p and p.stat().st_nlink==1 and str(p).isascii()
        with zipfile.ZipFile(p) as z:
            for info in z.infolist():
                key=info.filename.lower()
                if re.fullmatch(r"gfx/(?:2d/)?(?:crosshairs/)?crosshair[0-9]+\.(?:png|tga|jpg)",key):
                    reticles.add(key)
                if key in ("maps/campgrounds.bsp","maps/campgrounds.aas"):
                    assert key not in checked and info.file_size < 80000000
                    checked[key]=z.read(info)
    inspect_47(checked["maps/campgrounds.bsp"])
    nav=checked["maps/campgrounds.aas"]
    assert nav.startswith(b"EAAS\x05\x00\x00\x00") and len(nav)>1024
    assets=beacon.files()
    assets["scripts/bots.txt"]=assets["scripts/bots.txt"].replace(b"relay/default",b"visor/default")
    assert reticles
    aim=min(reticles,key=lambda n:(int(re.search(r"([0-9]+)\.",n)[1])!=1,len(n),n))
    assets["scripts/qr_sight.shader"]=("gfx/2d/crosshaira\n{\n nopicmip\n nomipmaps\n {\n clampmap "+aim+"\n blendFunc blend\n rgbGen vertex\n alphaGen vertex\n }\n}\n").encode("ascii")
    assets["default.cfg"]=b"seta model sarge/default\nseta headmodel sarge/default\nseta bot_nochat 1\nseta s_musicvolume 0\nseta cg_draw3dIcons 0\nseta cg_drawCrosshair 1\nseta com_blood 0\n"
    vm=lab/"io-build"/"Debug"/"baseq3"/"vm"
    for name in ("cgame.qvm","qagame.qvm","ui.qvm"):
        f=vm/name
        assert f.resolve()==f and f.stat().st_nlink==1
        data=f.read_bytes()
        assert len(data)>65536 and struct.unpack_from("<I",data)[0] in (0x12721444,0x12721445)
        assets["vm/"+name]=data
    folder.mkdir(parents=True)
    file=folder/"rules.pk3"
    with zipfile.ZipFile(file,"x",compression=zipfile.ZIP_DEFLATED) as z:
        for name,value in sorted(assets.items()):
            assert name.startswith(("botfiles/","vm/")) or name in ("default.cfg","scripts/bots.txt","scripts/qr_sight.shader")
            entry=zipfile.ZipInfo(name)
            entry.compress_type=zipfile.ZIP_DEFLATED
            z.writestr(entry,value)
    with zipfile.ZipFile(file) as z:assert z.testzip() is None and set(z.namelist())==set(assets)
    return hashlib.sha256(file.read_bytes()).hexdigest(),packs
