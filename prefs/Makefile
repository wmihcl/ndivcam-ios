#
# PreferenceBundle for the Settings app section (same layout as CranePrefs).
# Built for arm64 + arm64e because the Settings app runs as arm64e on A12+.
#
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = NDIVCamPrefs
NDIVCamPrefs_INSTALL_PATH = /Library/PreferenceBundles

NDIVCamPrefs_FILES = NDIVRootListController.mm NDIVStreamStatusCell.mm ../src/NDIVBridge.m ../src/NDIVService.mm
NDIVCamPrefs_CFLAGS = -fobjc-arc -Wno-unused-function -I$(THEOS_PROJECT_DIR)/src
NDIVCamPrefs_CXXFLAGS = -fobjc-arc -std=c++17 -I$(THEOS_PROJECT_DIR)/src
NDIVCamPrefs_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore
NDIVCamPrefs_PRIVATE_FRAMEWORKS = Preferences

include $(THEOS_MAKE_PATH)/bundle.mk
