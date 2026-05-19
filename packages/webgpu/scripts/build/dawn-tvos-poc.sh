#!/usr/bin/env bash
set -euo pipefail

# Experimental tvOS-only Dawn build helper for react-native-wgpu.
#
# This intentionally avoids recursive submodule checkout. Dawn/Chromium deps are
# fetched by CMake/gclient-aware Dawn logic, while recursive Git submodules can
# wander into private chrome-internal repos.
#
# Usage from repo root:
#   cd packages/webgpu && yarn build-dawn-tvos
# or:
#   bash packages/webgpu/scripts/build/dawn-tvos-poc.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_ROOT="$(cd "$PACKAGE_ROOT/../.." && pwd)"
DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-15.1}"

log() { printf '\033[1;36m%s\033[0m\n' "$*"; }
err() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; }

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    err "Missing required command: $1"
    exit 1
  fi
}

require_cmd cmake
require_cmd ninja
require_cmd xcodebuild
require_cmd xcrun
require_cmd python3

cd "$REPO_ROOT"

if [[ ! -d externals/dawn ]]; then
  log "Initializing Dawn submodule..."
  git submodule update --init externals/dawn
fi

if ! xcrun --sdk appletvos --show-sdk-path >/dev/null 2>&1; then
  err "Could not locate AppleTVOS SDK. Check Xcode selection with xcode-select."
  exit 1
fi

if ! xcrun --sdk appletvsimulator --show-sdk-path >/dev/null 2>&1; then
  err "Could not locate AppleTVSimulator SDK. Check Xcode selection with xcode-select."
  exit 1
fi

COMMON_ARGS=(
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SAMPLES=OFF
  -DTINT_BUILD_TESTS=OFF
  -DTINT_BUILD_CMD_TOOLS=OFF
  -DTINT_BUILD_IR_BINARY=OFF
  -DDAWN_BUILD_SAMPLES=OFF
  -DDAWN_USE_GLFW=OFF
  -DDAWN_FETCH_DEPENDENCIES=ON
  -DDAWN_ENABLE_DESKTOP_GL=OFF
  -DDAWN_ENABLE_OPENGLES=OFF
  -DBUILD_SHARED_LIBS=OFF
  -DDAWN_BUILD_MONOLITHIC_LIBRARY=STATIC
  -DCMAKE_TOOLCHAIN_FILE="$PACKAGE_ROOT/scripts/build/apple.toolchain.cmake"
  -DDEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
)

build_dawn_slice() {
  local label="$1"
  local platform="$2"
  log "Building Dawn $label ($platform)..."
  GIT_TERMINAL_PROMPT=0 cmake \
    -S externals/dawn \
    -B "externals/dawn/out/$label" \
    -G Ninja \
    "${COMMON_ARGS[@]}" \
    -DPLATFORM="$platform"

  GIT_TERMINAL_PROMPT=0 cmake --build "externals/dawn/out/$label" --target webgpu_dawn || \
    GIT_TERMINAL_PROMPT=0 cmake --build "externals/dawn/out/$label"
}

build_dawn_slice apple_arm64_appletvos TVOS
build_dawn_slice apple_arm64_appletvsimulator SIMULATORARM64_TVOS

log "Creating tvOS-only libwebgpu_dawn.xcframework..."
rm -rf "$PACKAGE_ROOT/libs/apple/libwebgpu_dawn.xcframework"
mkdir -p "$PACKAGE_ROOT/libs/apple"

xcodebuild -create-xcframework \
  -library "$REPO_ROOT/externals/dawn/out/apple_arm64_appletvos/src/dawn/native/libwebgpu_dawn.a" \
  -library "$REPO_ROOT/externals/dawn/out/apple_arm64_appletvsimulator/src/dawn/native/libwebgpu_dawn.a" \
  -output "$PACKAGE_ROOT/libs/apple/libwebgpu_dawn.xcframework"

