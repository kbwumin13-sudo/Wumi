#!/bin/zsh
# Run from a checkout with an existing Release build (Xcode SwiftPM layout).
# Freeze the baseline before rebuilding. Use the same output directory for both:
#   zsh scripts/performance/r2_backend.zsh before build/r2-run
#   zsh scripts/performance/r2_backend.zsh after build/r2-run
set -euo pipefail
cd "${0:A:h}/../.."
label="${1:?before or after}"
out="${2:?output directory}"
[[ "$label" == before || "$label" == after ]] || exit 2
mkdir -p "$out"
[[ ! -e "$out/$label" ]] || { print -u2 "Already recorded $label"; exit 1; }
if [[ "$label" == before ]]; then
  python3 scripts/performance/r2_backend_fixture.py "$out/data"
else
  [[ -x "$out/before" && -f "$out/data/manifest.json" ]] || exit 2
fi
maps="$PWD/.build/out/Intermediates.noindex/GeneratedModuleMaps"
swiftc -O -I .build/release -I Vendor/Miji/Sources/CSQLite \
  -I Vendor/Miji/Vendor/OilFind/Sources/COilFind/include \
  -Xcc -fmodule-map-file="$maps/CArchive.modulemap" \
  -Xcc -fmodule-map-file="$maps/CContentIndex.modulemap" \
  .build/release/*.o -lz -larchive -lsqlite3 scripts/performance/R2Backend.swift -o "$out/$label"
# Compile only the path folding algorithm. Omit the unused root mapping entry
# point, which depends on the rest of the indexing service.
{
  echo 'import Foundation'
  sed -n '/^enum IndexRelativePath {/,/^}/p' Vendor/Miji/Sources/MijiCore/IncrementalIndexState.swift |
    sed '/    static func from(_ path:/,/^    }/d'
  cat scripts/performance/R2Index.swift
} > "$out/index-$label.swift"
swiftc -O "$out/index-$label.swift" -o "$out/index-$label"
"$out/index-$label" > "$out/index-$label.txt"
if [[ "$label" == after ]]; then
  python3 scripts/performance/r2_backend_compare.py "$out"
fi
