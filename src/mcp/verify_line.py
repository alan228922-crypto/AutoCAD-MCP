"""Compare one exported LINE DXF against the bundled baseline, read only."""
import argparse
import collections, hashlib, io, json, math, os, re, stat, sys
from contextlib import redirect_stdout
from pathlib import Path
ROOT = Path(__file__).resolve().parent
REFERENCE = ROOT.parents[1] / 'examples/Baseline.dxf'
REFERENCE_SHA = 'd0ff990ded28f44cf0ebfdb27e3e7eb3f89deb5ff20c85cc9f2725a77439acd9'
sys.path.insert(0, str(ROOT))
# Limit possible third-party initialization diagnostics to stderr.
with redirect_stdout(sys.stderr):
 import ezdxf
 from ezdxf.lldxf.tagwriter import TagCollector
 from readonly_dxf.loader import decode_dxf
 from readonly_dxf.models import SourceInfo
 from readonly_dxf.parser import DrawingParser

def require(ok,message):
 if not ok: raise ValueError(message)
def digest(raw):return hashlib.sha256(raw).hexdigest()
def read_regular(path,limit=32*1024*1024):
 path=Path(path)
 require(not any(p.is_symlink() for p in [path,*path.parents]),'symlink refused')
 fd=os.open(path,os.O_RDONLY|os.O_NONBLOCK|os.O_NOFOLLOW)
 with os.fdopen(fd,'rb') as f:
  a=os.fstat(f.fileno());require(stat.S_ISREG(a.st_mode) and a.st_size<=limit,'regular bounded file required')
  raw=f.read(limit+1);b=os.fstat(f.fileno())
 signature=lambda s:(s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
 require(signature(a)==signature(b)==signature(path.stat()) and len(raw)==b.st_size,'input changed during read')
 return raw,b

def load_fixed(path,expected):
 raw,meta=read_regular(path);require(digest(raw)==expected,'SHA mismatch')
 with redirect_stdout(sys.stderr):doc=ezdxf.read(io.StringIO(decode_dxf(raw),newline=None))
 require(doc.dxfversion=='AC1032','ASCII AC1032 required')
 return doc,DrawingParser(doc,SourceInfo(str(path),len(raw),meta.st_mtime_ns,expected))

def value(v):
 if isinstance(v,(str,int)) or v is None:return v
 if isinstance(v,float):require(math.isfinite(v),'nonfinite DXF');return round(v,9)
 if isinstance(v,(list,tuple)) or hasattr(v,'__iter__'):return [value(x) for x in v]
 raise ValueError('unsupported DXF tag value')
def fingerprint(entity):
 # Preserve all exported DXF tags, including XDATA/extension references. Only
 # this entity's own header handle and owner are normalized for handle remaps.
 tags=[];header=True;depth=0
 for tag in TagCollector.dxftags(entity,dxfversion='AC1032'):
  code,v=tag.code,tag.value
  if code==102:
   if str(v).startswith('{'):depth+=1
   elif v=='}':depth-=1
  if code==100:header=False
  if header and depth==0 and code in (5,330):continue
  tags.append([code,value(v)])
 return json.dumps(tags,ensure_ascii=False,separators=(',',':'))
def bag(entities):return collections.Counter(fingerprint(e) for e in entities)
def definitions(doc):
 return {b.name:(fingerprint(b.block),fingerprint(b.endblk),bag(b)) for b in doc.blocks if not b.is_any_layout}

def compare_documents(base,new,expected_handle):
 require(base.dxfversion==new.dxfversion=='AC1032','DXF version differs')
 require(base.header.get('$INSUNITS')==new.header.get('$INSUNITS')==4,'millimeters required')
 require(len(base.modelspace())==0,'baseline Model not empty')
 require(len(new.modelspace())==1,'exactly one Model entity required')
 line=next(iter(new.modelspace()))
 require(line.dxftype()=='LINE' and line.dxf.layer=='0','expected LINE/layer required')
 require(isinstance(expected_handle,str) and re.fullmatch('[0-9A-Fa-f]{1,16}',expected_handle) and line.dxf.handle.upper()==expected_handle.upper(),'created handle differs')
 parsed=DrawingParser(new,SourceInfo('in-memory',0,0,'offline')).get_entity(line.dxf.handle)
 for key,want in [('start',[0,0,0]),('end',[100,0,0])]:
  require(all(math.isclose(a,b,rel_tol=0,abs_tol=1e-8) for a,b in zip(parsed['geometry'][key],want)),f'LINE {key} differs')
 require(math.isclose(float(line.dxf.thickness),0,abs_tol=1e-8) and list(line.dxf.extrusion)==[0,0,1],'unexpected LINE thickness/extrusion')
 require(bag(base.layers)==bag(new.layers),'existing layers differ')
 papers=lambda d:{l.name:l for l in d.layouts if not l.is_modelspace}
 before,after=papers(base),papers(new);require(set(before)==set(after),'layout names differ')
 require('ISO A1 布局' in before and len(before['ISO A1 布局'])==9,'reference paper layout differs')
 remaps={}
 for name in before:
  require(bag(before[name])==bag(after[name]),f'Paper Space content differs: {name}')
  remaps[name]={'before':[e.dxf.handle for e in before[name]],'after':[e.dxf.handle for e in after[name]]}
 require(definitions(base)==definitions(new),'existing block definitions differ')
 return dict(model_space={'entity_count':1,'counts_by_type':{'LINE':1}},line=parsed,line_length_mm=math.dist(parsed['geometry']['start'],parsed['geometry']['end']),paper_space_counts={name:dict(collections.Counter(e.dxftype() for e in layout)) for name,layout in after.items()},paper_entity_handles=remaps,comparison_scope='all top-level Paper Space serialized tags, layers and ordinary block definitions; no block expansion; document headers/plot settings/system dictionaries not asserted unchanged')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export_dxf", type=Path)
    parser.add_argument("handle", help="LINE Handle observed from the native write")
    args = parser.parse_args()
    raw, _ = read_regular(args.export_dxf)
    export_sha = digest(raw)
    base, _ = load_fixed(REFERENCE, REFERENCE_SHA)
    exported, _ = load_fixed(args.export_dxf, export_sha)
    result = compare_documents(base, exported, args.handle)
    result.update(status="PASS", dxf_sha256=export_sha)
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, ezdxf.DXFError) as error:
        print(json.dumps({"status": "FAIL", "error": str(error)}, ensure_ascii=False))
        raise SystemExit(1)
