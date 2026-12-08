import re,sys
base=".zig-cache/pinned-ref/pi-blackhole@0.5.3/src/om/agents/"
out=["//! Verbatim system prompts of pi-blackhole 0.5.3 (`src/om/agents/*/prompts.ts`).\n//! Generated from the pinned reference; do not edit by hand.\n\n"]
for name,const in (("observer","OBSERVER_SYSTEM"),("reflector","REFLECTOR_SYSTEM"),("dropper","DROPPER_SYSTEM")):
    s=open(base+name+"/prompts.ts").read()
    m=re.search(r"export const "+const+r" = `(.*?)`;\n",s,re.S)
    body=m.group(1)
    assert "${" not in body.replace("\\${","")
    body=body.replace("\\`","`").replace("\\${","${").replace("\\\\","\\")
    out.append("pub const %s =\n"%name)
    lines=body.split("\n")
    out.append("\n".join("    \\\\"+l for l in lines)+"\n    ;\n\n")
open("src/app/blackhole_prompts.zig","w").write("".join(out))
