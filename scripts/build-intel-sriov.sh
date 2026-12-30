#!/usr/bin/env bash
# build-intel-sriov.sh - build one strongtz SR-IOV driver for an
# Unraid kernel, packaged as a Slackware .txz installable on the server.
#
# Select exactly one driver with DRIVER=i915 (default) or DRIVER=xe.
#
# Works both locally and inside GitHub Actions (cloud build):
#   1. fetch the ich777 Unraid kernel source tree (prebuilt, no kernel rebuild)
#   2. clone strongtz/i915-sriov-dkms at the requested ref (default: master,
#      so the package always carries the newest upstream fixes, not just the
#      last tagged release)
#   3. apply Unraid slab and DRM client-event compatibility patches
#   4. build only the selected driver + intel_sriov_compat (no kvmgt package)
#   5. package into <driver>-sriov-<ver>-<kernel>-Unraid-<build>.txz + md5
#
# Outputs land in ./out (or $OUT_DIR).

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/package-version.sh"

# ---------- config (overridable via environment) ----------
DRIVER="${DRIVER:-i915}"
case "$DRIVER" in i915) OTHER_DRIVER=xe ;; xe) OTHER_DRIVER=i915 ;; *) echo 'ERROR: DRIVER must be i915 or xe' >&2; exit 1 ;; esac
KERNEL_RELEASE="${KERNEL_RELEASE:-${TARGET_KERNEL_VERSION:-6.18.58}-Unraid}"
TARGET_KERNEL_VERSION="${TARGET_KERNEL_VERSION:-${KERNEL_RELEASE%-Unraid}}"
JOBS="${JOBS:-$(nproc --all)}"
KERNEL_ARCHIVE_URL="${KERNEL_ARCHIVE_URL:-https://github.com/ich777/unraid_kernel/releases/download/${KERNEL_RELEASE}/linux-${KERNEL_RELEASE}.tar.xz}"
# Per-release SHA256 of the ich777 kernel archive; unknown releases fall back
# to no check so builds for new kernels keep working.
case "${KERNEL_RELEASE}" in
  6.18.44-Unraid) DEFAULT_KERNEL_SHA256="618df8d001e9f98b95306eb2eac4cb776d0bf4b98061f0f4cedbc10c1468858d" ;;
  6.18.45-Unraid) DEFAULT_KERNEL_SHA256="365dee16bbd9c505d36a0d0a1a2bc63723f8a8d55b2f7c7991d806a4c849df7b" ;;
  6.18.46-Unraid) DEFAULT_KERNEL_SHA256="e8969f6a5d31106ae5ebf821ba128e043dcda78bc5f1f1a6344a8e46c9c9e280" ;;
  6.18.47-Unraid) DEFAULT_KERNEL_SHA256="72822aea43a7d6dab3ae7a8489481a583504896927c1ce7117df8ab1b46d173f" ;;
  6.18.52-Unraid) DEFAULT_KERNEL_SHA256="5b61827a519d14af6cbfc16b7fdb22847094d2ae2a27764b2335b9a1b631431f" ;;
  6.18.54-Unraid) DEFAULT_KERNEL_SHA256="5c8795f9c7a60a01f7135018d0339466f180c7d2bef6f2b35bae8711783c6e00" ;;
  6.18.58-Unraid) DEFAULT_KERNEL_SHA256="da2ae45037a7f8049bbc9eeb306cf5385f59216c8c055c6ee827d243b016e962" ;;
  6.18.59-Unraid) DEFAULT_KERNEL_SHA256="1d7d9d052fae45c33651b686b161ec1a41fa928f3655f181e760d155d22f9d4e" ;;
  6.18.60-Unraid) DEFAULT_KERNEL_SHA256="a623319a2651767adcb7551dc356676830c89f77a4909722876c874e3829bbdd" ;;
  *)              DEFAULT_KERNEL_SHA256="" ;;
