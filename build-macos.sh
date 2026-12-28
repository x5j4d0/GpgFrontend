#!/usr/bin/env bash
#
# build-macos.sh — Build GpgFrontend natively on macOS (Apple Silicon or Intel)
#
# Produces a runnable GpgFrontend.app you build yourself from source — no .dmg,
# no Docker, no code signing. Derived from the project's own CI (.github/
# workflows/build.yml) and CMake logic.
#
# Uses the Xcode generator (-G Xcode): the project's src/CMakeLists.txt only
# sets MACOSX_BUNDLE / Info.plist / icon on the app target when
# CMAKE_GENERATOR is "Xcode" (see CMakeLists.txt:28, XCODE_BUILD). With Ninja
# or Unix Makefiles it silently falls back to building a bare CLI-style
# executable — no .app is ever produced. Requires the full Xcode.app
# (`xcodebuild -version`), not just the Command Line Tools.
#
# Usage:
#   cd /path/to/GpgFrontend
#   ./build-macos.sh
#
# Optional env toggles:
#   BUILD_TYPE=RelWithDebInfo   # or Release / Debug (default matches CI)
#   STATIC_GPGME=1              # self-contained static gpgme (like the release)
#                              # default 0 = link Homebrew's gpgme (simpler)
#   BUILD_MODE=release          # or nightly. release shares the "GpgFrontend"
#                              # profile with official builds; nightly gets a
#                              # separate "GpgFrontendTesting" profile and name
#
set -euo pipefail

BUILD_TYPE="${BUILD_TYPE:-RelWithDebInfo}"
STATIC_GPGME="${STATIC_GPGME:-0}"
BUILD_MODE="${BUILD_MODE:-release}"
JOBS="$(sysctl -n hw.logicalcpu)"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# --- 0. Sanity checks ---------------------------------------------------------
[[ "$(uname -s)" == "Darwin" ]] || die "This script is for macOS only."
[[ -f CMakeLists.txt && -d third_party/gpgme ]] || \
  die "Run this from the root of the GpgFrontend checkout."

command -v brew >/dev/null || die "Homebrew not found. Install from https://brew.sh"
xcode-select -p >/dev/null 2>&1 || die "Xcode Command Line Tools missing. Run: xcode-select --install"
xcodebuild -version >/dev/null 2>&1 || die "Full Xcode.app not found (the CLI tools alone aren't enough for -G Xcode). Install Xcode from the App Store, then: sudo xcode-select -s /Applications/Xcode.app"

# --- 1. Dependencies (Homebrew) ----------------------------------------------
# Build tools + autotools (for the vendored gpgme chain) + libs + gnupg runtime.
# Only install what's actually missing -- 'brew install' on an already-current
# formula is a harmless no-op, but checking first skips the network/resolve
# overhead for a dozen formulae on every run.
REQUIRED_FORMULAE=(
  cmake ninja ccache pkg-config
  autoconf automake libtool texinfo gettext
  qt libarchive libsodium googletest gnupg gpgme openssl@3
)
MISSING_FORMULAE=""
for f in "${REQUIRED_FORMULAE[@]}"; do
  brew list --versions "$f" >/dev/null 2>&1 || MISSING_FORMULAE+="$f "
done
if [[ -n "${MISSING_FORMULAE}" ]]; then
  log "Installing missing Homebrew dependencies: ${MISSING_FORMULAE}"
  # shellcheck disable=SC2086
  brew install $MISSING_FORMULAE
else
  log "All Homebrew dependencies already installed."
fi

QT_PREFIX="$(brew --prefix qt)"
OPENSSL_PREFIX="$(brew --prefix openssl@3)"
export CMAKE_PREFIX_PATH="${QT_PREFIX}${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"

