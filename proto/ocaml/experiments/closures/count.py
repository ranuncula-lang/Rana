# adds counters to a wat of wasm-dis: closures made (struct.new of a type with a function field), function references read
# (struct.get of such a field), calls through a reference. count.py IN OUT MAP
import re,sys,json
src=open(sys.argv[1]).read().split('\n')
ff={}  # type -> set of func field indexes
i=0
functypes=set()
txt='\n'.join(src)
# types
head=txt[:txt.index('\n (func ')] if '\n (func ' in txt else txt
for m in re.finditer(r'\(type (\$\S+) \(?(?:sub (?:final )?(?:\$\S+ )?)?\(func',head): functypes.add(m[1])
names={}
for m in re.finditer(r'\(type (\$\S+) (.*)',head):
    l=m[2]; s=l.find('(struct')
    if s<0: continue
    fs=re.findall(r'\(field (?:(\$\S+) )?(\((?:mut )?\(?[^()]*\)?\)|[^()\s]+)\)',l[s:])
    for k,(n,t) in enumerate(fs):
        r=re.search(r'\(ref (?:null )?(\$?[^\s()]+)\)',t)
        ty=r[1] if r else t
        if ty in functypes or ty in('func','funcref'):
            ff.setdefault(m[1],set()).add(str(k)); 
            if n: ff[m[1]].add(n)
sites=[];fn='';out=[]
def inc(kind):
    sites.append((kind,fn)); n=len(sites)-1
    return f' (global.set $cnt{n} (i32.add (global.get $cnt{n}) (i32.const 1)))'
for l in src:
    m=re.match(r' \(func (\$\S+|"[^"]*")',l)
    if m: fn=m[1]
    if fn:
        m=re.match(r'^(\s+)\((return_call_ref|call_ref) (\$\S+)(.*)$',l)
        if m: l=f'{m[1]}({m[2]} {m[3]}'+inc('call')+m[4]
        else:
            m=re.match(r'^(\s+)\(struct\.get (\$\S+) (\S+?)(\)?)$',l)
            if m and m[3] in ff.get(m[2],()): l=f'{m[1]}(struct.get {m[2]} {m[3]}'+inc('read')+m[4]
            else:
                m=re.match(r'^(\s+)\(struct\.new (\$\S+)(.*)$',l)
                if m and m[2] in ff: l=f'{m[1]}(struct.new {m[2]}'+inc('make')+m[3]
    out.append(l)
# globals and exports right before the last )
j=len(out)-1
while out[j].strip()!=')': j-=1
k=next(i for i,l in enumerate(out) if l.startswith(' (func '))
g=[f' (global $cnt{n} (export "cnt{n}") (mut i32) (i32.const 0))' for n in range(len(sites))]
out[k:k]=g
open(sys.argv[2],'w').write('\n'.join(out)); json.dump(sites,open(sys.argv[3],'w')); print(len(ff),'closure types',len(sites),'sites')