esac
KERNEL_ARCHIVE_SHA256="${KERNEL_ARCHIVE_SHA256:-${DEFAULT_KERNEL_SHA256}}"
# Full ich777 kernel archives are ~280 MiB; guard against tiny partial uploads.
KERNEL_MIN_BYTES="${KERNEL_MIN_BYTES:-52428800}"
I915_SRIOV_REPO="${I915_SRIOV_REPO:-https://github.com/strongtz/i915-sriov-dkms.git}"
# Default to upstream master so builds always include the latest patches
# (tagged releases lag behind; master carries e.g. the VF/PF hardening).
I915_SRIOV_REF="${I915_SRIOV_REF:-master}"
I915_SRIOV_COMMIT="${I915_SRIOV_COMMIT:-}"
I915_MAX_VFS="${I915_MAX_VFS:-7}"
PACKAGE_BUILD="${PACKAGE_BUILD:-1}"
CC="${CC:-gcc}"
HOSTCC="${HOSTCC:-$CC}"
CXX="${CXX:-g++}"
HOSTCXX="${HOSTCXX:-$CXX}"
export CC HOSTCC CXX HOSTCXX

DOWNLOAD_DIR="${DOWNLOAD_DIR:-$ROOT_DIR/downloads}"
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/build}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
KERNEL_DIR="$BUILD_DIR/linux-${TARGET_KERNEL_VERSION}"
I915_DIR="$BUILD_DIR/i915-sriov-dkms-${DRIVER}-${I915_SRIOV_REF}"

mkdir -p "$DOWNLOAD_DIR" "$BUILD_DIR" "$OUT_DIR"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

[[ "$PACKAGE_BUILD" =~ ^[1-9][0-9]*$ ]] || die "PACKAGE_BUILD must be a positive integer (CI resolves auto before building)"

kmake() {
  make -C "$KERNEL_DIR" CC="$CC" HOSTCC="$HOSTCC" CXX="$CXX" HOSTCXX="$HOSTCXX" "$@"
}

need_cmd "$CC"
COMPILER_VERSION="$("$CC" --version | head -1)"

# ---------- 1. kernel source tree ----------
log "Fetching ich777 kernel tree ${KERNEL_RELEASE}"
need_cmd curl
need_cmd tar
mkdir -p "$KERNEL_DIR"
KERNEL_ARCHIVE="$DOWNLOAD_DIR/linux-${KERNEL_RELEASE}.tar.xz"
if [ ! -s "$KERNEL_ARCHIVE" ]; then
  curl -L --fail --retry 3 --retry-delay 5 --connect-timeout 20 -o "$KERNEL_ARCHIVE.tmp" "$KERNEL_ARCHIVE_URL"
  mv "$KERNEL_ARCHIVE.tmp" "$KERNEL_ARCHIVE"
fi
kernel_archive_bytes="$(wc -c < "$KERNEL_ARCHIVE")"
if [ -n "$KERNEL_ARCHIVE_SHA256" ]; then
  echo "$KERNEL_ARCHIVE_SHA256  $KERNEL_ARCHIVE" | sha256sum -c - >/dev/null || {
    rm -f "$KERNEL_ARCHIVE"
    die "Kernel archive checksum mismatch"
  }
elif [ "$kernel_archive_bytes" -lt "$KERNEL_MIN_BYTES" ]; then
  rm -f "$KERNEL_ARCHIVE"
  die "Kernel archive linux-${KERNEL_RELEASE}.tar.xz is only ${kernel_archive_bytes} bytes (< ${KERNEL_MIN_BYTES}); upstream archive is incomplete"
fi

if [ ! -s "$KERNEL_DIR/.config" ] || [ ! -s "$KERNEL_DIR/Module.symvers" ]; then
  log "Extracting kernel tree (this is a large archive, be patient)"
  tar -xf "$KERNEL_ARCHIVE" -C "$KERNEL_DIR"
fi
if [ ! -s "$KERNEL_DIR/.config" ]; then
  rm -f "$KERNEL_ARCHIVE"
  die "Kernel tree missing .config (archive size was ${kernel_archive_bytes} bytes)"
