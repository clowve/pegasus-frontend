#!/usr/bin/env bash
# A02 only: fetch, verify, inventory and dry-run; no compile, install or release.
set -u -o pipefail
mode="$1"
if [[ "$mode" == inventory ]]; then
  mkdir -p a02-inventory /tmp/rg-a02-apks
  dir=/tmp/rg-a02-apks
  log="$PWD/a02-inventory/acquisition.txt"
  fetch() { curl --fail --show-error --silent --location --retry 2 --max-time 180 "$1" -o "$2"; }
  fetch 'https://github.com/mmatyas/pegasus-frontend/releases/download/weekly_2024w38/pegasus-fe_alpha16-82-gc3462e68_android64.apk' "$dir/official-stable.apk" && echo 'official-stable: downloaded (published asset 197034768; 18165810 bytes expected)' >> "$log" || echo 'official-stable: download failed' >> "$log"
  fetch 'https://github.com/mmatyas/pegasus-frontend/releases/download/continuous/pegasus-fe_alpha16-113-g3702598c_android64.apk' "$dir/official-continuous.apk" && echo 'official-continuous: downloaded (published asset 736792066)' >> "$log" || echo 'official-continuous: download failed' >> "$log"
  for pair in '46313502237 stock-control a9bdc19d1e11a302eadcb6372b100be30791523a3bf024c828f42d14d2a25caf' '46436989356 passing-control 6e36069f94e0024f84054ed6a2520463f3680481357b59e6d4acf724b5e30f40'; do
    read -r run label expected <<< "$pair"
    mkdir -p "$dir/$label"
    if gh run download "$run" --repo "$GITHUB_REPOSITORY" --dir "$dir/$label" >> "$log" 2>&1; then
      while IFS= read -r -d '' apk; do
        actual=$(sha256sum "$apk" | cut -d' ' -f1)
        if [[ "$actual" == "$expected" ]]; then cp "$apk" "$dir/$label.apk"; break; fi
      done < <(find "$dir/$label" -type f -name '*.apk' -print0)
    fi
    [[ -f "$dir/$label.apk" ]] && echo "$label: exact SHA256 verified" >> "$log" || echo "$label: exact artifact unavailable" >> "$log"
  done
  python3 - "$dir" "$PWD/a02-inventory" <<'PY'
import hashlib, json, pathlib, re, subprocess, sys, tempfile, zipfile
root, out = map(pathlib.Path, sys.argv[1:])
expected = {
    "official-continuous": "4d35c30a5c4463a9929d2b3a1b7f1fe47cee8f6810f6a1c268e999b3353429af",
    "stock-control": "a9bdc19d1e11a302eadcb6372b100be30791523a3bf024c828f42d14d2a25caf",
    "passing-control": "6e36069f94e0024f84054ed6a2520463f3680481357b59e6d4acf724b5e30f40",
}
result = {}
for label in ("official-stable", "official-continuous", "stock-control", "passing-control"):
    p = root / (label + ".apk")
    if not p.is_file():
        result[label] = {"status": "unavailable"}
        continue
    sha = hashlib.sha256(p.read_bytes()).hexdigest()
    r = {"sha256": sha, "bytes": p.stat().st_size}
    if (label in expected and sha != expected[label]) or (label == "official-stable" and r["bytes"] != 18165810):
        r["status"] = "identity mismatch; not compared"
        result[label] = r
        continue
    try:
        with zipfile.ZipFile(p) as z:
            bad = z.testzip()
            if bad:
                raise ValueError("CRC failure: " + bad)
            paths = sorted(x.filename for x in z.infolist() if not x.is_dir())
            libs = [x for x in paths if x.startswith("lib/arm64-v8a/") and x.endswith(".so")]
            r.update(status="inventoried", paths=paths, native_arm64=libs, native_count=len(libs))
            r["native_qml_plugins"] = [x for x in libs if "qml" in x.lower() and "plugin" in x.lower()]
            markers = {}
            for name in libs:
                if not ("pegasus" in name.lower() or "qt5gui" in name.lower()):
                    continue
                with tempfile.NamedTemporaryFile() as t:
                    t.write(z.read(name)); t.flush()
                    proc = subprocess.run(["readelf", "-Ws", t.name], capture_output=True, text=True)
                    lines = [l.strip() for l in proc.stdout.splitlines() if re.search(r"ApngImagePlugin|ApngReader|png_get_acTL|png_set_progressive_frame_fn|png_get_next_frame", l)]
                    strings = subprocess.run(["strings", t.name], capture_output=True, text=True, errors="replace").stdout
                    evidence = sorted(set(l for l in strings.splitlines() if re.search(r"ApngImagePlugin|ApngReader|png_get_acTL|png_set_progressive_frame_fn|png_get_next_frame", l)))[:100]
                    markers[name] = {"symbol_matches": lines[:100], "string_matches": evidence, "readelf_exit": proc.returncode}
            r["apng_marker_evidence"] = markers
            # Stripped/missing symbols cannot prove absence by themselves.
    except Exception as e:
        r["status"] = "inventory error: " + str(e)
    result[label] = r
