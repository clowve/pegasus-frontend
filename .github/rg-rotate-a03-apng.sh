#!/usr/bin/env bash
# A03: restore the single missing upstream image capability. No window or app code changes.
set -euo pipefail
case "$1" in
  patch)
    png_dir="$2"
    test -d "$png_dir"
    grep -Fx '#define PNG_LIBPNG_VER_STRING "1.6.39"' "$png_dir/png.h"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    curl --fail --show-error --silent --location --retry 2 --max-time 180 \
      'https://downloads.sourceforge.net/project/libpng-apng/libpng16/1.6.39/libpng-1.6.39-apng.patch.gz' \
      -o "$work/apng.patch.gz"
    (cd "$work"; echo '4ac4b6eaba00cde212c48db65cb94291073febca22c5c79fda87091502e80cfd  apng.patch.gz' | sha256sum -c -)
    gzip -dc "$work/apng.patch.gz" > "$work/apng.patch"
    (cd "$work"; echo 'fb9b53a178c8133348c3ef35b5407d3770e980d8b2ba80f156213af45fb9d1eb  apng.patch' | sha256sum -c -)
    python3 - "$work/apng.patch" "$work/qt-production.patch" "$png_dir" <<'PY'
import pathlib, re, sys
src, out, png_dir = map(pathlib.Path, sys.argv[1:])
raw = src.read_bytes()
chunks = re.split(rb'(?m)(?=^diff -Naru )', raw)
expected = {"png.h", "pngget.c", "pnginfo.h", "pngpread.c", "pngpriv.h",
            "pngread.c", "pngrutil.c", "pngset.c", "pngstruct.h", "pngwrite.c",
            "pngwutil.c", "pngtest.c", "scripts/symbols.def"}
omit = {"pngtest.c", "scripts/symbols.def"}
seen = set()
kept = []
for chunk in chunks:
    if not chunk.strip():
        continue
    match = re.match(rb'diff -Naru libpng-1\.6\.39\.org/(\S+) libpng-1\.6\.39/(\S+)\n', chunk)
    if not match or match[1] != match[2]:
        raise SystemExit("Unexpected patch section")
    name = match[1].decode("ascii")
    if name not in expected or name in seen:
        raise SystemExit("Unexpected or duplicate file: " + name)
    seen.add(name)
    if name in omit:
        if (png_dir / name).exists():
            raise SystemExit("Previously absent standalone file now exists: " + name)
        print("A02 verified absent; omitting standalone file:", name)
        continue
    if not (png_dir / name).is_file():
        raise SystemExit("Production file missing: " + name)
    kept.append(chunk)
    print("Production patch:", name)
if seen != expected or len(kept) != 11:
    raise SystemExit("Patch file set differs from A02")
out.write_bytes(b"".join(kept))
PY
    patch --dry-run --batch --forward --fuzz=0 -p1 -d "$png_dir" < "$work/qt-production.patch" | tee "$work/dryrun.txt"
    if grep -Ei 'offset|fuzz|failed|reject|skipping' "$work/dryrun.txt"; then
      echo "Unexpected hunk alignment: refusing patch" >&2; exit 1
    fi
    patch --batch --forward --fuzz=0 -p1 -d "$png_dir" < "$work/qt-production.patch"
    grep -Fx '#define PNG_READ_APNG_SUPPORTED' "$png_dir/png.h"
    sha256sum "$work/qt-production.patch"
    ;;
  verify)
    qt="$2"
    ndk="$3"
    header="$qt/include/rg-rotate-apng/png.h"
    archive="$qt/lib/libqtlibpng_arm64-v8a.a"
    test -f "$archive"
    grep -Fx '#define PNG_LIBPNG_VER_STRING "1.6.39"' "$header"
    grep -Fx '#define PNG_READ_APNG_SUPPORTED' "$header"
    test -f "$qt/include/rg-rotate-apng/pngconf.h"
    test -f "$qt/include/rg-rotate-apng/pnglibconf.h"
    symbols=$(mktemp)
    trap 'rm -f "$symbols"' EXIT
    "$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-nm" --defined-only "$archive" > "$symbols"
    for symbol in png_get_acTL png_get_first_frame_is_hidden png_set_progressive_frame_fn png_get_next_frame_width png_get_next_frame_height png_get_next_frame_x_offset png_get_next_frame_y_offset png_get_next_frame_delay_num png_get_next_frame_delay_den png_get_next_frame_dispose_op png_get_next_frame_blend_op; do
      grep -E "[[:space:]]$symbol$" "$symbols" || { echo "Missing APNG symbol: $symbol" >&2; exit 1; }
    done
    sha256sum "$header" "$archive"
    ;;
  apk)
    apk="$2"
    test -f "$apk"
    python3 - "$apk" <<'PY' | tee dist/A03-build-evidence.txt
import hashlib, pathlib, re, sys, zipfile
p = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(p) as z:
    bad = z.testzip()
    if bad:
        raise SystemExit("APK CRC failed: " + bad)
    libs = sorted(x for x in z.namelist() if x.startswith("lib/arm64-v8a/") and x.endswith(".so"))
    matches = [x for x in libs if "pegasus" in x.lower()]
    if len(matches) != 1:
        raise SystemExit("Unexpected Pegasus native binary path: " + str(matches))
    data = z.read(matches[0])
    markers = {x: x.encode() in data for x in ["ApngImagePlugin", "ApngReader", "png_get_acTL", "png_set_progressive_frame_fn"]}
    print("APNG marker evidence:", markers)
    if not (markers["ApngImagePlugin"] or markers["ApngReader"]):
        raise SystemExit("No APNG plugin marker in APK; inspect before device test")
    print("APK:", p.name)
    print("APK size:", p.stat().st_size)
    print("APK SHA-256:", hashlib.sha256(p.read_bytes()).hexdigest())
    print("Native arm64 library count:", len(libs))
    print("\n".join(libs))
    print("Binary marker check only. Actual APNG animation and viewport require hardware proof.")
PY
    (cd dist; sha256sum "$(basename "$apk")" > SHA256SUMS.txt)
    ;;
  *)
    echo "usage: $0 {patch|verify|apk}" >&2; exit 2;;
esac