fi
if [ ! -s "$KERNEL_DIR/Module.symvers" ]; then
  rm -f "$KERNEL_ARCHIVE"
  die "Kernel tree missing Module.symvers (archive size was ${kernel_archive_bytes} bytes)"
fi

# ---------- 2. strongtz source ----------
log "Fetching i915-sriov-dkms ${I915_SRIOV_REF}"
need_cmd git
# Fetch any ref (branch, tag or commit SHA) at depth 1. `git fetch origin <sha>`
# works on GitHub (allowAnySHA1InWant), so master HEAD can be pinned exactly.
# Do not reset or clean a previous checkout: it may contain local debugging
# changes. Repeated builds use a fresh directory and leave it for inspection.
if [ -e "$I915_DIR" ]; then
  I915_DIR="$(mktemp -d "$BUILD_DIR/i915-sriov-dkms-${DRIVER}.XXXXXX")"
else
  mkdir -p "$I915_DIR"
fi
git -C "$I915_DIR" init -q
git -C "$I915_DIR" remote add origin "$I915_SRIOV_REPO"
git -C "$I915_DIR" fetch --depth 1 origin "$I915_SRIOV_REF"
git -C "$I915_DIR" checkout --detach FETCH_HEAD
SOURCE_COMMIT="$(git -C "$I915_DIR" rev-parse HEAD)"
if [ -n "$I915_SRIOV_COMMIT" ]; then
  [ "$SOURCE_COMMIT" = "$I915_SRIOV_COMMIT" ] || die "i915 commit mismatch: expected $I915_SRIOV_COMMIT, got $SOURCE_COMMIT"
fi
if [ -n "${SOURCE_FINGERPRINT:-}" ]; then
  need_cmd python3
  actual_fingerprint="$(python3 "$ROOT_DIR/scripts/ci-build.py" source-fingerprint --driver "$DRIVER" --source-dir "$I915_DIR")"
  [ "$actual_fingerprint" = "$SOURCE_FINGERPRINT" ] || die "$DRIVER source fingerprint mismatch: expected $SOURCE_FINGERPRINT, got $actual_fingerprint"
fi

# Use the fetched snapshot's committer date, never the build date or DKMS
# version. UTC keeps local git timestamps consistent with the GitHub API.
SOURCE_DATE="$(snapshot_date_utc "$(git -C "$I915_DIR" log -1 --format=%ct)")"
PKG_VERSION="$(normalize_package_version "${PACKAGE_VERSION:-$SOURCE_DATE}")"
PKG_NAME="${DRIVER}-sriov-${PKG_VERSION}-${KERNEL_RELEASE}-${PACKAGE_BUILD}"
{
  log "Upstream commit: $SOURCE_COMMIT"
  log "Upstream date: $SOURCE_DATE (UTC)"
  log "Package version: $PKG_VERSION"
  log "Package: ${PKG_NAME}.txz"
  log "Compiler: $COMPILER_VERSION"
  log "Driver: $DRIVER (only this driver and intel_sriov_compat are packaged)"
  if [ -n "${SOURCE_FINGERPRINT:-}" ]; then log "Source fingerprint: $SOURCE_FINGERPRINT"; fi
  if [ -n "${RECIPE_FINGERPRINT:-}" ]; then log "Recipe fingerprint: $RECIPE_FINGERPRINT"; fi
  if [ -n "${BUILD_KEY:-}" ]; then log "Build key: $BUILD_KEY"; fi
} 2>&1 | tee "$OUT_DIR/build-${DRIVER}.log"

# ---------- 3. Unraid compatibility patches ----------
apply_compat_patch() {
  local patch_name="$1"
  local patch="$ROOT_DIR/patches/$patch_name"
  log "Applying $patch_name"
  git -C "$I915_DIR" apply --check "$patch"
  git -C "$I915_DIR" apply "$patch"
}