# --- 2. Rust toolchain (needed by corrosion for the rPGP backend) ------------
if ! command -v rustc >/dev/null 2>&1; then
  log "Rust not found — installing via rustup..."
  brew list rustup >/dev/null 2>&1 || brew install rustup
  # rustup is keg-only (it conflicts with the separate 'rust' formula), so its
  # bin dir isn't symlinked into the Homebrew prefix -- put it on PATH here.
  RUSTUP_PREFIX="$(brew --prefix rustup)"
  export PATH="${RUSTUP_PREFIX}/bin:${PATH}"
  rustup default stable
fi
command -v rustc >/dev/null || die "rustc still not on PATH. Add \"$(brew --prefix rustup)/bin\" to PATH and rerun."
log "Using $(rustc --version)"

# Rust 1.97.1 with Xcode 27.3's linker built proc-macro dylibs that macOS
# refused to load ("mis-aligned LINKEDIT string pool", then "can't find crate
# for `serde_derive`" and the like). Xcode sets MACOSX_DEPLOYMENT_TARGET, which
# switches the linker to chained fixups. Rust 1.101.0 is verified to work.
RUST_MIN="1.101.0"
RUST_VER="$(rustc --version | awk '{print $2}')"
if ! printf '%s\n%s\n' "${RUST_MIN}" "${RUST_VER%%-*}" | sort -V -C; then
  die "Rust ${RUST_VER} is older than ${RUST_MIN}, which this Xcode needs. Run: rustup update stable"
fi

# --- 3. Submodules ------------------------------------------------------------
log "Syncing git submodules (gpgme, libassuan, libgpg-error, corrosion, ...)"
git submodule update --init --recursive

# --- 4. Configure -------------------------------------------------------------
CMAKE_ARGS=(
  -B build -G Xcode
  -DCMAKE_BUILD_TYPE="${BUILD_TYPE}"
  -DCMAKE_PREFIX_PATH="${QT_PREFIX}"
  -DOPENSSL_ROOT_DIR="${OPENSSL_PREFIX}"
  # "installed" = normal /Applications app with data in the usual user
  # locations; deliberately not "sandbox" (that flavor moves key databases
  # into the app container and drops GnuPG/gpg-agent integration).
  -DGPGFRONTEND_BUILD_FLAVOR=installed
  -DGPGFRONTEND_BUILD_MODE="${BUILD_MODE}"
)
if [[ "${STATIC_GPGME}" == "1" ]]; then
  # This flag => third_party/CMakeLists.txt ExternalProject builds
  # libgpg-error/libassuan/gpgme statically and links them into the core.
  log "Configuring with STATIC gpgme (self-contained, like the official release)"
  CMAKE_ARGS+=( -DGPGFRONTEND_LINK_GPGME_INTO_CORE=ON )
else
  log "Configuring against Homebrew gpgme (simpler; app depends on brew gpgme)"
fi

# An Xcode upgrade removes the old SDK, but CMake keeps its saved paths into it
# and fails much later with something unrelated-looking ("ICU version header
# not found"). Stop here instead if the cache names an SDK that no longer exists.
if [[ -f build/CMakeCache.txt ]]; then
  STALE_SDK=""
  while IFS= read -r sdk; do
    [[ -d "${sdk}" ]] || { STALE_SDK="${sdk}"; break; }
  # The class stops at "][", which joins list entries in the cache. "]" leads
  # and "[" trails so no "[=" forms (an equivalence class to POSIX regex).
  done < <(grep -oE '/[^]=;:" []*/MacOSX[0-9.]*\.sdk' build/CMakeCache.txt | sort -u)
  if [[ -n "${STALE_SDK}" ]]; then
    die "build/ was configured against ${STALE_SDK}, which no longer exists (Xcode upgraded?). Run: rm -rf build && ./build-macos.sh"
  fi
fi

log "cmake ${CMAKE_ARGS[*]}"
cmake "${CMAKE_ARGS[@]}"

