ARCHS = arm64
TARGET = iphone:clang:16.5:15.0
FINALPACKAGE = 1
include $(THEOS)/makefiles/common.mk
TWEAK_NAME = PulsarInternal
PulsarInternal_USE_MODULES = 0
PulsarInternal_FILES = Internal.mm
PulsarInternal_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
PulsarInternal_FRAMEWORKS = UIKit Foundation QuartzCore CoreGraphics
include $(THEOS_MAKE_PATH)/tweak.mk