has_upstream_drm_client_compat() {
  local driver="$I915_DIR/drivers/gpu/drm/i915/display/intel_display_driver.c"
  [ -f "$I915_DIR/conftest.sh" ] && [ -f "$driver" ] &&
    grep -Eq '^[[:space:]]+drm_client_dev_suspend_one_arg([[:space:]]|$)' "$I915_DIR/Makefile" &&
    grep -Fq 'compile_check "$CODE" "IDB_DRM_CLIENT_DEV_SUSPEND_ONE_ARG" 1' "$I915_DIR/conftest.sh" &&
    [ "$(grep -c '^#ifdef IDB_DRM_CLIENT_DEV_SUSPEND_ONE_ARG$' "$driver")" -ge 2 ]
}

{
  apply_compat_patch strongtz-2026.08.08-unraid-6x-slab.patch
  # Upstream 2026.10.28 probes both calls and moves them to the display driver.
  # Only skip our old patch when the registered probe and its callers exist.
  if has_upstream_drm_client_compat; then
    log "Using upstream DRM client-event compatibility; skipping legacy DRM patch"
  else
    apply_compat_patch strongtz-master-drm-client-event-conftest.patch
  fi
} 2>&1 | tee -a "$OUT_DIR/build-${DRIVER}.log"

# Keep the shared i915 sources: xe compiles their display code into xe.ko.
log "Dropping the ${OTHER_DRIVER} module target (${DRIVER}-only package)"
sed -i "\|^obj-m += drivers/gpu/drm/${OTHER_DRIVER}/$|d" "$I915_DIR/Makefile"
! grep -q "obj-m += drivers/gpu/drm/${OTHER_DRIVER}/" "$I915_DIR/Makefile" \
  || die "Failed to drop ${OTHER_DRIVER} from the build"

# Upstream Makefile only bumps DKMS_MODULE_VERSION on tagged releases, while we
# track master snapshots. Stamp the snapshot date so modinfo and /sys/module
# reflect the actual driver version built into the package.
MODULE_VERSION="${PKG_VERSION}-sriov"
log "Setting DKMS_MODULE_VERSION to ${MODULE_VERSION}"
sed -i -E "s|^DKMS_MODULE_VERSION[[:space:]]*:=.*$|DKMS_MODULE_VERSION := \"${MODULE_VERSION}\"|" "$I915_DIR/Makefile"
grep -Fq "DKMS_MODULE_VERSION := \"${MODULE_VERSION}\"" "$I915_DIR/Makefile" \
  || die "Failed to set DKMS_MODULE_VERSION to ${MODULE_VERSION} in Makefile"

# ---------- 4. build modules ----------
log "Building modules against ${KERNEL_RELEASE} (CC=$CC, JOBS=$JOBS)"
need_cmd make
kmake -j"$JOBS" M="$I915_DIR" modules 2>&1 | tee -a "$OUT_DIR/build-${DRIVER}.log"

for m in \
  "$I915_DIR/drivers/gpu/drm/${DRIVER}/${DRIVER}.ko" \
  "$I915_DIR/compat/intel_sriov_compat.ko"; do
  [ -s "$m" ] || die "Missing built module: $m"
done

vermagic="$(modinfo -F vermagic "$I915_DIR/drivers/gpu/drm/${DRIVER}/${DRIVER}.ko" 2>/dev/null | head -1)"
log "$DRIVER vermagic: $vermagic"
[ "$(echo "$vermagic" | xargs)" = "$(echo "$KERNEL_RELEASE SMP preempt mod_unload" | xargs)" ] || die "Vermagic mismatch: got '$vermagic', expected '$KERNEL_RELEASE SMP preempt mod_unload'"

built_version="$(modinfo -F version "$I915_DIR/drivers/gpu/drm/${DRIVER}/${DRIVER}.ko" 2>/dev/null | head -1)"
log "$DRIVER version: $built_version"
[ "$(echo "$built_version" | xargs)" = "$MODULE_VERSION" ] || die "Module version mismatch: got '$built_version', expected '$MODULE_VERSION'"

