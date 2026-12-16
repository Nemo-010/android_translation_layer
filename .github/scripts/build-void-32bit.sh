#!/bin/sh
# Build android-translation-layer for 32-bit x86 inside a Void Linux i686
# container (ghcr.io/void-linux/void-glibc-full, --platform linux/386).
#
# The i686 userland runs natively on an x86_64 kernel, but uname still reports
# the host machine, so art_standalone must be told ARCH=x86 explicitly.
set -eu

BUILD_DIR="${BUILD_DIR:-/build}"
DIST_DIR="${DIST_DIR:-/out}"
ATL_GITLAB="${ATL_GITLAB:-https://gitlab.com/android_translation_layer}"
WOLFSSL_VERSION="${WOLFSSL_VERSION:-5.9.2-stable}"
NPROC="${NPROC:-$(nproc)}"

export JAVA8_HOME=/usr/lib/jvm/openjdk8
export JAVA17_HOME=/usr/lib/jvm/openjdk17
# the default heap is too small for dx; a 32-bit JVM cannot reserve 2G
export JAVA_TOOL_OPTIONS=-Xmx1024M

case "$(xbps-uhelper arch)" in
	i686) ;;
	*) echo "not an i686 Void rootfs: $(xbps-uhelper arch)" >&2; exit 1 ;;
esac

retry() {
	n=0
	until "$@"; do
		n=$((n + 1))
		[ "$n" -lt 5 ] || return 1
		sleep 5
	done
}

echo "==> Installing build dependencies"
# xbps sometimes hits a transient DNS failure on fresh runners
retry xbps-install -Sy
retry xbps-install -y \
	gcc libstdc++-devel make pkg-config pkgconf meson ninja python3 \
	git curl tar xz zip unzip bash file patch bzip2 \
	autoconf automake libtool ca-certificates \
	openjdk8 openjdk17 apache-maven \
	elfutils-devel libbsd-devel libunwind-devel libglvnd-devel \
	expat-devel icu-devel libcap-devel libpng-devel libselinux-devel \
	liblz4-devel openssl-devel valgrind-devel zlib-devel liblzma-devel \
	libsndfile-devel SDL2-devel \
	alsa-lib-devel glib-devel gtk4-devel libgudev-devel libportal-devel \
	libportal-gtk4-devel openxr-devel vulkan-loader-devel Vulkan-Headers \
	libwebkitgtk60-devel libsecret-devel speech-dispatcher-devel \
	ffmpeg6-devel libdrm-devel wayland-devel wayland-protocols \
	fontconfig-devel sqlite-devel gtk4-layer-shell-devel graphene-devel \
	gettext-devel

# Other distros ship these pkg-config files with their JDK / base libc;
# Void has neither, so provide minimal ones for meson's dependency() lookups.
mkdir -p /usr/lib/pkgconfig
cat > /usr/lib/pkgconfig/jni.pc <<EOF
prefix=$JAVA17_HOME
includedir=\${prefix}/include

Name: jni
Description: Java Native Interface headers
Version: 17
Cflags: -I\${includedir} -I\${includedir}/linux
EOF
cat > /usr/lib/pkgconfig/dl.pc <<'EOF'
Name: dl
Description: Dynamic loader library
Version: 1
Libs: -ldl
EOF

mkdir -p "$BUILD_DIR" "$DIST_DIR"
touch /tmp/.build-start

build_wolfssl() (
	cd "$BUILD_DIR"
	if [ ! -d "wolfssl-$WOLFSSL_VERSION" ]; then
		curl -fL -o wolfssl.tar.gz \
			"https://github.com/wolfSSL/wolfssl/archive/refs/tags/v$WOLFSSL_VERSION.tar.gz"
		tar -xzf wolfssl.tar.gz
	fi
	cd "wolfssl-$WOLFSSL_VERSION"
	./autogen.sh
	./configure \
		--prefix=/usr \
		--libdir=/usr/lib \
		--sysconfdir=/etc \
		--mandir=/usr/share/man \
		--localstatedir=/var \
		--enable-shared \
		--enable-static \
		--enable-reproducible-build \
		--disable-opensslall \
		--disable-opensslextra \
		--enable-aescbc-length-checks \
		--enable-curve25519 \
		--enable-ed25519 \
		--enable-ed25519-stream \
		--disable-oldtls \
		--enable-base64encode \
		--enable-tlsx \
		--enable-scrypt \
		--disable-examples \
		--enable-keygen \
		--enable-wolfssh \
		--enable-jni
	make -j"$NPROC"
	make install
)