log "Copying Dawn/WebGPU headers into packages/webgpu/cpp..."
export REPO_ROOT PACKAGE_ROOT
python3 <<'PY'
from pathlib import Path
import os
import shutil

repo = Path(os.environ["REPO_ROOT"])
pkg = Path(os.environ["PACKAGE_ROOT"])
cpp = pkg / "cpp"
dawn = repo / "externals/dawn"

candidates = [
    repo / "externals/dawn/out/apple_arm64_appletvos/gen/include",
    repo / "externals/dawn/out/apple_arm64_appletvsimulator/gen/include",
    repo / "externals/dawn/out/android_arm64-v8a/gen/include",
]

generated_include = None
for candidate in candidates:
    if (candidate / "webgpu").exists() and (candidate / "dawn").exists():
        generated_include = candidate
        break

if generated_include is None:
    for candidate in (repo / "externals/dawn/out").glob("**/gen/include"):
        if (candidate / "webgpu").exists() and (candidate / "dawn").exists():
            generated_include = candidate
            break

if generated_include is None:
    raise SystemExit("Could not find Dawn generated headers under externals/dawn/out/**/gen/include")

def copytree_contents(src: Path, dst: Path) -> None:
    if not src.exists():
        return
    dst.mkdir(parents=True, exist_ok=True)
    for item in src.iterdir():
        target = dst / item.name
        if item.is_dir():
            shutil.copytree(item, target, dirs_exist_ok=True)
        else:
            shutil.copy2(item, target)

for name in ["webgpu", "dawn"]:
    shutil.rmtree(cpp / name, ignore_errors=True)
    (cpp / name).mkdir(parents=True, exist_ok=True)

copytree_contents(generated_include / "webgpu", cpp / "webgpu")
copytree_contents(generated_include / "dawn", cpp / "dawn")
copytree_contents(dawn / "include/webgpu", cpp / "webgpu")
copytree_contents(dawn / "include/dawn", cpp / "dawn")

# Match packages/webgpu/scripts/build/dawn.ts post-processing.
proc_table = cpp / "dawn/dawn_proc_table.h"
if proc_table.exists():
    s = proc_table.read_text()
    s = s.replace('#include "dawn/webgpu.h"', '#include "webgpu/webgpu.h"')
    proc_table.write_text(s)

for header in ["webgpu.h", "webgpu_cpp.h", "webgpu_cpp_print.h"]:
    src = cpp / "dawn" / header
    if src.exists():
        shutil.copy2(src, cpp / "webgpu" / header)

for path in [
    cpp / "dawn/webgpu.h",
    cpp / "dawn/webgpu_cpp.h",
    cpp / "dawn/wire",
    cpp / "webgpu/webgpu_cpp_print.h",
]:
    if path.is_dir():
        shutil.rmtree(path)
    elif path.exists():
        path.unlink()

(pkg / "libs").mkdir(parents=True, exist_ok=True)
dawn_json = dawn / "src/dawn/dawn.json"
if dawn_json.exists():
    shutil.copy2(dawn_json, pkg / "libs/dawn.json")

required = [
    cpp / "webgpu/webgpu.h",
    cpp / "webgpu/webgpu_cpp.h",
    cpp / "dawn/dawn_proc_table.h",
]
missing = [p for p in required if not p.exists()]
if missing:
    raise SystemExit("Missing required headers after copy:\n" + "\n".join(map(str, missing)))

print(f"Using generated headers from: {generated_include}")
for path in required:
    print(f"OK: {path.relative_to(repo)}")
PY

log "Validating tvOS XCFramework..."
plutil -p "$PACKAGE_ROOT/libs/apple/libwebgpu_dawn.xcframework/Info.plist"

log "Done. Generated: $PACKAGE_ROOT/libs/apple/libwebgpu_dawn.xcframework"
log "Next: cd $PACKAGE_ROOT && npm pack --pack-destination <your tvOS app>"
