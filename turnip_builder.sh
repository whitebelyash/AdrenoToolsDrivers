#!/bin/bash -e

# Define variables
green='\033[0;32m'
red='\033[0;31m'
yellow='\033[1;33m'
nocolor='\033[0m'

BUILD_VERSION="${BUILD_VERSION:-stable-30fps}"
deps="git meson ninja patchelf unzip curl pip flex bison zip glslang glslangValidator"
workdir="$(pwd)/turnip_workdir"
base_workdir="$(pwd)"
magiskdir="$workdir/turnip_module"
ndkver="android-ndk-r29"
ndk="$workdir/$ndkver/toolchains/llvm/prebuilt/linux-x86_64/bin"
sdkver="34"
mesasrc="https://github.com/whitebelyash/mesa-unified"
srcfolder="mesa"

clear

run_all(){
	echo "====== Begin building TU V$BUILD_VERSION! ======"
	echo "Current directory: $base_workdir"
	check_deps
	prepare_workdir
	build_lib_for_android turnip/gen8 turnip
	build_lib_for_android turnip/gen8 turnip-sync apply
}

check_deps(){
	echo "Checking system for required Dependencies ..."
	for deps_chk in $deps; do
		if command -v "$deps_chk" >/dev/null 2>&1 ; then
			echo -e "$green - $deps_chk found $nocolor"
		else
			echo -e "$red - $deps_chk not found, can't continue. $nocolor"
			deps_missing=1
		fi
	done

	if [ "$deps_missing" == "1" ]; then
		echo "Please install missing dependencies" && exit 1
	fi

	if command -v ccache >/dev/null 2>&1 ; then
		ccache_prefix="ccache "
		echo -e "$green - ccache found (enabled) $nocolor"
	else
		ccache_prefix=""
		echo -e "$yellow - ccache not found (compiling directly) $nocolor"
	fi

	echo "Installing python Mako dependency (if missing) ..." $'\n'
	pip install --break-system-packages mako 2>/dev/null || pip install mako &> /dev/null
}

prepare_workdir(){
	echo "Preparing work directory ..." $'\n'
	mkdir -p "$workdir" && cd "$workdir"

	if [ ! -d "$workdir/$ndkver" ]; then
		echo "Downloading android-ndk from google server ..." $'\n'
		curl -L "https://dl.google.com/android/repository/${ndkver}-linux.zip" --output "$ndkver-linux.zip"
		echo "Extracting android-ndk ..." $'\n'
		unzip -q "$ndkver-linux.zip"
	fi

	if [ ! -d "$workdir/$srcfolder" ]; then
		echo "Downloading mesa source ..." $'\n'
		git clone "$mesasrc" --depth=1 --no-single-branch "$srcfolder"
	fi
	cd "$workdir/$srcfolder"
}

apply_patch() {
	echo "Applying patch $1"
	if ! git apply --check "$1"; then
		echo -e "$red Failed to apply $1! $nocolor"
		exit 1
	fi
	git apply "$1"
}

# $1 - real branch, $2 - escaped branch name
build_lib_for_android(){
	echo "==== Building Mesa on $1 branch ($2) ===="
	cd "$workdir/$srcfolder"
	git checkout --force "origin/$1"
	git clean -fd

	if [[ "$3" == "apply" ]] && [ -d "$base_workdir/patches" ]; then
		echo "Applying patches ..."
		for patch in "$base_workdir/patches"/*; do
			[ -e "$patch" ] || continue
			apply_patch "$patch"
		done
	fi

	echo "Pushing TU_VERSION..."
	echo "#define TUGEN8_DRV_VERSION \"v$BUILD_VERSION\"" > ./src/freedreno/vulkan/tu_version.h

	mkdir -p "$workdir/bin"
	ln -sf "$ndk/clang" "$workdir/bin/cc"
	ln -sf "$ndk/clang++" "$workdir/bin/c++"
	export PATH="$workdir/bin:$ndk:$PATH"
	export CC="${ccache_prefix}clang"
	export CXX="${ccache_prefix}clang++"
	export AR=llvm-ar
	export RANLIB=llvm-ranlib
	export STRIP=llvm-strip
	export OBJDUMP=llvm-objdump
	export OBJCOPY=llvm-objcopy
	export LDFLAGS="-fuse-ld=lld"

	rm -rf build-android-aarch64 "/tmp/turnip-$2"
	mkdir -p "/tmp/turnip-$2/lib"

	echo "Generating build files ..." $'\n'
	cat <<EOF >"android-aarch64.txt"
[binaries]
ar = '$ndk/llvm-ar'
c = [$ndk/aarch64-linux-android$sdkver-clang']
cpp = [$ndk/aarch64-linux-android$sdkver-clang++', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '$ndk/ld.lld'
cpp_ld = '$ndk/ld.lld'
strip = '$ndk/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=$ndk/pkg-config', '/usr/bin/pkg-config']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

	if [ -n "$ccache_prefix" ]; then
		sed -i "s|c = \['$ndk/aarch64-linux-android$sdkver-clang'\]|c = ['ccache', '$ndk/aarch64-linux-android$sdkver-clang']|" "android-aarch64.txt"
		sed -i "s|cpp = \['$ndk/aarch64-linux-android$sdkver-clang++'|cpp = ['ccache', '$ndk/aarch64-linux-android$sdkver-clang++'|" "android-aarch64.txt"
	fi

	cat <<EOF >"native.txt"
[build_machine]
c = ['clang']
cpp = ['clang++']
ar = 'llvm-ar'
strip = 'llvm-strip'
c_ld = 'ld.lld'
cpp_ld = 'ld.lld'
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
EOF

	meson setup build-android-aarch64 \
		--cross-file "android-aarch64.txt" \
		--native-file "native.txt" \
		--prefix "/tmp/turnip-$2" \
		-Dbuildtype=release \
		-Dstrip=true \
		-Dplatforms=android \
		-Dvideo-codecs= \
		-Dplatform-sdk-version="$sdkver" \
		-Dandroid-stub=true \
		-Dgallium-drivers= \
		-Dvulkan-drivers=freedreno \
		-Dvulkan-beta=true \
		-Dfreedreno-kmds=kgsl \
		-Degl=disabled \
		-Dandroid-libbacktrace=disabled

	echo "Compiling build files ..." $'\n'
	ninja -C build-android-aarch64 install

	if ! [ -f "/tmp/turnip-$2/lib/libvulkan_freedreno.so" ]; then
		echo -e "$red Build failed! $nocolor" && exit 1
	fi

	echo "Making the archive ..."
	cd "/tmp/turnip-$2/lib"
	cat <<EOF >"meta.json"
{
  "schemaVersion": 1,
  "name": "Turnip ($2) $BUILD_VERSION",
  "description": "Built from $1 branch for Adreno 6xx/7xx (API $sdkver)",
  "author": "whitebelyash",
  "packageVersion": "1",
  "vendor": "Mesa",
  "driverVersion": "Vulkan 1.4.335",
  "minApi": 28,
  "libraryName": "libvulkan_freedreno.so"
}
EOF
	zip -q "/tmp/turnip-$2-$BUILD_VERSION.zip" libvulkan_freedreno.so meta.json
	cd "$workdir/$srcfolder"

	if ! [ -f "/tmp/turnip-$2-$BUILD_VERSION.zip" ]; then
		echo -e "$red Failed to pack the archive! $nocolor" && exit 1
	fi

	echo -e "$green Done: /tmp/turnip-$2-$BUILD_VERSION.zip $nocolor"
}

run_all
