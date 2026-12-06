#!/usr/bin/env bash
# Builds the Windows binary + installer, verifies the installer carries exactly the
# binary that is published next to it, and uploads all three files to the GitHub
# release for the given tag. Run any time after the tag exists:
#
#   tools/publish-release.sh v0.1.0
#
# Requires GH_TOKEN (workflow token, or `gh auth token`).
set -euo pipefail
tag="${1:?usage: tools/publish-release.sh <tag>}"
repo="danilka-revin/fwp-engine"
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/zig-out/bin"

: "${GH_TOKEN:?set GH_TOKEN}"
cd "$root"

echo "== build =="
zig build release --summary none
zig build installer --summary none

echo "== verify =="
python3 - "$out/fwp-setup.exe" "$out/fwp-windows-x86_64.exe" <<'PY'
import hashlib, sys
setup, exe = (open(p, "rb").read() for p in sys.argv[1:3])
assert setup[:2] == b"MZ" and exe[:2] == b"MZ", "not a PE image"
assert exe in setup, "installer does not carry the published binary"
assert hashlib.sha256(exe).hexdigest().encode() in setup, "installer lacks the digest"
print(f"  installer carries fwp-windows-x86_64.exe ({len(exe)} bytes)")
PY

(cd "$out" && sha256sum fwp-setup.exe fwp-windows-x86_64.exe > SHA256SUMS.txt && cat SHA256SUMS.txt)

echo "== dist/ mirror =="
mkdir -p "$root/dist"
cp "$out/fwp-setup.exe" "$out/fwp-windows-x86_64.exe" "$out/SHA256SUMS.txt" "$root/dist/"
echo "  copied to dist/ (commit it so releases without attachments stay installable)"

echo "== release $tag =="
if ! id=$(curl -fsS -H "Authorization: Bearer $GH_TOKEN" \
    "https://api.github.com/repos/$repo/releases/tags/$tag" |
    python3 -c 'import sys,json;print(json.load(sys.stdin)["id"])'); then
  echo "release $tag does not exist yet" >&2
  exit 1
fi

for f in fwp-setup.exe fwp-windows-x86_64.exe SHA256SUMS.txt; do
  # Replace the asset if a previous run already uploaded it.
  curl -fsS -H "Authorization: Bearer $GH_TOKEN" \
    "https://api.github.com/repos/$repo/releases/$id/assets?per_page=100" |
    python3 -c "import sys,json
for a in json.load(sys.stdin):
    if a['name'] == '$f': print(a['id'])" |
    while read -r asset; do
      [ -n "$asset" ] && curl -fsS -X DELETE -H "Authorization: Bearer $GH_TOKEN" \
        "https://api.github.com/repos/$repo/releases/assets/$asset" >/dev/null
    done

  code=000
  for host in uploads.github.com api.github.com; do
    code=$(curl -sS -o /tmp/asset.json -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $GH_TOKEN" \
      -H "Content-Type: application/octet-stream" \
      --data-binary "@$out/$f" \
      "https://$host/repos/$repo/releases/$id/assets?name=$f")
    echo "  $f via $host -> HTTP $code"
    [ "$code" = "201" ] && break
  done
  [ "$code" = "201" ] || { cat /tmp/asset.json; exit 1; }
done

echo "== published =="
curl -fsS -H "Authorization: Bearer $GH_TOKEN" \
  "https://api.github.com/repos/$repo/releases/$id/assets" |
  python3 -c 'import sys,json;[print(f"  {a[\"name\"]:24} {a[\"size\"]:>9}") for a in json.load(sys.stdin)]'
