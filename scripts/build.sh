#!/bin/bash
# Build Apptainer and its tools into $PREFIX. Run inside the build image (docker/build.Dockerfile).
# The prefix is compiled into Apptainer, so the tree stays at $PREFIX until scripts/pack.sh copies it.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# --- sources
fetch "apptainer-$APPTAINER_VERSION.tar.gz" \
  "https://github.com/apptainer/apptainer/releases/download/v$APPTAINER_VERSION/apptainer-$APPTAINER_VERSION.tar.gz" "$APPTAINER_SHA256"
fetch "fuse-$LIBFUSE_VERSION.tar.gz" \
  "https://github.com/libfuse/libfuse/releases/download/fuse-$LIBFUSE_VERSION/fuse-$LIBFUSE_VERSION.tar.gz" "$LIBFUSE_SHA256"
fetch "fakeroot_$FAKEROOT_VERSION.orig.tar.gz" \
  "http://deb.debian.org/debian/pool/main/f/fakeroot/fakeroot_$FAKEROOT_VERSION.orig.tar.gz" "$FAKEROOT_SHA256"
go_sha_var=GO_SHA256_linux_$GOARCH
fetch "go$GO_VERSION.linux-$GOARCH.tar.gz" "https://go.dev/dl/go$GO_VERSION.linux-$GOARCH.tar.gz" "${!go_sha_var}"
for lib in $LIBS; do
  url=$(lib_url "$lib" "$(lib_version "$lib")")
  fetch "${url##*/}" "$url" "$(lib_sha256 "$lib")"
  rm -rf "${SRC:?}/$lib-$(lib_version "$lib")"; tar -xf "$DL/${url##*/}" -C "$SRC"
done

for t in "apptainer-$APPTAINER_VERSION" "fuse-$LIBFUSE_VERSION" "fakeroot-$FAKEROOT_VERSION"; do rm -rf "${SRC:?}/$t"; done
tar -xzf "$DL/apptainer-$APPTAINER_VERSION.tar.gz" -C "$SRC"
tar -xzf "$DL/fuse-$LIBFUSE_VERSION.tar.gz" -C "$SRC"
tar -xzf "$DL/fakeroot_$FAKEROOT_VERSION.orig.tar.gz" -C "$SRC"
[ -x "$WORK/go/bin/go" ] || tar -xzf "$DL/go$GO_VERSION.linux-$GOARCH.tar.gz" -C "$WORK"
# GOROOT and GOTOOLCHAIN are set so a Go the environment already points at cannot be mixed with this one.
export GOROOT="$WORK/go" GOTOOLCHAIN=local PATH="$WORK/go/bin:$PATH"
# The sources sit inside the checkout when the build runs in CI, and git refuses its owner there. No version stamp is wanted.
export GOFLAGS="${GOFLAGS:-} -buildvcs=false"

want_go=$(sed -n 's/^go //p' "$SRC/apptainer-$APPTAINER_VERSION/go.mod" | head -1)
echo "Apptainer $APPTAINER_VERSION wants Go $want_go; building with $(go version)"

# The helper versions come from the spec of this Apptainer version.
E2FSPROGS_VERSION=$(spec_version e2fsprogs)
[ -n "$E2FSPROGS_VERSION" ] || { echo "no e2fsprogs version in the Apptainer spec" >&2; exit 1; }
echo "helpers pinned by Apptainer: squashfuse $(spec_version squashfuse), e2fsprogs $E2FSPROGS_VERSION," \
     "fuse-overlayfs $(spec_version fuse_overlayfs), squashfs-tools $(spec_version squashfs_tools)"

rm -rf "$PREFIX"; mkdir -p "$PREFIX"
# Run-time library paths are set on the finished binaries by pack.sh, not here: make would expand $ORIGIN.
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib" LD_LIBRARY_PATH="$PREFIX/lib"

# --- the libraries the tools link. The build image has no development package of any of them, so nothing links a system copy.
lib_cfg=(--prefix="$PREFIX" --libdir="$PREFIX/lib" --disable-static)
( cd "$SRC/zlib-$ZLIB_VERSION" && ./configure --prefix="$PREFIX" --libdir="$PREFIX/lib" && make -j"$JOBS" && make install )
( cd "$SRC/xz-$XZ_VERSION"
  ./configure "${lib_cfg[@]}" --disable-nls --disable-doc --disable-scripts \
    --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo --disable-lzma-links
  make -j"$JOBS" && make install )
( cd "$SRC/lz4-$LZ4_VERSION" && make -C lib -j"$JOBS" BUILD_STATIC=no && make -C lib install BUILD_STATIC=no PREFIX="$PREFIX" LIBDIR="$PREFIX/lib" )
( cd "$SRC/zstd-$ZSTD_VERSION" && make -C lib -j"$JOBS" lib-mt && make -C lib install-pc install-shared install-includes PREFIX="$PREFIX" LIBDIR="$PREFIX/lib" )
( cd "$SRC/lzo-$LZO_VERSION" && ./configure "${lib_cfg[@]}" --enable-shared && make -j"$JOBS" && make install )
( cd "$SRC/libseccomp-$LIBSECCOMP_VERSION" && ./configure "${lib_cfg[@]}" && make -j"$JOBS" && make install )
rm -f "$PREFIX/bin/scmp_sys_resolver"

# --- libfuse 3 (library only; fusermount3 is built too and stays non-setuid)
( cd "$SRC/fuse-$LIBFUSE_VERSION"
  meson setup build --prefix="$PREFIX" --libdir=lib -Dexamples=false -Dtests=false -Duseroot=false -Dudevrulesdir="$PREFIX/etc/udev"
  ninja -C build install )