# --- 5. Build -----------------------------------------------------------------
# Xcode is a multi-config generator: BUILD_TYPE only takes effect via --config
# here (the earlier -DCMAKE_BUILD_TYPE feeds the vendored autotools/corrosion
# sub-builds, which aren't multi-config aware).
#
# The trailing xcodebuild settings disable signing, mirroring upstream CI's
# unsigned build job: src/CMakeLists.txt bakes a team, identity and profile
# specifier into the project, and Xcode would otherwise try to resolve them.
log "Building with ${JOBS} parallel jobs (first build is slow — Qt + Rust + gpgme)"
cmake --build build --config "${BUILD_TYPE}" --parallel "${JOBS}" -- \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER=""

# --- 6. Locate the app bundle -------------------------------------------------
APP="$(find build -maxdepth 4 -name 'GpgFrontend.app' -type d | head -n1 || true)"
[[ -n "${APP}" ]] || die "Build finished but no GpgFrontend.app was found under build/. Check the build log."

log "Built: ${APP}"

# --- 7. Stage the modules ----------------------------------------------------
# Mirrors upstream CI (.github/workflows/build.yml, macOS module steps). The
# build leaves each module native as a symlink into Xcode's output; cmake
# --install would copy the link, not the file, so materialize them first.
MODULE_ROOT="build/staging/lib/gpgfrontend/modules"
EXPECTED_MODULES="$(scripts/build_info.sh build module_count)"
log "Staging ${EXPECTED_MODULES} modules (cmake --install, runtime component)"
while IFS= read -r link; do
  cp -L "$link" "$link.real" && mv -f "$link.real" "$link"
done < <(find build/artifacts/modules -type l)
rm -rf build/staging
cmake --install build --config "${BUILD_TYPE}" --component runtime \
  --prefix build/staging
[[ -d "${MODULE_ROOT}" ]] || die "No module tree at ${MODULE_ROOT} after install."

# Homebrew's Qt links by absolute path (<brew>/opt/qtbase/lib/QtCore.framework/
# ...), where CI's Qt links via @rpath. Upstream's dependency bundler only skips
# @rpath/system references, so with Homebrew Qt it would copy a loose second
# QtCore next to every module -- two Qt instances in one process. Point the
# modules at @rpath instead, as CI's Qt does; the module rpath @loader_path/../..
# resolves to Contents/Frameworks, where macdeployqt puts the app's one Qt.
log "Normalizing module Qt references to @rpath (Homebrew Qt)"
while IFS= read -r native; do
  rewrote=0
  while IFS= read -r dep; do
    case "${dep}" in
      @*) continue ;;
      */Qt*.framework/*)
        install_name_tool -change "${dep}" "@rpath/${dep#*/lib/}" "${native}"
        rewrote=1 ;;
    esac
  done < <(otool -L "${native}" | tail -n +2 | sed 's/^[[:space:]]*//;s/ (compatibility.*//')
  if [[ "${rewrote}" -eq 1 ]]; then
    codesign --force --sign - "${native}" >/dev/null 2>&1
  fi
done < <(find "${MODULE_ROOT}" -path '*/native/*' -type f -name '*.dylib')

# Pull each module's remaining private Homebrew deps (e.g. OpenSSL for m_email)
# into its own namespace so the bundle never depends on Homebrew at runtime.
scripts/bundle_macos_module_deps.sh --namespace-root "${MODULE_ROOT}"

