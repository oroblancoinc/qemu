#!/usr/bin/env bash
# Build the Oro/Espressif QEMU (esp32c3 machine) for WebAssembly with Emscripten.
#
#   scripts/oro-wasm/build-wasm.sh [deps|configure|build|all]
#   scripts/oro-wasm/build-wasm.sh env CMD...     run CMD in the build environment
#
# QEMU 11 only supports 64-bit hosts, so this is a wasm64 build.
#
# Output: $BUILD/qemu-system-riscv32.{js,wasm,worker.mjs}. Boot it under Node
# with scripts/oro-wasm/run-node.mjs. Link options (memory size, -O level,
# exported runtime methods) are in configs/meson/emscripten.txt; add
# '--profiling-funcs' there to get function names in wasm stack traces.
#
# Environment (all optional):
#   EMSDK_WASM64  emsdk checkout             (default ~/emsdk-wasm64; $EMSDK is
#               ignored so a checkout pinned for another tree is left alone)
#   EMSDK_VER   emscripten version           (default 5.0.2, as upstream QEMU pins)
#   DEPS        scratch dir for dependencies (default ~/src/qemu-wasm64-deps)
#   WASM_ADDR   32 (default): wasm64 code lowered to a 32-bit memory at link
#               time (-sMEMORY64=2), runs wherever wasm32 does.
#               64: a real 64-bit memory (-sMEMORY64=1).
#   WASM_TCG    jit (default): the wasm TCG backend, which compiles hot guest
#               blocks to WebAssembly modules at run time.
#               tci: the TCG bytecode interpreter.
#   BUILD       QEMU build dir               (default <qemu>/build-wasm)
#   JOBS        compile jobs                 (default 4; the link is one job)
#   QEMU_CONFIGURE_EXTRA  extra arguments for QEMU's configure
#
# Host packages: autoconf automake libtool pkg-config ninja-build curl xz-utils
#                python3-venv libglib2.0-dev gettext texinfo
set -euo pipefail

QEMU_SRC="$(cd "$(dirname "$0")/../.." && pwd)"
# Not $EMSDK: that may name a checkout pinned to another version, and
# installing ours there would replace it.
EMSDK="${EMSDK_WASM64:-$HOME/emsdk-wasm64}"
EMSDK_VER="${EMSDK_VER:-5.0.2}"
DEPS="${DEPS:-$HOME/src/qemu-wasm64-deps}"
WASM_ADDR="${WASM_ADDR:-32}"
WASM_TCG="${WASM_TCG:-jit}"
BUILD="${BUILD:-$QEMU_SRC/build-wasm}"
JOBS="${JOBS:-4}"
TARGET="$DEPS/prefix"
SRC="$DEPS/src"

ZLIB_VERSION=1.3.1
GLIB_MINOR_VERSION=2.84
GLIB_VERSION=${GLIB_MINOR_VERSION}.0
PIXMAN_VERSION=0.44.2
FFI_VERSION=v3.5.2
MESON_VERSION=1.5.0
GPGERR_VERSION=1.51
GCRYPT_VERSION=1.10.3

setup_env() {
    if [ ! -d "$EMSDK" ]; then
        git clone https://github.com/emscripten-core/emsdk "$EMSDK"
    fi
    if [ ! -e "$EMSDK/upstream/emscripten/emcc" ] ||
       ! grep -q "\"$EMSDK_VER\"" "$EMSDK/upstream/emscripten/emscripten-version.txt"; then
        "$EMSDK/emsdk" install "$EMSDK_VER"
        "$EMSDK/emsdk" activate "$EMSDK_VER"
    fi
    # shellcheck disable=SC1091
    EMSDK_QUIET=1 source "$EMSDK/emsdk_env.sh"

    mkdir -p "$TARGET/lib/pkgconfig" "$TARGET/include" "$TARGET/bin" "$SRC"
    if [ ! -x "$DEPS/venv/bin/meson" ]; then
        /usr/bin/python3 -m venv "$DEPS/venv"
        "$DEPS/venv/bin/pip" -q install "meson==$MESON_VERSION" tomli
    fi
    export PATH="$DEPS/venv/bin:$TARGET/bin:$PATH"
    export CPATH="$TARGET/include"
    export PKG_CONFIG_PATH="$TARGET/lib/pkgconfig"
    export PKG_CONFIG_LIBDIR="$TARGET/lib/pkgconfig"
    export EM_PKG_CONFIG_PATH="$PKG_CONFIG_PATH"
    export CFLAGS="-O3 -pthread -DWASM_BIGINT -sMEMORY64=1"
    export CXXFLAGS="$CFLAGS"
    export LDFLAGS="-sWASM_BIGINT -sASYNCIFY=1 -sMEMORY64=1 -L$TARGET/lib"
}