# --- Apptainer (non-setuid, tool directory under $PREFIX/lib/apptainer)
( cd "$SRC/apptainer-$APPTAINER_VERSION"
  # --without-suid is explicit because mconfig otherwise tests user namespaces on the build host,
  # and a container on a CI runner does not have them.
  ./mconfig -p "$PREFIX" --libexecdir="$PREFIX/lib" --without-network --without-suid
  # mconfig leaves seccomp out when its test program does not link.
  grep -q 'GO_TAGS += seccomp' builddir/Makefile || { echo "Apptainer was configured without seccomp" >&2; exit 1; }
  make -C builddir -j"$JOBS"
  make -C builddir install

  # squashfs-tools, squashfuse and fuse-overlayfs as Apptainer builds them. e2fsprogs and the
  # tools only Apptainer's optional features use are skipped; e2fsprogs is built below.
  mkdir -p "$DL/deps"
  ./scripts/download-dependencies "$DL/deps"
  rm -f "$DL"/deps/e2fsprogs[_-]* "$DL"/deps/gocryptfs[_-]* "$DL"/deps/PRoot[_-]* "$DL"/deps/archivemount[_-]*
  ./scripts/compile-dependencies "$DL/deps"
  ./scripts/install-dependencies "$PREFIX/lib" )

# --- e2fsprogs: fuse2fs and the tools condatainer calls
sums=$(curl -fsSL "https://www.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v$E2FSPROGS_VERSION/sha256sums.asc")
E2FS_SHA=$(echo "$sums" | sed -n "s/^\([0-9a-f]\{64\}\)  e2fsprogs-$E2FSPROGS_VERSION.tar.xz\$/\1/p")
fetch "e2fsprogs-$E2FSPROGS_VERSION.tar.xz" \
  "https://www.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v$E2FSPROGS_VERSION/e2fsprogs-$E2FSPROGS_VERSION.tar.xz" "$E2FS_SHA"
rm -rf "$SRC/e2fsprogs-$E2FSPROGS_VERSION"; tar -xJf "$DL/e2fsprogs-$E2FSPROGS_VERSION.tar.xz" -C "$SRC"
( cd "$SRC/e2fsprogs-$E2FSPROGS_VERSION"
  ./configure --enable-fuse2fs --enable-libuuid --enable-libblkid --disable-nls --disable-fsck --disable-uuidd --without-libarchive
  make -j"$JOBS"
  install -m 0755 misc/fuse2fs misc/mke2fs misc/tune2fs e2fsck/e2fsck debugfs/debugfs resize/resize2fs "$PREFIX/bin/" )
rm -f "$PREFIX/lib/apptainer/bin/fuse2fs"
ln -s ../../../bin/fuse2fs "$PREFIX/lib/apptainer/bin/fuse2fs"

# --- fakeroot, in the names Apptainer looks for
( cd "$SRC/fakeroot-$FAKEROOT_VERSION"
  # A recent libcap's sys/capability.h no longer pulls in the kernel's capability types, which fakeroot uses.
  CFLAGS="-O2 -include linux/capability.h" ./configure --prefix="$PREFIX/lib/apptainer" --with-ipc=sysv --program-suffix=-sysv --disable-static
  make -j"$JOBS"
  make install
  # The launcher finds its files from its own location, and the library has the name Apptainer asks for.
  sed -i -e 's|^FAKEROOT_PREFIX=/.*|FAKEROOT_BINDIR=$(cd "$(dirname "$(readlink -f "$0")")" \&\& pwd)|' \
         -e 's|^FAKEROOT_BINDIR=/.*|FAKEROOT_PREFIX=${FAKEROOT_BINDIR%/*}|' \
         -e "s|^PATHS=$PREFIX/lib/apptainer/lib:|PATHS=\${FAKEROOT_PREFIX}/lib:|" \
         "$PREFIX/lib/apptainer/bin/fakeroot-sysv"
  # Apptainer runs the launcher inside the container, where getopt may be missing or built for a newer libc, so it parses its options in plain sh.
  python3 "$ROOT/scripts/patch-fakeroot.py" "$PREFIX/lib/apptainer/bin/fakeroot-sysv" "$ROOT/scripts/fakeroot-args.sh"
  ( cd "$PREFIX/lib/apptainer/lib" && ln -sf "$(ls libfakeroot-*.so | head -1)" libfakeroot-sysv.so )
  rm -rf "$PREFIX/lib/apptainer/share" "$PREFIX"/lib/apptainer/lib/*.la )

# --- stdbuf, which Apptainer runs fuse2fs through. Apptainer searches its internal bin before PATH.
# Its library is preloaded into fuse2fs, so it is built for the bundle's glibc. stdbuf finds it beside itself.
( cd "$SRC/coreutils-$COREUTILS_VERSION"
  # configure refuses to run as root, which the build container is.
  FORCE_UNSAFE_CONFIGURE=1 ./configure --disable-nls
  make -j"$JOBS"
  install -m 0755 src/stdbuf src/libstdbuf.so "$PREFIX/lib/apptainer/bin/" )

# --- tools condatainer resolves itself
ln -sf ../lib/apptainer/bin/mksquashfs "$PREFIX/bin/mksquashfs"
ln -sf ../lib/apptainer/bin/unsquashfs "$PREFIX/bin/unsquashfs"
mkdir -p "$PREFIX/var/apptainer/mnt/session"; chmod 0755 "$PREFIX/var/apptainer/mnt/session"

echo "built into $PREFIX"
