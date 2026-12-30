TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME ?= rootless
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS = arm64e
else
ARCHS = arm64 arm64e
endif

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AirPodsAutoNoisePrefs
AirPodsAutoNoisePrefs_FILES = AANRootListController.m
AirPodsAutoNoisePrefs_FRAMEWORKS = UIKit
AirPodsAutoNoisePrefs_INSTALL_PATH = /Library/PreferenceBundles
AirPodsAutoNoisePrefs_CFLAGS = -fobjc-arc -O2 -Wall
# Preferences is a private framework with no public .tbd; resolve
# PSListController at runtime inside the Settings process.
AirPodsAutoNoisePrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
AirPodsAutoNoisePrefs_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                                 -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/bundle.mk
