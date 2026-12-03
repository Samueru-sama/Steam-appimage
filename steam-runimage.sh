#!/usr/bin/env bash
set -e

export ARCH="$(uname -m)"
export DESKTOP=~/steam.desktop
export ICON=~/steam.png
export STARTUPWMCLASS=steam
export UPINFO="gh-releases-zsync|$(echo "$GITHUB_REPOSITORY" | tr '/' '|')|latest|*-$ARCH.AppImage.zsync"

QUICK_SHARUN="https://raw.githubusercontent.com/pkgforge-dev/Anylinux-AppImages/refs/heads/main/useful-tools/quick-sharun.sh"

# An example of steam packaging in a RunImage container

if [ ! -x 'runimage' ]; then
	echo '== download base RunImage'
	curl -o runimage -L "https://github.com/VHSgunzo/runimage/releases/download/continuous/runimage-$(uname -m)"
	chmod +x runimage
fi

# Steam calls SDL_DisableScreenSaver() periodically, which keeps the screensaver
# off even when no game runs: https://github.com/ValveSoftware/steam-for-linux/issues/5607
# We preload a library that turns the call into a no-op in the steam client only.
#
# The library is injected through DEBUGGER, which steam exports to every game it
# starts. SteamVR 2.19+ runs in its own container where the wrapper does not
# exist, so the wrapper unsets DEBUGGER before starting steam.
build_screensaver_fix() {
	set -e
	local srcdir
	srcdir="$(mktemp -d)"

	cat <<- 'EOF' > "$srcdir/fix.c"
	#define _GNU_SOURCE
	#include <dlfcn.h>
	#include <string.h>
	#include <unistd.h>

	static void (*real_function)(void);
	static int calling_exe_is_steam = -1;

	static int exe_is_steam(void)
	{
		char path[1024];
		const char *name;
		ssize_t len;

		if (calling_exe_is_steam != -1)
			return calling_exe_is_steam;

		len = readlink("/proc/self/exe", path, sizeof(path) - 1);
		if (len < 0) {
			calling_exe_is_steam = 0;
			return 0;
		}
		path[len] = '\0';

		name = strrchr(path, '/');
		name = name ? name + 1 : path;
		calling_exe_is_steam = strcmp(name, "steam") == 0;
		return calling_exe_is_steam;
	}

	void SDL_DisableScreenSaver(void)
	{
		if (exe_is_steam())
			return;

		if (real_function == NULL) {
			real_function = dlvsym(RTLD_NEXT, "SDL_DisableScreenSaver", "libSDL2-2.0.so.0");
			if (real_function == NULL)
				real_function = dlsym(RTLD_NEXT, "SDL_DisableScreenSaver");
		}
		if (real_function != NULL)
			real_function();
	}
	EOF

	gcc -m32 -O2 -shared -fPIC -o /usr/lib32/sdl_block_screensaver_inhibit.so "$srcdir/fix.c" -ldl
	gcc -O2 -shared -fPIC -o /usr/lib/sdl_block_screensaver_inhibit.so "$srcdir/fix.c" -ldl
	rm -rf "$srcdir"

	cat <<- 'EOF' > /usr/bin/steam_sdl_injection.sh
	#!/usr/bin/env sh
	# DEBUGGER must not reach the games steam starts, see build_screensaver_fix
	unset DEBUGGER
	export LD_PRELOAD=sdl_block_screensaver_inhibit.so
	export SDL_VIDEO_ALLOW_SCREENSAVER=1
	exec "$@"
	EOF

	cat <<- 'EOF' > /usr/bin/steam-screensaver-fix
	#!/usr/bin/env sh
	export DEBUGGER=steam_sdl_injection.sh
	exec steam "$@"
	EOF

	chmod +x /usr/bin/steam_sdl_injection.sh /usr/bin/steam-screensaver-fix
}
export -f build_screensaver_fix

