#!/usr/bin/env bash
# Syncs the web app into tauri/src, builds Linux x64 and ARM64 binaries,
# debs and rpms in the VPS Docker container, and copies them next to astragalomancy.html.
set -euo pipefail

TAURI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$(cd "$TAURI_DIR/.." && pwd)"
VERSION="$(tr -d '\r\n[:space:]' < "$APP_DIR/VERSION")"
CONTAINER="dominos-tauri-build"
HOST_WORK="/root/dominos-tauri-build/work/astragalomancy"   # on the VPS, mounted as /work in the container
WORK="/work/astragalomancy"                                  # same folder inside the container
# Reuse scalpel's cargo target dir when present: dependencies are identical, so
# only the astragalomancy crate compiles (~minutes instead of a fresh Tauri build).
HOST_CACHE="/root/dominos-tauri-build/work/scalpel/tauri/src-tauri/target"

"$TAURI_DIR/scripts/sync-web.sh"

tar -czf - -C "$APP_DIR" --exclude='tauri/node_modules' --exclude='tauri/src-tauri/target' --exclude='tauri/src-tauri/gen' tauri \
  | ssh radius "rm -rf $HOST_WORK && mkdir -p $HOST_WORK && tar -xzf - -C $HOST_WORK"

ssh radius "cat > $HOST_WORK/build-x64.sh <<'EOF'
#!/bin/bash
export PATH=/root/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
rm -f $WORK/x64-build.exit
cd $WORK/tauri
npm install --no-audit --no-fund > $WORK/npm.log 2>&1 || { echo 1 > $WORK/x64-build.exit; exit 1; }
if [ -d $WORK/../scalpel/tauri/src-tauri/target ]; then export CARGO_TARGET_DIR=$WORK/../scalpel/tauri/src-tauri/target; fi
CARGO_BUILD_JOBS=2 npx tauri build --bundles deb,rpm > $WORK/x64-build.log 2>&1
rc=\$?
echo \$rc > $WORK/x64-build.exit
exit \$rc
EOF
cat > $HOST_WORK/build-arm64.sh <<'EOF'
#!/bin/bash
export PATH=/root/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
rm -f $WORK/arm64-build.exit
cd $WORK/tauri
export CC_aarch64_unknown_linux_gnu=/usr/local/bin/aarch64-sysroot-gcc
export CXX_aarch64_unknown_linux_gnu=/usr/local/bin/aarch64-sysroot-g++
export AR_aarch64_unknown_linux_gnu=/usr/bin/aarch64-linux-gnu-ar
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER=/usr/local/bin/aarch64-sysroot-gcc
export PKG_CONFIG_ALLOW_CROSS=1
export PKG_CONFIG_SYSROOT_DIR=/opt/arm64-sysroot
export PKG_CONFIG_LIBDIR=/opt/arm64-sysroot/usr/lib/aarch64-linux-gnu/pkgconfig:/opt/arm64-sysroot/usr/share/pkgconfig:/usr/share/pkgconfig
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS='-C link-arg=-Wl,-rpath-link,/opt/arm64-sysroot/usr/lib/aarch64-linux-gnu -C link-arg=-Wl,-rpath-link,/opt/arm64-sysroot/lib/aarch64-linux-gnu'
if [ -d $WORK/../scalpel/tauri/src-tauri/target ]; then export CARGO_TARGET_DIR=$WORK/../scalpel/tauri/src-tauri/target; fi
export CARGO_BUILD_JOBS=2
npx tauri build --target aarch64-unknown-linux-gnu --bundles deb,rpm > $WORK/arm64-build.log 2>&1
rc=\$?
echo \$rc > $WORK/arm64-build.exit
exit \$rc
EOF
chmod +x $HOST_WORK/build-x64.sh $HOST_WORK/build-arm64.sh"