clone_atl() (
	cd "$BUILD_DIR"
	[ -d "$1" ] || git clone --depth 1 "$ATL_GITLAB/$1.git"
)

build_bionic() (
	clone_atl bionic_translation
	cd "$BUILD_DIR/bionic_translation"
	rm -rf build
	meson setup build --prefix=/usr --libdir=lib --buildtype=release
	meson compile -C build
	meson install -C build
)

build_art() (
	clone_atl art_standalone
	cd "$BUILD_DIR/art_standalone"
	# liblog uses a C++-style declaration in an if condition and lacks
	# <stdbool.h>; GCC 15 accepts the former, Void's GCC 14 does not.
	if ! grep -q stdbool.h system/core/liblog/fake_log_device.c; then
		sed -i \
			-e '/#include <fcntl.h>/a #include <stdbool.h>' \
			-e 's/if (char \*liblog_color = getenv("LIBLOG_COLOR")) {/char *liblog_color = getenv("LIBLOG_COLOR");\n    if (liblog_color) {/' \
			system/core/liblog/fake_log_device.c
	fi
	export JAVA_HOME="$JAVA8_HOME"
	export PATH="$JAVA8_HOME/bin:$PATH"
	make ARCH=x86 ____PREFIX=/usr ____LIBDIR=lib -j"$NPROC"
	make ARCH=x86 ____PREFIX=/usr ____INSTALL_ETC=/etc ____LIBDIR=lib install
)

build_opensles() (
	clone_atl libopensles-standalone
	cd "$BUILD_DIR/libopensles-standalone"
	export JAVA_HOME="$JAVA17_HOME"
	export PATH="$JAVA17_HOME/bin:$PATH"
	rm -rf build
	meson setup build --prefix=/usr --libdir=lib --buildtype=release
	meson compile -C build
	meson install -C build
)

build_atl() (
	if [ -n "${ATL_SRC:-}" ] && [ -d "$ATL_SRC" ]; then
		rm -rf "$BUILD_DIR/android_translation_layer"
		cp -a "$ATL_SRC" "$BUILD_DIR/android_translation_layer"
	else
		clone_atl android_translation_layer
	fi
	cd "$BUILD_DIR/android_translation_layer"
	export JAVA_HOME="$JAVA17_HOME"
	export PATH="$JAVA17_HOME/bin:$PATH"
	rm -rf build
	# native_window.c keys a GHashTable by VkSurfaceKHR, a 64-bit type on
	# i686; GCC 14 rejects the implicit int-to-pointer conversion outright.
	meson setup build --prefix=/usr --libdir=lib --buildtype=release \
		-Ddownload_tool_deps=true -Dc_args=-Wno-error=int-conversion
	meson compile -C build
	meson install -C build
)

echo "==> Building wolfSSL $WOLFSSL_VERSION"
build_wolfssl
echo "==> Building bionic_translation"
build_bionic
echo "==> Building art_standalone"
build_art
echo "==> Building libopensles-standalone"
build_opensles
echo "==> Building android_translation_layer"
build_atl

echo "==> Checking the result"
file /usr/bin/android-translation-layer
file /usr/lib/art/libart.so
file /usr/lib/libc_bio.so || true
file -b /usr/bin/android-translation-layer | grep -q '^ELF 32-bit.*Intel'
if ldd /usr/bin/android-translation-layer | grep -q 'not found'; then
	ldd /usr/bin/android-translation-layer
	exit 1
fi
android-translation-layer --help 2>&1 |
	grep -q 'a translation layer for running android applications'

echo "==> Packing installed files"
find /usr \( -type f -o -type l \) -newer /tmp/.build-start \
	! -path '/usr/lib/pkgconfig/jni.pc' \
	! -path '/usr/lib/pkgconfig/dl.pc' \
	> "$DIST_DIR/installed-files.txt"
tar -C / -czf "$DIST_DIR/android-translation-layer-i686-void.tar.gz" \
	-T "$DIST_DIR/installed-files.txt"
echo "==> Artifact:"
ls -lh "$DIST_DIR/android-translation-layer-i686-void.tar.gz"