# --- 8. Place the modules in the bundle ---------------------------------------
# Descriptors go under Resources, executable code under Frameworks.
DESC_ROOT="${APP}/Contents/Resources/modules"
NATIVE_ROOT="${APP}/Contents/Frameworks/GpgFrontendModules"
rm -rf "${DESC_ROOT}" "${NATIVE_ROOT}"
mkdir -p "${DESC_ROOT}" "${NATIVE_ROOT}"
placed=0
for ns in "${MODULE_ROOT}"/*/; do
  key="$(basename "$ns")"
  [[ -f "$ns/module.gfmodule" ]] || continue
  mkdir -p "${DESC_ROOT}/${key}" "${NATIVE_ROOT}/${key}"
  cp "$ns/module.gfmodule" "${DESC_ROOT}/${key}/"
  cp "$ns"native/*.dylib "${NATIVE_ROOT}/${key}/"
  placed=$((placed + 1))
done
[[ "${placed}" -eq "${EXPECTED_MODULES}" ]] || \
  die "Placed ${placed} modules, expected ${EXPECTED_MODULES}."
log "Placed ${placed} modules in the bundle."

# --- 9. Bundle Qt so it runs standalone --------------------------------------
# Each module native is passed explicitly: modules use Qt frameworks the app
# itself doesn't (QtConcurrent, QtXml), and macdeployqt only deploys what the
# binaries it is told about link against.
EXECUTABLES=()
while IFS= read -r native; do
  EXECUTABLES+=("-executable=${native}")
done < <(find "${NATIVE_ROOT}" -type f -name '*.dylib' | sort)
log "Deploying Qt frameworks into the bundle (macdeployqt, ${#EXECUTABLES[@]} module natives)..."
"${QT_PREFIX}/bin/macdeployqt" "${APP}" -verbose=1 -always-overwrite \
  -libpath="${QT_PREFIX}/lib" \
  "${EXECUTABLES[@]}"

# --- 10. Verify the modules would actually load -------------------------------
log "Verifying bundled modules (upstream's verify_macos_bundle_modules.sh)"
scripts/verify_macos_bundle_modules.sh \
  --app "${APP}" \
  --namespace-root "${MODULE_ROOT}" \
  --packager "$(scripts/build_info.sh build module_packager)" \
  --expect-count "${EXPECTED_MODULES}"

# --- 11. Ad-hoc seal ----------------------------------------------------------
# Not identity signing: Apple Silicon refuses to run any Mach-O without at
# least an ad-hoc signature, and install_name_tool/macdeployqt invalidate the
# ones the linker wrote. "-" signs with no certificate, trusted by no one but
# this machine.
log "Re-sealing the bundle with an ad-hoc signature"
codesign --force --deep --sign - "${APP}"
codesign --verify --deep --strict "${APP}"

cat <<EOF

--------------------------------------------------------------------------------
Done. To run:

    open "${APP}"

If macOS Gatekeeper blocks it (unsigned): right-click the app > Open, or
    xattr -dr com.apple.quarantine "${APP}"

Requires GnuPG at runtime — installed above via 'brew install gnupg' (gpg).
--------------------------------------------------------------------------------

TROUBLESHOOTING
  * "No CMAKE_CXX_COMPILER could be found" / xcodebuild plugin dlopen errors
    during configure: Xcode's simulator/toolchain components are out of date
    for this Xcode version. Run once:
        xcodebuild -runFirstLaunch
  * "makeinfo: command not found" during the gpgme chain (STATIC_GPGME=1):
        brew link --force texinfo   # texinfo is keg-only
  * CMake can't find Qt:  echo "\$CMAKE_PREFIX_PATH"  should point at $(brew --prefix qt)
  * Rust errors from corrosion:  ensure rustup's bin dir is on PATH, e.g.
        export PATH="$(brew --prefix rustup)/bin:\$PATH"   then rerun.
  * "can't find crate for \`serde_derive\`" / "mis-aligned LINKEDIT string pool":
    Rust too old for this Xcode's linker.  rustup update stable, then move
    aside or delete build/${BUILD_TYPE}/cargo and rerun.
  * gpgme not found (STATIC_GPGME=0):  ensure 'brew install gpgme' succeeded and
        'pkg-config --exists gpgme && echo ok' prints ok.
  * Switching generators (e.g. you built before this script used Xcode):
    CMake refuses to reconfigure an existing cache with a different
    generator, so a clean rebuild is required, not just a re-run.
  * After an Xcode upgrade (e.g. "ICU version header not found"): the cache
    still points at the old SDK.  rm -rf build && ./build-macos.sh
  * Clean slate:  rm -rf build && ./build-macos.sh
EOF
