# mediaserverd is arm64e on A12+ devices, so the tweak itself must be fat
# (arm64 + arm64e). The NDI SDK static library only has an arm64 slice, so all
# NDI code lives in the separate `daemon` subproject (arm64 executable) and the
# settings bundle talks to it through shared memory + the prefs plist.
export ARCHS = arm64 arm64e
export TARGET = iphone:clang:16.5:15.0
export THEOS_PACKAGE_SCHEME = rootless

INSTALL_TARGET_PROCESSES = mediaserverd Prefs

SUBPROJECTS += daemon prefs

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NDIVCam

NDIVCam_FILES = \
	src/NDIVBridge.m \
	src/NDIVHook.xm

NDIVCam_CFLAGS = -fobjc-arc -Wno-unused-function
NDIVCam_FRAMEWORKS = Foundation CoreMedia CoreVideo CoreImage CoreGraphics QuartzCore ImageIO

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

after-install::
	install.exec "mkdir -p /var/jb/private/var/tmp/ndivcam 2>/dev/null; chmod 0777 /var/jb/private/var/tmp/ndivcam 2>/dev/null; mkdir -p /private/var/tmp/ndivcam; chmod 0777 /private/var/tmp/ndivcam; launchctl load -w /var/jb/Library/LaunchDaemons/com.ndivcam.recv.plist 2>/dev/null; killall -9 ndivcamrecv 2>/dev/null; killall -9 mediaserverd 2>/dev/null; killall -9 Prefs 2>/dev/null"
