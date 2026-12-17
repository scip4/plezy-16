#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
if [[ ! -d "$TOOLCHAIN/.git" ]]; then
	git clone https://github.com/flutter-tizen/flutter-tizen.git "$TOOLCHAIN"
	git -C "$TOOLCHAIN" checkout --detach "$(config flutter_tizen_sha)"
fi
require_toolchain --bootstrap
toolchain_patch apply
"$TOOLCHAIN/bin/flutter-tizen" --version
if [[ "${1:-}" != --sdk ]]; then exit 0; fi
[[ "$(uname -s)/$(uname -m)" == Linux/x86_64 ]] || {
	echo 'Automated SDK setup requires Linux x86_64; see docs/tizen/BUILD.md for macOS.' >&2
	exit 1
}
: "${TIZEN_SDK:?Set TIZEN_SDK to the desired SDK directory (outside the source tree).}"
if [[ ! -x "$TIZEN_SDK/tools/ide/bin/tizen" ]]; then
	installer="$(mktemp)"
	trap 'rm -f "$installer"' EXIT
	curl --fail --location --retry 3 "$(config sdk_url)" -o "$installer"
	python3 - "$installer" "$(config sdk_sha256)" <<'PY'
import hashlib,sys
with open(sys.argv[1], 'rb') as f:
    actual=hashlib.file_digest(f, 'sha256').hexdigest() if hasattr(hashlib, 'file_digest') else hashlib.sha256(f.read()).hexdigest()
if actual != sys.argv[2]:
    raise SystemExit('Tizen SDK installer SHA-256 mismatch')
PY
	chmod 700 "$installer"
	"$installer" --accept-license "$TIZEN_SDK"
fi
packages=()
while IFS= read -r package; do packages+=("$package"); done < <(config sdk_packages)
"$TIZEN_SDK/package-manager/package-manager-cli.bin" install --accept-license "${packages[@]}"
# The package manager installs the newest tizen-core, which is not pinned. From
# 10.0.19 (2026-12) its `tz` needs glibc 2.34 and fails on the focal image
# (glibc 2.31), so flutter-tizen's .NET build stops. 10.0.18 needs glibc 2.3.4:
# overlay it, hash-checked, when the installed `tz` cannot run here.
tz_glibc_error() {
	local out
	out="$("$TIZEN_SDK/tools/tizen-core/tz" --help 2>&1 || true)"
	[[ "$out" == *"GLIBC_2"* ]]
}
if tz_glibc_error; then
	core_zip="$(mktemp)"
	core_dir="$(mktemp -d)"
	curl --fail --location --retry 3 \
		https://download.tizen.org/sdk/tizenstudio/official/binary/tizen-core_10.0.18_ubuntu-64.zip -o "$core_zip"
	echo "08b60e8f630fe0c3aafa5be9251a75d9ce173f2521375ddb803f9a3cb57f62ec  $core_zip" | sha256sum --check --quiet
	unzip -q "$core_zip" 'data/tools/tizen-core/*' -d "$core_dir"
	cp -a "$core_dir/data/tools/tizen-core/." "$TIZEN_SDK/tools/tizen-core/"
	rm -rf "$core_zip" "$core_dir"
	chmod +x "$TIZEN_SDK/tools/tizen-core/tz"
	if tz_glibc_error; then echo 'tizen-core 10.0.18 still needs a newer glibc' >&2; exit 1; fi
	echo 'tizen-core: using pinned 10.0.18 (installed tz needs a newer glibc).'
fi
"$TOOLCHAIN/bin/flutter-tizen" doctor -v
