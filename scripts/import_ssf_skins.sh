#!/bin/bash
# Convert Sogou .ssf skin(s) to Squirrel 60 FPS dynamic skin bundles using ssfconv + Vision optical flow.
# Usage:
#   ./scripts/import_ssf_skins.sh [source_dir_or_ssf] [dest_skins_dir] [target_fps=60]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQUIRREL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SSFCONV="${SQUIRREL_DIR}/../ssfconv/ssfconv"
INTERP_SRC="${SCRIPT_DIR}/interpolate_apng_60fps.swift"
mkdir -p "${SQUIRREL_DIR}/build"
INTERP_BIN="${SQUIRREL_DIR}/build/interpolate_apng_60fps"

SRC="${1:-${SQUIRREL_DIR}/../【动态皮肤+17个表情包】原神-哥伦比娅（尽快转存，避免丢失）Mac/macOS}"
DEST="${2:-${HOME}/Library/Rime/skins}"
TARGET_FPS="${3:-60}"

if [ ! -f "${SSFCONV}" ]; then
  echo "Error: ssfconv not found at ${SSFCONV}" >&2
  exit 1
fi

if [ "${TARGET_FPS}" -gt 0 ] && [ -f "${INTERP_SRC}" ]; then
  if [ ! -x "${INTERP_BIN}" ] || [ "${INTERP_SRC}" -nt "${INTERP_BIN}" ]; then
    echo "Compiling 60 FPS Vision optical-flow interpolator..."
    SDK="$(xcrun --show-sdk-path)"
    xcrun swiftc -O -parse-as-library -sdk "${SDK}" \
      -framework Vision -framework ImageIO -framework CoreGraphics \
      -framework CoreVideo -framework UniformTypeIdentifiers -framework Accelerate \
      "${INTERP_SRC}" -o "${INTERP_BIN}"
  fi
fi

upgrade_skin_fps() {
  local skin_dir="$1"
  local display_name="$2"
  # Update friendly name in skin.json if provided
  if [ -n "${display_name}" ] && [ -f "${skin_dir}/skin.json" ]; then
    python3 -c '
import json, sys
p, name = sys.argv[1], sys.argv[2]
with open(p, "r", encoding="utf-8") as f:
    d = json.load(f)
d["name"] = name
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
' "${skin_dir}/skin.json" "${display_name}"
  fi

  if [ "${TARGET_FPS}" -gt 0 ] && [ -x "${INTERP_BIN}" ]; then
    # Read actual overlay names from both layouts. Process identical assets
    # once per import, including actors shared between horizontal and vertical.
    python3 - "${skin_dir}" "${INTERP_BIN}" "${TARGET_FPS}" "${CACHE}" <<'PYTHON'
import json, hashlib, pathlib, shutil, subprocess, sys
folder, tool, fps, cache = sys.argv[1:]
folder = pathlib.Path(folder)
manifest = json.loads((folder/"skin.json").read_text())
names = {o["image"] for layout in ("horizontal", "vertical")
         for o in manifest.get(layout,{}).get("overlays",[])}
for name in sorted(names):
    if pathlib.Path(name).name != name: raise ValueError(name)
    asset = folder / name
    retina = asset.with_name(asset.stem + "@2x" + asset.suffix)
    if retina.exists(): asset = retina
    data = asset.read_bytes()
    if b"acTL" not in data[:512]: continue
    out = pathlib.Path(cache)/(hashlib.sha256(data).hexdigest()+".png")
    if not out.exists(): subprocess.run([tool,asset,out,fps],check=True)
    shutil.copyfile(out,asset)
PYTHON
  fi
}

CACHE="$(mktemp -d)"
trap 'rm -rf "$CACHE"' EXIT
mkdir -p "${DEST}"

if [ -f "${SRC}" ]; then
  base="$(basename "${SRC}" .ssf)"
  out="${DEST}/${base}"
  echo "Converting ${SRC} -> ${out}"
  python3 "${SSFCONV}" -t squirrel "${SRC}" "${out}"
  upgrade_skin_fps "${out}" ""
elif [ -d "${SRC}" ]; then
  find "${SRC}" -type f -name "*.ssf" | sort | while IFS= read -r ssf; do
    parent="$(basename "$(dirname "${ssf}")")"
    num="$(echo "${parent}" | sed -n 's/^\([0-9][0-9]\).*/\1/p')"
    if [ -n "${num}" ]; then
      case "$ssf" in
        */清宵/*) skin_id="qingxiao_${num}"; friendly_name="清宵 · ${parent/_/ }" ;;
        */芙宁娜/*) skin_id="furina_${num}"; friendly_name="芙宁娜 · ${num}" ;;
        */流萤/*) skin_id="firefly_${num}"; friendly_name="流萤 · ${num}"
          if [[ "$num" == 00 ]]; then friendly_name="流萤 · 纯输入框"; fi ;;
        */*哥伦比娅*) skin_id="columbina_${num}"; friendly_name="${parent/_/ }" ;;
        *) skin_id="$(basename "$ssf" .ssf)"; friendly_name="$skin_id" ;;
      esac
    else
      skin_id="$(basename "${ssf}" .ssf)"
      friendly_name="${skin_id}"
    fi
    out="${DEST}/${skin_id}"
    echo "Converting ${parent} -> ${out}"
    python3 "${SSFCONV}" -t squirrel "${ssf}" "${out}"
    upgrade_skin_fps "${out}" "${friendly_name}"
  done
else
  echo "Error: source not found: ${SRC}" >&2
  exit 1
fi

echo "Done! All skins installed to ${DEST}"
