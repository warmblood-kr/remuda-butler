#!/usr/bin/env bash
# Build a platform-independent release from the tracked runtime files.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

if [[ $# != 2 ]]; then
  echo 'Usage: scripts/package-butler.sh VERSION OUTPUT_DIRECTORY' >&2
  exit 2
fi
version=$1
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-nightly\.[0-9]{14}\.[0-9a-f]{7})?$ ]]; then
  echo "Invalid Butler package version: $version" >&2
  exit 2
fi
output=$2
mkdir -p "$output"
output=$(cd "$output" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Fail on modes the installer cannot accept. Exclude every path outside
# the manifest, license and runtime subtree.
git ls-tree -r HEAD -- extension.toml LICENSE packages/butler > "$work/tree"
if ! awk '$1 != "100644" || $2 != "blob" { invalid = 1 } END { exit invalid || NR < 3 }' "$work/tree"; then
  echo 'Butler package must consist of regular runtime files' >&2
  exit 1
fi
git archive HEAD extension.toml LICENSE packages/butler | tar -xf - -C "$work"
manifest=$work/extension.toml
grep -Fxq 'name = "butler"' "$manifest"
grep -Fxq 'entry = "packages/butler/init.lua"' "$manifest"
grep -Fxq 'api = "remuda-lua-v1"' "$manifest"
test -s "$work/packages/butler/init.lua"

# Keep only Lua and files explicitly declared as assets in the manifest.
while IFS= read -r file; do
  path=${file#"$work/"}
  case "$path" in
    *.lua) ;;
    *) if ! grep -E '^assets[[:space:]]*=' "$manifest" | grep -Fq "\"$path\""; then
         echo "Undeclared Butler runtime file: $path" >&2
         exit 1
       fi ;;
  esac
done < <(find "$work/packages/butler" -type f | LC_ALL=C sort)

awk -v version="$version" '
  BEGIN { printf "version = \"%s\"\n", version }
  !/^[[:space:]]*version[[:space:]]*=/ {print}
' "$manifest" > "$work/release-manifest"
mv "$work/release-manifest" "$manifest"

archive="remuda-butler-$version.tar.gz"
# The release runner uses GNU tar. Use gtar on macOS if installed.
tar_command=tar
if command -v gtar >/dev/null; then tar_command=gtar; fi
if "$tar_command" --version | grep -q 'GNU tar'; then
  "$tar_command" --sort=name --format=ustar --mtime=@0 --owner=0 --group=0 --numeric-owner \
    -C "$work" -cf - extension.toml LICENSE packages/butler | gzip -n > "$work/$archive"
else
  # BSD tar gets a sorted explicit file list without recursing into folders.
  (cd "$work" && touch -t 197001020000 extension.toml LICENSE
    find packages/butler -type f -exec touch -t 197001020000 '{}' +
    { printf '%s\n' extension.toml LICENSE; find packages/butler -type f; } |
      LC_ALL=C sort | COPYFILE_DISABLE=1 "$tar_command" --format=ustar -cf - -T -
  ) | gzip -n > "$work/$archive"
fi
mv "$work/$archive" "$output/$archive"
(cd "$output" && shasum -a 256 "$archive" > SHA256SUMS)
