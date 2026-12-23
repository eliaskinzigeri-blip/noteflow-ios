# Référence Python de ios/NoteFlow/SchemaDetector.swift (même algorithme, pour le mettre au point sur des photos).
# Usage : python3 scripts/schemas.py page1.jpg [lignes1.json] …  (aucune photo n'est gardée dans le dépôt)
# lignes.json : lignes déjà lues, [{"b": [[x, y], …] (ligne de base, 0…1), "t": texte, "c": sûreté}, …]
import json, sys
import cv2
import numpy as np
from PIL import Image, ImageOps

SIDE = 1000

def runs(m,L,ax):
    k=np.ones((1,L) if ax else (L,1),np.uint8); return cv2.morphologyEx(m,cv2.MORPH_OPEN,k)
RULE=lambda rg,md,gc,T,v,w,h,tf: rg<.8 or tf>.35 or md<1.42*T or (v>.62 and h>3*w)
def table(a,b):
    """au moins 3 longs traits droits dans chaque sens : un tableau, pas un dessin"""
    m=a[b[1]:b[3],b[0]:b[2]]; h,w=m.shape
    def count(m,L):      # traits horizontaux
        q=runs(cv2.dilate(m,np.ones((3,1),np.uint8)),L,1); on=q.any(1); seg=0; last=-99
        for y in np.flatnonzero(on):
            if y-last>max(6,h//40): seg+=1
            last=y
        return seg
    return count(m,max(8,int(.45*w)))>=3 and count(m.T.copy(),max(8,int(.45*h)))>=3
def detect(im,lines,dbg=None):
    H,W=im.shape[:2]; S=min(H,W); r=2*max(10,S//50)+1
    bg=cv2.blur(im.max(2).astype(np.float32),(r,r),borderType=cv2.BORDER_REPLICATE); c=(bg-im.min(2))/np.maximum(bg,60)*200
    # contraste du quadrillage : traits droits nombreux, presque horizontaux ou verticaux
    lo=(c>22).astype(np.uint8); L=S//12; g=[]; nb=0
    for ax in(0,1):
        q=runs(cv2.dilate(lo,np.ones((3,1) if ax else (1,3),np.uint8)),L,ax)&lo; n,l,s,_=cv2.connectedComponentsWithStats(q,connectivity=8); k=[i for i in range(1,n) if s[i][2 if ax else 3]>=L and s[i][3 if ax else 2]<S/40]; nb+=len(k)
        g+=[float(np.median(c[l==i])) for i in k[:400]]
    gc=float(np.percentile(g,75)) if nb>=25 else 0; T=max(40,min(95,gc*1.3))
    mx,mn=im.max(2).astype(int),im.min(2).astype(int); w0=int(np.percentile(mx[mx>110],70)) if (mx>110).any() else 200
    lm=cv2.blur(mx.astype(np.float32),(S//4*2+1,S//4*2+1)); paper=((mx>.8*lm)&(mx>.35*w0)&((mx-mn)<.27*mx+6)).astype(np.float32)
    tb=np.zeros((H,W),np.uint8)
    for q in lines:
        if sum(z.isalpha() for z in q['t'])<8 or q['c']<.5: continue
        P=np.array([(p[0]*W,p[1]*H) for p in q['b']]); up=P-[0,.034*S]; dn=P+[0,.014*S]; cv2.fillPoly(tb,[np.round(np.vstack([up,dn[::-1]])).astype(np.int32)],1)
    F=[]; seeds=[]; small=[]; need=1.42*T
    for lev in (T,1.5*T):
        a=(c>lev).astype(np.uint8); n,l,s,_=cv2.connectedComponentsWithStats(a,connectivity=8); per=a&(1-cv2.erode(a,np.ones((3,3),np.uint8))); pc=np.bincount(l[per>0],minlength=n); tc=np.bincount(l[tb>0],minlength=n); lab=np.zeros(n,np.uint8)
        for i in range(1,n):
            x,y,w,h,ar=[int(z) for z in s[i]]
            if ar<6: continue
            edge=x<=2 or y<=2 or x+w>=W-2 or y+h>=H-2; th=2*ar/max(1,pc[i]); thin=th<.012*S; tf=tc[i]/ar
            if edge: continue
            tall=h>.06*S and w>.03*S; flat=w>.25*S and h>.022*S and tf<.1
            if (tall or flat) and thin and w<.92*W and h<.75*H:
                k=l[y:y+h,x:x+w]==i; cc=c[y:y+h,x:x+w]*k; md=float(np.median(cc[k])); col=k.sum(0); row=k.sum(1); v=np.convolve(col,np.ones(max(3,S//60)),'same').max()/ar
                q=S//55; x0,y0,x1,y1=max(0,x-q),max(0,y-q),min(W,x+w+q),min(H,y+h+q); kk=(l[y0:y1,x0:x1]==i).astype(np.uint8); E=cv2.dilate(kk,np.ones((2*q+1,2*q+1),np.uint8))-cv2.dilate(kk,np.ones((5,5),np.uint8)); E=(E>0)&(a[y0:y1,x0:x1]==0); rg=float(paper[y0:y1,x0:x1][E].mean()) if E.any() else 0
                F.append((i,x,y,w,h,round(rg,2),round(md),round(v,2),round(gc),round(tf,2)))
                if RULE(rg,md,gc,T,v,w,h,tf) or (not tall and md<2*T) or (lev>T and md<1.75*T): continue
                # bouts de lignes du cahier accrochés au dessin : pâles
                mc=np.where(col>0,cc.sum(0)/np.maximum(col,1),0)>=need; mr=np.where(row>0,cc.sum(1)/np.maximum(row,1),0)>=need
                if mc.any() and mr.any():
                    X=np.flatnonzero(mc); Y=np.flatnonzero(mr); seeds.append((x+int(X[0]),y+int(Y[0]),x+int(X[-1])+1,y+int(Y[-1])+1)); lab[i]=1
            elif lev==T and ((th<.02*S and max(w,h)<.35*S) or (thin and max(w,h)<.7*max(W,H))):
                k=l[y:y+h,x:x+w]==i
                if float(np.median(c[y:y+h,x:x+w][k]))>1.25*T: small.append((x,y,x+w,y+h))
        if lev==T: A1=(a,l,lab)
    a,l,lab=A1; hard=(c>1.5*T).astype(np.uint8)
    if dbg is not None: dbg.update(T=round(T),nb=nb,a=a,l=l,lab=lab,F=F)
    # image imprimée collée : zone sombre et dense, rectangulaire, entourée de papier
    k=S//40*2+1; de=(cv2.blur((mx<.6*lm).astype(np.float32),(k,k))>.42).astype(np.uint8); pn,pl,ps,_=cv2.connectedComponentsWithStats(de,connectivity=4); P=[]
    for i in range(1,pn):
        x,y,w,h,ar=ps[i]
        if w<.13*S or h<.1*S or w*h>.5*W*H or ar<.7*w*h or x<=2 or y<=2 or x+w>=W-2 or y+h>=H-2: continue
        q=S//25; x0,y0,x1,y1=max(0,x-q),max(0,y-q),min(W,x+w+q),min(H,y+h+q); z=paper[y0:y1,x0:x1].copy(); z[max(0,y-y0-q//3):y-y0+h+q//3,max(0,x-x0-q//3):x-x0+w+q//3]=np.nan; rg=float(np.nanmean(z))
        if dbg is not None: F.append(('photo',x,y,w,h,round(rg,2)))
        if rg>.75: P.append((x-k//4,y-k//4,x+w+k//4,y+h+k//4))
    seeds=[b for b in seeds if not any(b[0]>=p[0]-9 and b[1]>=p[1]-9 and b[2]<=p[2]+9 and b[3]<=p[3]+9 for p in P)]
    # regroupe les morceaux proches
    B=[list(b) for b in seeds]; gap=.05*S
    def near(p,q,d): return p[0]-d<q[2] and q[0]-d<p[2] and p[1]-d<q[3] and q[1]-d<p[3]
    ch=True
    while ch:
        ch=False
        for i in range(len(B)):
            for j in range(i+1,len(B)):
                if near(B[i],B[j],gap): B[i]=[min(B[i][0],B[j][0]),min(B[i][1],B[j][1]),max(B[i][2],B[j][2]),max(B[i][3],B[j][3])]; del B[j]; ch=True; break
            if ch: break
    tl=[]
    for q in lines:
        xs=[p[0]*W for p in q['b']]; ys=[p[1]*H for p in q['b']]; tl.append((min(xs),min(ys)-.018*S,max(xs),max(ys)+.006*S,q['c'],q['t']))
    text=[t for t in tl if t[2]-t[0]>.3*S and sum(ch.isalpha() for ch in t[5])>=18]
    out=[[*p,0] for p in P]
    for b in B:
        w,h=b[2]-b[0],b[3]-b[1]
        if max(w,h)<.13*S or (min(w,h)<.07*S and max(w,h)<.25*S): continue
        if h>3*w or table(hard,b): continue
        cov=sum(max(0,min(b[2],t[2])-max(b[0],t[0]))*max(0,min(b[3],t[3])-max(b[1],t[1])) for t in text)/(w*h)
        if cov>.3: continue
        o=list(b); G=.15*S; extra=[(t,.035*S,G) for t in small]+[(t,.1*S,.3*S) for t in B if t is not b and t[3]-t[1]>3*(t[2]-t[0])]
        for turn in range(3):      # petites marques : flèches, étiquettes, axes
            p=list(o)
            for t,d,G in extra:
                if not near(p,t,d) or t[0]<b[0]-G or t[1]<b[1]-G or t[2]>b[2]+G or t[3]>b[3]+G: continue
                m=((t[0]+t[2])/2,(t[1]+t[3])/2)
                if any(q[0]<=m[0]<=q[2] and q[1]<=m[1]<=q[3] for q in text): continue
                o=[min(o[0],t[0]),min(o[1],t[1]),max(o[2],t[2]),max(o[3],t[3])]
            if o==p: break
        for t in text:      # la ligne de leçon juste au-dessus ou au-dessous reste dans la leçon
            m=(t[1]+t[3])/2
            if t[0]<o[2] and o[0]<t[2]:
                if m<b[1]: o[1]=max(o[1],min(b[1],t[3]))
                elif m>b[3]: o[3]=min(o[3],max(b[3],t[1]))
        out.append([*map(int,o),round(cov,2)])
    ch=True
    while ch:      # cadres qui se chevauchent : un seul schéma
        ch=False
        for i in range(len(out)):
            for j in range(i+1,len(out)):
                p,q=out[i],out[j]
                if p[0]<q[2] and q[0]<p[2] and p[1]<q[3] and q[1]<p[3]: out[i]=[min(p[0],q[0]),min(p[1],q[1]),max(p[2],q[2]),max(p[3],q[3]),max(p[4],q[4])]; del out[j]; ch=True; break
            if ch: break
    return [tuple(o) for o in out]

if __name__ == '__main__':
    args = sys.argv[1:]
    for f in [a for a in args if not a.endswith('.json')]:
        im = np.array(ImageOps.exif_transpose(Image.open(f)).convert('RGB'))
        k = min(1, SIDE / max(im.shape[:2]))
        im = cv2.resize(im, None, fx=k, fy=k, interpolation=cv2.INTER_AREA)
        i = args.index(f)
        lines = json.load(open(args[i + 1])) if i + 1 < len(args) and args[i + 1].endswith('.json') else []
        print(f, im.shape[1], im.shape[0], [r[:4] for r in detect(im, lines)])