wait_for_build() {
  local arch="$1"
  while ! ssh radius "test -f $HOST_WORK/$arch-build.exit"; do sleep 10; done
  local rc
  rc="$(ssh radius "cat $HOST_WORK/$arch-build.exit" | tr -d '\r\n')"
  if [[ "$rc" != "0" ]]; then
    echo "Linux $arch build failed (exit $rc):" >&2
    ssh radius "tail -40 $HOST_WORK/$arch-build.log $HOST_WORK/npm.log 2>/dev/null" >&2
    exit 1
  fi
}

echo "Building Linux x64 in container..."
ssh radius "docker exec -d $CONTAINER bash $WORK/build-x64.sh"
wait_for_build x64
echo "Building Linux ARM64 in container..."
ssh radius "docker exec -d $CONTAINER bash $WORK/build-arm64.sh"
wait_for_build arm64

TARGET="$HOST_WORK/tauri/src-tauri/target"
if ssh radius "test -d $HOST_CACHE"; then TARGET="$HOST_CACHE"; fi
TAR="$HOST_WORK/astragalomancy-linux-$VERSION.tar.gz"
# Exact artifact names, no globs: the shared cache also holds every other app's bundles.
ssh radius "cd $TARGET && tar -czf $TAR \
  release/astragalomancy \
  release/bundle/deb/Astragalomancy_${VERSION}_amd64.deb \
  release/bundle/rpm/Astragalomancy-${VERSION}-1.x86_64.rpm \
  aarch64-unknown-linux-gnu/release/astragalomancy \
  aarch64-unknown-linux-gnu/release/bundle/deb/Astragalomancy_${VERSION}_arm64.deb \
  aarch64-unknown-linux-gnu/release/bundle/rpm/Astragalomancy-${VERSION}-1.aarch64.rpm"
scp -q "radius:$TAR" "$APP_DIR/.astragalomancy-linux-$VERSION.tar.gz"
ssh radius "rm -f $TAR"

STAGE="$(mktemp -d)"
tar -xzf "$APP_DIR/.astragalomancy-linux-$VERSION.tar.gz" -C "$STAGE"
rm -f "$APP_DIR/.astragalomancy-linux-$VERSION.tar.gz"

# Copy via Node with literal paths: Git Bash `cp` redirects an extensionless destination
# to `*.exe` when that file exists, and PowerShell Copy-Item -Destination also writes the
# same-named `.exe` (it would overwrite astragalomancy.exe / astragalomancy-arm64.exe).
copy_to_app() {
  node -e "require('fs').copyFileSync(process.argv[1], process.argv[2])" "$1" "$2"
}

copy_to_app "$STAGE/release/astragalomancy" "$APP_DIR/astragalomancy"
copy_to_app "$STAGE/release/bundle/deb/Astragalomancy_${VERSION}_amd64.deb" "$APP_DIR/astragalomancy.deb"
copy_to_app "$STAGE/release/bundle/rpm/Astragalomancy-${VERSION}-1.x86_64.rpm" "$APP_DIR/astragalomancy.rpm"
copy_to_app "$STAGE/aarch64-unknown-linux-gnu/release/astragalomancy" "$APP_DIR/astragalomancy-arm64"
copy_to_app "$STAGE/aarch64-unknown-linux-gnu/release/bundle/deb/Astragalomancy_${VERSION}_arm64.deb" "$APP_DIR/astragalomancy-arm64.deb"
copy_to_app "$STAGE/aarch64-unknown-linux-gnu/release/bundle/rpm/Astragalomancy-${VERSION}-1.aarch64.rpm" "$APP_DIR/astragalomancy-arm64.rpm"
rm -rf "$STAGE"

chmod +x "$APP_DIR/astragalomancy" "$APP_DIR/astragalomancy-arm64"
echo "Linux builds $VERSION placed in $APP_DIR: astragalomancy, astragalomancy.deb, astragalomancy.rpm, astragalomancy-arm64, astragalomancy-arm64.deb, astragalomancy-arm64.rpm"
