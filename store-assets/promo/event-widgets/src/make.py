"""Картинки события App Store про виджеты: python3 make.py → ../event-card.png, ../event-details.png.
Виджеты (*.png рядом) — RatesWidgetView из ios/FIXXEWidget, снятый ImageRenderer в 6x на листе ЕЦБ."""
import math, pathlib, subprocess
HERE = pathlib.Path(__file__).resolve().parent
def waves(w,h,cols,y0,amp):
    o=[]
    n=len(cols)
    for i,(c1,c2) in enumerate(cols):
        base=h*(y0+(1-y0)*i/n*1.02); a=amp*h*(1-.35*i/n)
        pts=[(x,base+a*math.sin(x/w*math.pi*1.5+i*.75+.3)+a*.45*math.sin(x/w*math.pi*3.1-i*.6)) for x in range(0,w+21,20)]
        d="M"+" L".join(f"{x:.0f},{y:.1f}" for x,y in pts)+f" L{w+20},{h} L0,{h}Z"
        o.append(f'<linearGradient id="g{i}" x1="0" y1="0" x2=".7" y2="1"><stop offset="0" stop-color="{c1}"/><stop offset=".75" stop-color="{c2}"/></linearGradient><path d="{d}" fill="url(#g{i})" filter="url(#s)"/>')
    return f'<svg width="{w}" height="{h}" style="position:absolute;inset:0"><defs><filter id="s" x="-10%" y="-20%" width="120%" height="140%"><feDropShadow dx="0" dy="-10" stdDeviation="26" flood-color="#010610" flood-opacity=".55"/></filter></defs>'+"".join(o)+'</svg>'
COL=[("#3f8fe0","#12407c"),("#2b74c4","#0d3468"),("#1d5ba3","#0a2852"),("#154782","#081f41"),("#0f3666","#061732"),("#0a2850","#040f22")]
CSS='''*{margin:0}body{width:%dpx;height:%dpx;overflow:hidden;position:relative;background:linear-gradient(160deg,#0c2a52 0%%,#0a1d3a 55%%,#050d1c 100%%)}
.sun{position:absolute;border-radius:50%%;filter:blur(90px)}
.st{position:absolute;inset:0;perspective:%dpx}.g{position:absolute;transform-style:preserve-3d}
.g img{position:absolute;display:block;filter:drop-shadow(0 38px 46px rgba(0,6,18,.62)) drop-shadow(0 4px 10px rgba(0,6,18,.5))}'''
def page(name,w,h,sun,g,imgs,y0,amp,persp):
    im="".join(f'<img src="{n}.png" style="left:{x}px;top:{y}px;width:{iw}px;transform:translateZ({z}px)">' for n,x,y,iw,z in imgs)
    open(HERE/f"{name}.html","w").write(f'<meta charset=utf-8><style>{CSS%(w,h,persp)}</style><body><div class=sun style="{sun}"></div>{waves(w,h,COL,y0,amp)}<div class=st><div class=g style="{g}">{im}</div></div>')
    subprocess.run(["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome","--headless=new","--hide-scrollbars","--force-device-scale-factor=2",f"--window-size={w},{h}",f"--screenshot={HERE}/{name}-raw.png",f"file://{HERE}/{name}.html"],stderr=subprocess.DEVNULL,check=True)
    from PIL import Image
    i=Image.open(HERE/f"{name}-raw.png").convert("RGB"); assert i.size==(2*w,2*h),i.size; i.save(HERE.parent/f"{name}.png",optimize=True)
    for t in (f"{name}-raw.png",f"{name}.html"): (HERE/t).unlink()
sun1="left:1180px;top:-330px;width:900px;height:760px;background:#3d8fe8;opacity:.55"
page("event-card",1920,1080,sun1,"left:165px;top:120px;width:1590px;height:520px;transform:rotateX(12deg) rotateY(-13deg) rotateZ(3deg)",
 [("medium-dark",0,0,1060,0),("small2-light",1105,0,495,50)],.42,.07,2800)
sun2="left:420px;top:-260px;width:900px;height:900px;background:#3d8fe8;opacity:.5"
page("event-details",1080,1920,sun2,"left:110px;top:230px;width:860px;height:1000px;transform:rotateX(12deg) rotateY(-14deg) rotateZ(4deg)",
 [("small-dark",0,0,410,40),("small2-light",450,0,410,70),("medium-dark",0,460,860,20)],.34,.05,2600)