meson_list() { printf "'%s', " "$@" | sed 's/, $//'; }

write_cross() { # $1 = file, $2 = extra cflags
    cat > "$1" <<EOT
[host_machine]
system = 'emscripten'
cpu_family = 'wasm64'
cpu = 'wasm64'
endian = 'little'

[binaries]
c = 'emcc'
cpp = 'em++'
ar = 'emar'
ranlib = 'emranlib'
pkgconfig = ['pkg-config', '--static']

[built-in options]
c_args = [$(meson_list $CFLAGS $2)]
cpp_args = [$(meson_list $CFLAGS $2)]
objc_args = [$(meson_list $CFLAGS $2)]
c_link_args = [$(meson_list $LDFLAGS)]
cpp_link_args = [$(meson_list $LDFLAGS)]
EOT
}

fetch_tar() { # url dir
    [ -d "$2" ] && return 0
    mkdir -p "$2.tmp"
    curl -Lfs "$1" | tar -x ${3:--J} -C "$2.tmp" --strip-components=1
    mv "$2.tmp" "$2"
}

build_zlib() {
    [ -e "$TARGET/lib/libz.a" ] && return 0
    fetch_tar "https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.xz" "$SRC/zlib"
    (cd "$SRC/zlib" && emconfigure ./configure --prefix="$TARGET" --static &&
        emmake make install -j"$JOBS")
}

build_libffi() {
    [ -e "$TARGET/lib/libffi.a" ] && return 0
    [ -d "$SRC/libffi" ] || git clone -q --branch "$FFI_VERSION" --depth 1 https://github.com/libffi/libffi "$SRC/libffi"
    (cd "$SRC/libffi" && autoreconf -fiv >/dev/null &&
        emconfigure ./configure --host=wasm64-unknown-linux \
            --prefix="$TARGET" --enable-static \
            --disable-shared --disable-dependency-tracking \
            --disable-builddir --disable-multi-os-directory \
            --disable-raw-api --disable-docs &&
        emmake make install SUBDIRS='include' -j"$JOBS")
}

build_pixman() {
    [ -e "$TARGET/lib/libpixman-1.a" ] && return 0
    fetch_tar "https://www.cairographics.org/releases/pixman-$PIXMAN_VERSION.tar.gz" "$SRC/pixman" -z
    write_cross "$DEPS/cross-pixman.meson" ""
    (cd "$SRC/pixman" && rm -rf _build &&
        meson setup _build --prefix="$TARGET" --cross-file="$DEPS/cross-pixman.meson" \
            --default-library=static --libdir=lib \
            --buildtype=release -Dtests=disabled -Ddemos=disabled &&
        meson install -C _build)
}

build_glib() {
    [ -e "$TARGET/lib/libglib-2.0.a" ] && return 0
    # glib wants libresolv; emscripten has none.
    mkdir -p "$SRC/stub"
    cat > "$SRC/stub/res_query.c" <<'EOT'
#include <netdb.h>
int res_query(const char *name, int class,
              int type, unsigned char *dest, int len)
{
    h_errno = HOST_NOT_FOUND;
    return -1;
}
EOT
    (cd "$SRC/stub" && emcc $CFLAGS -c res_query.c -fPIC -o libresolv.o &&
        emar rcs libresolv.a libresolv.o && cp libresolv.a "$TARGET/lib/")
    fetch_tar "https://download.gnome.org/sources/glib/$GLIB_MINOR_VERSION/glib-$GLIB_VERSION.tar.xz" "$SRC/glib"
    write_cross "$DEPS/cross-glib.meson" "-Wno-incompatible-function-pointer-types"
    (cd "$SRC/glib" && rm -rf _build &&
        meson setup _build --prefix="$TARGET" --cross-file="$DEPS/cross-glib.meson" \
            --default-library=static --libdir=lib \
            --buildtype=release --force-fallback-for=pcre2 \
            -Dselinux=disabled -Dxattr=false -Dlibmount=disabled -Dnls=disabled \
            -Dtests=false -Dglib_debug=disabled -Dglib_assert=false -Dglib_checks=false &&
        # emscripten doesn't provide these in the final link, which meson
        # setup does not notice.
        sed -i -E "/#define HAVE_POSIX_SPAWN 1/d" ./_build/config.h &&
        sed -i -E "/#define HAVE_PTHREAD_GETNAME_NP 1/d" ./_build/config.h &&
        # emscripten >= 3.1.5x declares statx() but does not implement it.
        sed -i -E "/#define HAVE_STATX 1/d" ./_build/config.h &&
        meson install -C _build)
}