# ---------- 5. package .txz ----------
# PKG_VERSION was resolved from the fetched source before compilation.
# YYYY.MM.DD keeps the source date readable and preserves leading zeroes.
STAGE="$BUILD_DIR/stage-${PKG_NAME}"
rm -rf "$STAGE"
mkdir -p "$STAGE/lib/modules/${KERNEL_RELEASE}/updates/compat"
mkdir -p "$STAGE/lib/modules/${KERNEL_RELEASE}/kernel/drivers/gpu/drm/${DRIVER}"

cp "$I915_DIR/compat/intel_sriov_compat.ko" \
   "$STAGE/lib/modules/${KERNEL_RELEASE}/updates/compat/"
cp "$I915_DIR/drivers/gpu/drm/${DRIVER}/${DRIVER}.ko" \
   "$STAGE/lib/modules/${KERNEL_RELEASE}/kernel/drivers/gpu/drm/${DRIVER}/"

# compress the in-tree module like the stock Unraid layout (i915.ko.xz)
need_cmd xz
xz -f -9 --check=crc32 "$STAGE/lib/modules/${KERNEL_RELEASE}/kernel/drivers/gpu/drm/${DRIVER}/${DRIVER}.ko"

# Slackware package metadata: doinst.sh runs after install so modprobe can find
# the freshly installed modules (depmod), matching giganode's makepkg behaviour.
need_cmd md5sum
mkdir -p "$STAGE/install"
cat > "$STAGE/install/doinst.sh" <<'EOF'
# refresh the selected Intel driver and its shared compatibility module
if [ -x /sbin/depmod ]; then
  /sbin/depmod -a >/dev/null 2>&1
fi
EOF
chmod 755 "$STAGE/install/doinst.sh"
cat > "$STAGE/install/slack-desc" <<EOF
       |-----handy-ruler------------------------------------------------------|
${DRIVER}-sriov: ${DRIVER}-sriov - Intel ${DRIVER} SR-IOV driver for Unraid
${DRIVER}-sriov:
${DRIVER}-sriov: Source: https://github.com/strongtz/i915-sriov-dkms
${DRIVER}-sriov:
${DRIVER}-sriov: Custom ${DRIVER} SR-IOV package for Unraid kernel ${KERNEL_RELEASE}
${DRIVER}-sriov: modules: ${DRIVER}.ko, intel_sriov_compat.ko
${DRIVER}-sriov:
${DRIVER}-sriov:
${DRIVER}-sriov:
${DRIVER}-sriov:
EOF

log "Packaging ${PKG_NAME}.txz"
tar -cJf "$OUT_DIR/${PKG_NAME}.txz" --owner=root --group=root -C "$STAGE" .
(cd "$OUT_DIR" && md5sum "${PKG_NAME}.txz" > "${PKG_NAME}.txz.md5")

# installed-modules manifest for verification
{
  echo "upstream commit: $SOURCE_COMMIT"
  echo "upstream date:   $SOURCE_DATE (UTC)"
  echo "package version: $PKG_VERSION"
  echo "package file:    ${PKG_NAME}.txz"
  echo "compiler:        $COMPILER_VERSION"
  echo "${DRIVER} module:     ${built_version}"
  echo "vermagic:        $vermagic"
  echo "max_vfs:         $I915_MAX_VFS"
  if [ -n "${SOURCE_FINGERPRINT:-}" ]; then echo "source fingerprint: $SOURCE_FINGERPRINT"; fi
  if [ -n "${RECIPE_FINGERPRINT:-}" ]; then echo "recipe fingerprint: $RECIPE_FINGERPRINT"; fi
  if [ -n "${BUILD_KEY:-}" ]; then echo "build key: $BUILD_KEY"; fi
} > "$OUT_DIR/${DRIVER}-installed-modules.txt"

log "DONE: $OUT_DIR/${PKG_NAME}.txz ($(du -h "$OUT_DIR/${PKG_NAME}.txz" | cut -f1))"
