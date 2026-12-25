"""Build a compact resource directory without touching the original assets."""
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
import collections, hashlib, json, shutil, subprocess, sys, os, struct
root = Path(__file__).resolve().parents[1]
source = root/'data/skins'
dest = Path(sys.argv[1]).resolve()
tool = Path(sys.argv[2]).resolve()
assert not dest.is_relative_to(source)
jobs = collections.defaultdict(list)
for manifest in sorted(source.glob('*/skin.json')):
    folder = dest/manifest.parent.name
    folder.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(manifest, folder/manifest.name)
    spec = json.loads(manifest.read_text())
    names = set()
    for k in ['horizontal','vertical']:
        view = spec[k]
        names.add(view['backgroundImage'])
        names.update(o['image'] for o in view['overlays'])
        for btn in ['pageUp','pageDown']:
            names.update(v for k,v in view.get(btn,{}).items() if k.endswith('Image'))
    for name in sorted(names):
        assert Path(name).name == name
        p = manifest.parent/name.replace('.png','@2x.png')
        if not p.exists(): p = manifest.parent/name
        blob = p.read_bytes()
        if b'acTL' not in blob[:512]:
            shutil.copyfile(p, folder/p.name)
        else:
            jobs[hashlib.sha256(blob).digest()].append((p,(folder/p.name).with_suffix('.yzf')))
def pack(group):
    p,first = group[0]
    if first.is_symlink():first.unlink()
    result = subprocess.check_output([tool,p,first],text=True)
    for _,target in group[1:]:
        target.unlink(missing_ok=True)
        target.symlink_to(os.path.relpath(first,target.parent))
    print(first, result.strip(),len(group),flush=True)
with ThreadPoolExecutor(4) as pool:
    list(pool.map(pack,jobs.values()))