build_gpg_error() {
    [ -e "$TARGET/lib/libgpg-error.a" ] && return 0
    fetch_tar "https://gnupg.org/ftp/gcrypt/libgpg-error/libgpg-error-$GPGERR_VERSION.tar.bz2" "$SRC/libgpg-error" -j
    # Must be a real cross build (--build given), otherwise the Makefile tries
    # to execute emcc output on the build host. libgpg-error has no lock
    # object description for emscripten, so generate it by running its
    # generator under node.
    (cd "$SRC/libgpg-error" &&
        emconfigure ./configure --build="$(./build-aux/config.guess)" \
            --host=wasm32-unknown-emscripten CC_FOR_BUILD=gcc \
            --prefix="$TARGET" --enable-static --disable-shared \
            --disable-nls --disable-doc --disable-tests --disable-languages \
            --enable-install-gpg-error-config &&
        (cd src && emcc $CFLAGS -DHAVE_CONFIG_H -I. -I.. gen-posix-lock-obj.c \
            -o gen-lock.js && "${EMSDK_NODE:-node}" gen-lock.js > syscfg/lock-obj-pub.emscripten.h) &&
        emmake make -j"$JOBS" && emmake make install)
}

build_gcrypt() {
    [ -e "$TARGET/lib/libgcrypt.a" ] && return 0
    fetch_tar "https://gnupg.org/ftp/gcrypt/libgcrypt/libgcrypt-$GCRYPT_VERSION.tar.bz2" "$SRC/libgcrypt" -j
    (cd "$SRC/libgcrypt" &&
        # libgcrypt 1.10's config.sub predates emscripten.
        cp "$SRC/libgpg-error/build-aux/config.sub" build-aux/config.sub &&
        # emscripten declares getrandom() but does not implement it; fall
        # back to getentropy().
        sed -i 's/^#ifdef GRND_RANDOM$/#if defined(GRND_RANDOM) \&\& !defined(__EMSCRIPTEN__)/' \
            random/rndgetentropy.c &&
        emconfigure ./configure --build="$(./build-aux/config.guess)" \
            --host=wasm32-unknown-emscripten CC_FOR_BUILD=gcc \
            --prefix="$TARGET" --enable-static --disable-shared \
            --disable-asm --disable-doc --disable-jent-support \
            --with-libgpg-error-prefix="$TARGET" &&
        emmake make -C cipher -j"$JOBS" && emmake make -C random -j"$JOBS" &&
        emmake make -C mpi -j"$JOBS" && emmake make -C compat -j"$JOBS" &&
        emmake make -C src -j"$JOBS" libgcrypt.la &&
        emmake make -C src install-libLTLIBRARIES install-nodist_includeHEADERS \
            install-pkgconfigDATA install-binSCRIPTS)
}

do_deps() {
    build_zlib
    build_libffi
    build_pixman
    build_glib
    build_gpg_error
    build_gcrypt
}

do_configure() {
    mkdir -p "$BUILD"
    local addr=--disable-wasm64-32bit-address-limit tcg=
    [ "$WASM_ADDR" = 32 ] && addr=--enable-wasm64-32bit-address-limit
    [ "$WASM_TCG" = tci ] && tcg=--enable-tcg-interpreter
    (cd "$BUILD" && emconfigure "$QEMU_SRC/configure" \
        --static --cpu=wasm64 $addr $tcg --disable-tools --disable-docs --disable-slirp --disable-werror \
        --target-list=riscv32-softmmu \
        --enable-gcrypt --disable-pie --disable-sdl --disable-vnc \
        --disable-guest-agent --disable-capstone --disable-plugins \
        --disable-debug-info --disable-dbus-display \
        ${QEMU_CONFIGURE_EXTRA:-})
}

do_build() {
    # Only one link step exists (qemu-system-riscv32.js), so -j only affects
    # compilation. If the link runs out of memory, rerun with JOBS=1.
    ninja -C "$BUILD" -j"$JOBS" ${NINJA_EXTRA:-} qemu-system-riscv32.js
}

setup_env
case "${1:-all}" in
    deps)      do_deps ;;
    configure) do_configure ;;
    build)     do_build ;;
    all)       do_deps; do_configure; do_build ;;
    env)       shift; "$@" ;;
    *) echo "usage: $0 [deps|configure|build|all|env CMD...]" >&2; exit 1 ;;
esac
