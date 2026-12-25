"""Build a fast YZA1 (single-frame WebP sprite sheet + embedded poster) skin directory without touching data/skins."""
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
from PIL import Image
import collections, hashlib, io, json, math, os, shutil, struct, sys

root = Path(__file__).resolve().parents[1]
source = root / "data/skins"
dest = Path(sys.argv[1]).resolve()
assert not dest.is_relative_to(source)

if dest.exists():
    shutil.rmtree(dest)
dest.mkdir(parents=True, exist_ok=True)

jobs = collections.defaultdict(list)
for manifest in sorted(source.glob("*/skin.json")):
    if manifest.parent.name == "firefly_00":
        continue
    folder = dest / manifest.parent.name
    folder.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(manifest, folder / manifest.name)
    spec = json.loads(manifest.read_text())
    names = set()
    for k in ("horizontal", "vertical"):
        view = spec.get(k) or {}
        if "backgroundImage" in view:
            names.add(view["backgroundImage"])
        names.update(o["image"] for o in view.get("overlays", []))
        for btn in ("pageUp", "pageDown"):
            names.update(v for bk, v in view.get(btn, {}).items() if bk.endswith("Image"))
    for name in sorted(names):
        assert Path(name).name == name
        p = manifest.parent / name.replace(".png", "@2x.png")
        if not p.exists():
            p = manifest.parent / name
        blob = p.read_bytes()
        if b"acTL" not in blob[:512]:
            shutil.copyfile(p, folder / p.name)
        else:
            jobs[hashlib.sha256(blob).digest()].append((p, (folder / p.name).with_suffix(".yza")))

def pack(group):
    src_path, first_out = group[0]
    im = Image.open(src_path)
    n_frames = getattr(im, "n_frames", 1)
    # 60fps interpolated assets (120/180 frames) -> downsample 2x to smooth 30fps,
    # and play at a gentle, natural 42ms/frame (~24fps) so idle motion feels calm, not rushed.
    if n_frames >= 90:
        step = 2
        indices = list(range(0, n_frames, step))
        delay_ms = 42
    else:
        indices = list(range(n_frames))
        durs = []
        for idx in indices:
            im.seek(idx)
            durs.append(int(round(im.info.get("duration", 42) or 42)))
        delay_ms = max(20, int(round(sum(durs) / max(1, len(durs)))))

    frames = []
    for idx in indices:
        im.seek(idx)
        frames.append(im.convert("RGBA"))

    w, h = frames[0].size
    count = len(frames)
    cols = max(1, math.ceil(math.sqrt(count)))
    rows = math.ceil(count / cols)
    assert w * cols <= 16383 and h * rows <= 16383, f"Atlas too big: {w*cols}x{h*rows}"

    # 1. Encode tiny frame-0 poster WebP for instant (<1ms) gallery card thumbnails
    poster_buf = io.BytesIO()
    frames[0].save(poster_buf, format="WEBP", quality=82, method=4)
    poster_bytes = poster_buf.getvalue()

    # 2. Compose single-frame WebP sprite sheet for O(1) ~80ms decode + zero-copy cropping
    atlas = Image.new("RGBA", (w * cols, h * rows), (0, 0, 0, 0))
    for i, f in enumerate(frames):
        atlas.paste(f, ((i % cols) * w, (i // cols) * h))
    atlas_buf = io.BytesIO()
    atlas.save(atlas_buf, format="WEBP", quality=84, method=4)
    atlas_bytes = atlas_buf.getvalue()

    header = struct.pack("<4sIIIIII", b"YZA1", w, h, cols, count, delay_ms, len(poster_bytes))
    first_out.parent.mkdir(parents=True, exist_ok=True)
    first_out.write_bytes(header + poster_bytes + atlas_bytes)

    for _, target in group[1:]:
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists() or target.is_symlink():
            target.unlink()
        target.symlink_to(os.path.relpath(first_out, target.parent))
    return (first_out.name, src_path.stat().st_size, first_out.stat().st_size, len(group))

with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    results = list(pool.map(pack, jobs.values()))

raw_total = sum(r[1] for r in results)
yza_total = sum(r[2] for r in results)
print(f"Packed {len(results)} unique YZA1 sprite-sheet assets: {raw_total / 1024 / 1024:.1f} MB -> {yza_total / 1024 / 1024:.1f} MB")
