#!/bin/sh
# Builds a rootless .deb without dpkg-deb (handy on macOS where dpkg is absent).
# Usage: ./package-local.sh   (run `make` first; make also builds daemon + prefs)
set -e

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

DYLIB="$(find .theos/obj -name 'NDIVCam.dylib' | head -1)"
DAEMON="$(find .theos/obj -name 'ndivcamrecv' -type f | head -1)"
PREFS_BUNDLE="$(find .theos/obj -name 'NDIVCamPrefs.bundle' -type d | head -1)"

for artifact in "$DYLIB" "$DAEMON" "$PREFS_BUNDLE"; do
    if [ -z "$artifact" ] || [ ! -e "$artifact" ]; then
        echo "error: build artifacts missing (looked for dylib/daemon/NDIVCamPrefs.bundle), run 'make' first" >&2
        exit 1
    fi
done

VERSION="$(grep -m1 '^Version:' control | awk '{print $2}')"
NAME="com.ndivcam.tweak"
OUT="packages/${NAME}_${VERSION}_iphoneos-arm64.deb"

WORK=".theos/pkg-tmp"
PKG="$WORK/pkg"
AUX="$WORK/aux"          # archives are built here, never inside the dirs being archived
rm -rf "$WORK"
mkdir -p "$PKG/var/jb/Library/MobileSubstrate/DynamicLibraries" \
         "$PKG/var/jb/usr/libexec" \
         "$PKG/var/jb/Library/LaunchDaemons" \
         "$PKG/var/jb/Library/PreferenceBundles" \
         "$PKG/var/jb/Library/PreferenceLoader/Preferences" \
         "$PKG/DEBIAN" \
         "$AUX" \
         "packages"

# --- mediaserverd tweak ---
cp "$DYLIB" "$PKG/var/jb/Library/MobileSubstrate/DynamicLibraries/NDIVCam.dylib"
cp NDIVCam.plist "$PKG/var/jb/Library/MobileSubstrate/DynamicLibraries/NDIVCam.plist"
# ElleKit expects the filter plist in binary form (like every other tweak on the
# device); a text plist silently results in "no injection".
plutil -convert binary1 "$PKG/var/jb/Library/MobileSubstrate/DynamicLibraries/NDIVCam.plist"
chmod 0755 "$PKG/var/jb/Library/MobileSubstrate/DynamicLibraries/NDIVCam.dylib"
chmod 0644 "$PKG/var/jb/Library/MobileSubstrate/DynamicLibraries/NDIVCam.plist"

# --- NDI receiver daemon ---
cp "$DAEMON" "$PKG/var/jb/usr/libexec/ndivcamrecv"
chmod 0755 "$PKG/var/jb/usr/libexec/ndivcamrecv"

# Re-sign with the daemon entitlements. Without platform-application launchd gets the
# binary SIGKILLed (exit 137) on start; without no-sandbox it runs default-deny and
# fails every open() on /private/var/tmp with EPERM (errno 1).
if command -v ldid >/dev/null 2>&1; then
    ldid -S"$ROOT/daemon/entitlements.plist" "$PKG/var/jb/usr/libexec/ndivcamrecv"
elif [ -x "$THEOS/bin/ldid" ]; then
    "$THEOS/bin/ldid" -S"$ROOT/daemon/entitlements.plist" "$PKG/var/jb/usr/libexec/ndivcamrecv"
else
    echo "warning: ldid not found, daemon will not run under launchd" >&2
fi

cp layout/Library/LaunchDaemons/com.ndivcam.recv.plist "$PKG/var/jb/Library/LaunchDaemons/"
chmod 0644 "$PKG/var/jb/Library/LaunchDaemons/com.ndivcam.recv.plist"

# --- Settings app section (PreferenceBundle + PreferenceLoader entry, like Crane) ---
cp -R "$PREFS_BUNDLE" "$PKG/var/jb/Library/PreferenceBundles/"
cp layout/Library/PreferenceLoader/Preferences/NDIVCam.plist \
   "$PKG/var/jb/Library/PreferenceLoader/Preferences/NDIVCam.plist"
chmod 0644 "$PKG/var/jb/Library/PreferenceLoader/Preferences/NDIVCam.plist"
chmod 0755 "$PKG/var/jb/Library/PreferenceBundles/NDIVCamPrefs.bundle/NDIVCamPrefs"
find "$PKG/var/jb/Library/PreferenceBundles" -type f ! -name NDIVCamPrefs -exec chmod 0644 {} \;

# --- control ---
cp control "$PKG/DEBIAN/control"
echo "Installed-Size: $(( $(du -k "$DYLIB" | cut -f1) + $(du -k "$DAEMON" | cut -f1) + $(du -sk "$PREFS_BUNDLE" | cut -f1) ))" >> "$PKG/DEBIAN/control"
cp layout/DEBIAN/postinst "$PKG/DEBIAN/postinst"
chmod 0755 "$PKG/DEBIAN/postinst"

# COPYFILE_DISABLE/--no-mac-metadata: без AppleDouble (._*) записей — dpkg на iOS
# падает на них, пытаясь создать /._var в read-only rootfs.
TAR_NOMAC="--no-xattrs --no-mac-metadata"

# Debian layout: control archive holds the DEBIAN metadata contents at its root.
( cd "$PKG/DEBIAN" && COPYFILE_DISABLE=1 tar $TAR_NOMAC --owner=0 --group=0 -czf "$ROOT/$AUX/control.tar.gz" . )
( cd "$PKG" && COPYFILE_DISABLE=1 tar $TAR_NOMAC --owner=0 --group=0 -czf "$ROOT/$AUX/data.tar.gz" ./var )
printf '2.0\n' > "$AUX/debian-binary"

rm -f "$OUT"
( cd "$AUX" && tar --format=argnu -cf "$ROOT/$OUT" debian-binary control.tar.gz data.tar.gz )

echo "built: $OUT"
