TARGET := iphone:clang:latest:15.0
# ?= so the scheme can be overridden on the command line:
#   make package FINALPACKAGE=1                              (rootless, /var/jb)
#   make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide (RootHide, jbroot)
# RootHide builds require the roothide/theos fork.
THEOS_PACKAGE_SCHEME ?= rootless
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS = arm64e
else
ARCHS = arm64 arm64e
endif
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AirPodsAutoNoise
AirPodsAutoNoise_FILES = Tweak.m
# Foundation only: MediaRemote is dlopen'ed at runtime so a missing private
# symbol degrades gracefully instead of preventing the tweak from loading.
# The code contains no /var/jb literals, so it is RootHide-clean as-is.
AirPodsAutoNoise_FRAMEWORKS = Foundation
AirPodsAutoNoise_CFLAGS = -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
AirPodsAutoNoise_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                            -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/tweak.mk
SUBPROJECTS += airpodsautonoiseprefs
include $(THEOS_MAKE_PATH)/aggregate.mk
