#!/usr/bin/env bash
# Makes RIPTIDE's release archive, zig-out/archive/riptide-VERSION-x86_64-windows.zip
# (#402): riptide.exe built ReleaseSafe for x86_64_v2 (what Windows 11 needs); the
# language servers it carries (.github/servers, pinned by version and
# SHA-256), installed beside it in packages/ by its own package job, which
# downloads each and checks its size and hash; and the licenses of all of it
# in licenses/. For CI on Windows (the job downloads through WinHTTP), for a
# pull request into main, a release, or by hand: it downloads the servers, so
# it is not run on a developer's machine.
set -euo pipefail
cd "$(dirname "$0")/../.."

# x86_64_v2, not the builder's own processor: the archive runs on the
# users' machines, and a release checks it on another runner (#978); a hot
# module that gains at higher levels gets copies for them (rstd.cpu, #998)
zig build -Doptimize=ReleaseSafe -Dcpu=x86_64_v2
exe=zig-out/bin/riptide.exe
version="$("$exe" version | cut -d' ' -f2)"
bash .github/workflows/levels.sh "$exe"
"$exe" cpu | grep -qx "floor: v2" || { echo "::error::riptide.exe is not built for x86_64_v2"; exit 1; }
name="riptide-$version-x86_64-windows"
stage="zig-out/archive/$name"
rm -rf zig-out/archive
mkdir -p "$stage/index"

# the pins, as a package index the job reads
"$exe" package check .github/servers
cp -R .github/servers "$stage/index/packages"
cp "$exe" "$stage/"
# trying again after a pause, as fetch.sh does: a dropped connection would
# else fail the run (a failed download leaves no partial file)
tries=5
for server in .github/servers/*/; do
  package=$(basename "$server")
  for ((try = 1; ; try++)); do
    "$exe" package install "$package" --local "$stage" && break
    if ((try == tries)); then
      echo "::error::$package could not be installed in $tries tries"
      exit 1
    fi
    echo "::warning::installing $package failed (try $try of $tries); trying again"
    sleep $((try * 10))
  done
done
rm -rf "$stage/index" "$stage/downloads"
# the store as the window reads it
"$exe" package list --local "$stage"

# what is bundled, and under which license
mkdir -p "$stage/licenses"
cp LICENSE "$stage/licenses/riptide.txt"
cp licenses/*.txt "$stage/licenses/"
cp vendor/rstd/LICENSE "$stage/licenses/rstd.txt"
cp vendor/rstd/vendor/zigwin32/LICENSE "$stage/licenses/zigwin32.txt"
cp "$stage"/packages/zls/*/LICENSE "$stage/licenses/zls.txt"
cp "$stage"/packages/clangd/*/clangd_*/LICENSE.TXT "$stage/licenses/clangd.txt"

# 7-Zip, which the Windows runners have, where it is not on PATH
command -v 7z > /dev/null || PATH="/c/Program Files/7-Zip:$PATH"
(cd zig-out/archive && 7z a -bso0 "$name.zip" "$name")
(cd zig-out/archive && find "$name" -maxdepth 4 -not -path "*/lib/*" | sort)
echo "zig-out/archive/$name.zip"