run_install() {
	set -e

	INSTALL_PKGS=(
		steam egl-wayland vulkan-radeon lib32-vulkan-radeon
		vulkan-intel lib32-vulkan-intel vulkan-nouveau lib32-vulkan-nouveau
		lib32-libpipewire libpipewire pipewire
		lib32-libpipewire libpulse lib32-libpulse vkd3d lib32-vkd3d wget
		vulkan-mesa-layers lib32-vulkan-mesa-layers freetype2 lib32-freetype2 fuse2
		mangohud lib32-mangohud gamescope gamemode zenity-gtk3
		gcc
	)

	echo '== checking for updates'
	rim-update

	echo '== install packages'
	pac --needed --noconfirm -S "${INSTALL_PKGS[@]}"

	echo '== build screensaver fix (replaces steam-screensaver-fix)'
	build_screensaver_fix

	echo '== install glibc with patches for Easy Anti-Cheat (optionally)'
	yes|pac -S glibc-eac lib32-glibc-eac

	echo '== install debloated packages for space saving (optionally)'
	EXTRA_PACKAGES="https://raw.githubusercontent.com/pkgforge-dev/Anylinux-AppImages/refs/heads/main/useful-tools/get-debloated-pkgs.sh"
	wget --retry-connrefused --tries=30 "$EXTRA_PACKAGES" -O ./get-debloated-pkgs.sh
	chmod +x ./get-debloated-pkgs.sh
	./get-debloated-pkgs.sh --add-mesa llvm-libs gtk3-mini opus-mini libxml2-mini glycin-mini icu-mini

	# remove llvm-libs but don't force it just in case something else depends on it
	pac -Rsn --noconfirm llvm-libs || true
	# same for glycin
	pac -Rsn --noconfirm glycin || true

	VERSION=$(pacman -Q steam | awk 'NR==1 {print $2; exit}')
	[ -n "$VERSION" ] && echo "$VERSION" > ~/version

	echo '== shrink (optionally)'
	pac -Rsndd --noconfirm wget gocryptfs jq gnupg perl
	rim-shrink --all
	pac -Rsndd --noconfirm gcc binutils gettext


	pac -Qi | awk -F': ' '/Name/ {name=$2}
	/Installed Size/ {size=$2}
	name && size {print name, size; name=size=""}' \
		| column -t | grep MiB | sort -nk 2

	cp /usr/share/icons/hicolor/256x256/apps/steam.png ~/
	cp /usr/share/applications/steam.desktop ~/

	# Use host xdg-open
	ln -sf /var/host/bin/xdg-open /usr/bin/xdg-open

	# allow steam to run as root
	sed -i 's|"$(id -u)" == "0"|"$(id -u)" == "69"|' /usr/lib/steam/bin_steam.sh

	# do not let steam install a desktop entry
	sed -i 's|\[ ! -L "$DESKTOP_DIR/$STEAMPACKAGE.desktop" \]|false|' /usr/lib/steam/bin_steam.sh

	echo '== create RunImage config for app (optionally)'
	cat <<- 'EOF' > "$RUNDIR/config/Run.rcfg"
	RIM_CMPRS_LVL="${RIM_CMPRS_LVL:=22}"
	RIM_CMPRS_BSIZE="${RIM_CMPRS_BSIZE:=25}"
	RIM_HOST_XDG_OPEN="${RIM_HOST_XDG_OPEN:=1}"
	RIM_SYS_NVLIBS="${RIM_SYS_NVLIBS:=1}"
	RIM_NVIDIA_DRIVERS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/runimage_nvidia"
	RIM_SHARE_ICONS="${RIM_SHARE_ICONS:=1}"
	RIM_SHARE_FONTS="${RIM_SHARE_FONTS:=1}"
	RIM_SHARE_THEMES="${RIM_SHARE_THEMES:=1}"
	RIM_HOST_TOOLS=git,xxd,xwininfo,xdotool,wget,unzip,yad
	RIM_BIND="/usr/share/locale:/usr/share/locale,/usr/lib/locale:/usr/lib/locale${RIM_EXTRA_BIND:+,${RIM_EXTRA_BIND}}"
	RIM_COPY_RESOLVCONF=1
	RIM_WAIT_RPIDS_EXIT=1
	RIM_AUTORUN=steam-screensaver-fix
	EOF

	echo '== Build new DwarFS runimage with zstd 22 lvl and 24 block size'
	rim-build -s steam.RunImage
}
export -f run_install

##########################

# enable OverlayFS mode, disable Nvidia driver check and run install steps
RIM_OVERFS_MODE=1 RIM_NO_NVIDIA_CHECK=1 ./runimage bash -c run_install
./steam.RunImage --runtime-extract
rm -f ./steam.RunImage

mv ./RunDir ./AppDir
mv ./AppDir/Run ./AppDir/AppRun

# steam-runtime is gone and now the script is called steam
# make a wrapper symlink since steam-screensaver-fix hasn't updated to that
ln -s ./steam ./AppDir/rootfs/usr/bin/steam-runtime || true
ln -s ./steam ./AppDir/rootfs/usr/bin/steam-native || true

# debloat
rm -rfv ./AppDir/sharun/bin/chisel \
	./AppDir/rootfs/usr/lib*/libgo.so* \
	./AppDir/rootfs/usr/lib*/libgphobos.so* \
	./AppDir/rootfs/usr/lib*/libgfortran.so* \
	./AppDir/rootfs/usr/bin/rsvg-convert \
	./AppDir/rootfs/usr/bin/rav1e \
	./AppDir/rootfs/usr/bin/rsvg-convert \
	./AppDir/rootfs/usr/*/*pacman* \
	./AppDir/rootfs/usr/share/gir-1.0 \
	./AppDir/rootfs/var/lib/pacman \
	./AppDir/rootfs/etc/pacman* \
	./AppDir/rootfs/usr/share/licenses \
	./AppDir/rootfs/usr/share/terminfo \
	./AppDir/rootfs/usr/share/icons/AdwaitaLegacy \
	./AppDir/rootfs/usr/lib/udev/hwdb.bin

# MAKE APPIMAGE
echo "Generating AppImage..."
export VERSION="$(cat ~/version)"
export OUTNAME=Steam-"$VERSION"-anylinux-"$ARCH".AppImage
wget --retry-connrefused --tries=30 "$QUICK_SHARUN" -O ./quick-sharun
chmod +x ./quick-sharun

# needs to be added here because it wont work in the config file
export ADD_PERMA_ENV_VARS='RIM_ALLOW_ROOT=1'
./quick-sharun --make-appimage

# make squashfs appbundle
UPINFO="gh-releases-zsync|$(echo "$GITHUB_REPOSITORY" | tr '/' '|')|latest|*$ARCH*.AppBundle.zsync"
wget -qO ./pelf "https://github.com/xplshn/pelf/releases/latest/download/pelf_$ARCH"
chmod +x ./pelf
echo "Generating [sqfs]AppBundle...(Go runtime)"
./pelf --add-appdir ./AppDir \
	--compression "-comp zstd -Xcompression-level 22 -b 1M" \
	--appbundle-id="com.valvesoftware.Steam-$(date +%d_%m_%Y)-ivanHC" \
	--appimage-compat --disable-use-random-workdir \
	--add-updinfo "$UPINFO" \
	--output-to "Steam-${VERSION}-anylinux-${ARCH}.sqfs.AppBundle"
zsyncmake ./*.AppBundle -u ./*.AppBundle

echo "All Done!"