comparisons = {}
passing = result.get("passing-control", {})
if passing.get("status") == "inventoried":
    for label, r in result.items():
        if label == "passing-control" or r.get("status") != "inventoried":
            continue
        comparisons[label] = {
            "native_paths_missing_from_passing": sorted(set(r["native_arm64"]) - set(passing["native_arm64"])),
            "native_paths_added_in_passing": sorted(set(passing["native_arm64"]) - set(r["native_arm64"])),
            "all_paths_missing_from_passing": sorted(set(r["paths"]) - set(passing["paths"])),
        }
report = {"packages": result, "comparisons_vs_passing": comparisons, "limitations": "ZIP inventory and marker evidence only; source revisions differ; no behavioral parity or complete APNG absence inference from missing symbols."}
(out / "inventory.json").write_text(json.dumps(report, indent=2))
print(json.dumps({"packages": {k:{x:v for x,v in r.items() if x not in ("paths","native_arm64","native_qml_plugins","apng_marker_evidence")} for k,r in result.items()}, "comparisons": comparisons}, indent=2))
PY
  py_status=$?
  for apk in "$dir"/*.apk; do
    [[ -f "$apk" ]] || continue
    label=$(basename "$apk" .apk)
    if [[ -n "${ANDROID_SDK_ROOT:-}" ]]; then
      signer=$(find "$ANDROID_SDK_ROOT/build-tools" -type f -name apksigner | sort -V | tail -1)
      aapt=$(find "$ANDROID_SDK_ROOT/build-tools" -type f -name aapt | sort -V | tail -1)
      [[ -n "$signer" ]] && "$signer" verify --print-certs "$apk" > "a02-inventory/$label-signing.txt" 2>&1
      [[ -n "$aapt" ]] && "$aapt" dump badging "$apk" > "a02-inventory/$label-badging.txt" 2>&1
    fi
  done
  cat "$log"
  exit "$py_status"
elif [[ "$mode" == patch ]]; then
  mkdir -p a02-patch /tmp/rg-a02-patch
  out="$PWD/a02-patch"
  cd /tmp/rg-a02-patch || exit 1
  exec > >(tee "$out/preflight.txt") 2>&1
  set -e
  curl --fail --show-error --silent --location --retry 2 --max-time 240 'https://download.qt.io/archive/qt/5.15/5.15.13/submodules/qtbase-everywhere-opensource-src-5.15.13.tar.xz' -o qtbase.tar.xz
  sha256sum qtbase.tar.xz
  mkdir qtbase
  tar -xJf qtbase.tar.xz -C qtbase --strip-components=1
  libpng="$PWD/qtbase/src/3rdparty/libpng"
  grep '^#define PNG_LIBPNG_VER_STRING' "$libpng/png.h"
  grep -F '#define PNG_LIBPNG_VER_STRING "1.6.39"' "$libpng/png.h"
  curl --fail --show-error --silent --location --retry 2 --max-time 120 'https://downloads.sourceforge.net/project/libpng-apng/libpng16/1.6.39/libpng-1.6.39-apng.patch.gz' -o apng.patch.gz
  echo '4ac4b6eaba00cde212c48db65cb94291073febca22c5c79fda87091502e80cfd  apng.patch.gz' | sha256sum -c -
  gzip -dc apng.patch.gz > apng.patch
  grep -E '^(---|\+\+\+) ' apng.patch || true
  cp apng.patch "$out/"
  # The standalone libpng patch can contain upstream build files absent from Qt's vendored tree.
  # Report both plausible strip levels, without changing source or allowing fuzz.
  set +e
  for level in 0 1; do
    patch --dry-run --batch --forward --fuzz=0 -d "$libpng" -p"$level" < apng.patch > "$out/dry-run-p$level.txt" 2>&1
    status=$?
    echo "dry-run p$level exit=$status"
    cat "$out/dry-run-p$level.txt"
  done
  set -e
  curl --fail --show-error --silent --location --retry 2 --max-time 120 'https://github.com/mmatyas/pegasus-frontend/releases/download/alpha1/apng_patched_headers.tar.xz' -o upstream-headers.tar.xz
  sha256sum upstream-headers.tar.xz
  tar -tJf upstream-headers.tar.xz > "$out/upstream-header-inventory.txt"
  echo 'Preflight only. No patched build attempted; inspect dry-run output for missing files, rejects and offsets before A03.'
else
  exit 2
fi
