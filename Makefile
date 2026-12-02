ARCHS = armv7 arm64
TARGET = iphone:clang:latest:8.0
DEBUG = 0

PACKAGE_VERSION = 1.0.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MMKeyboard8
MMKeyboard8_FILES = Tweak.xm
MMKeyboard8_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore CoreText AudioToolbox
MMKeyboard8_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -fno-exceptions

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += mmfontpatch
include $(THEOS_MAKE_PATH)/aggregate.mk
