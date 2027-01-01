ARCHS = arm64
TARGET = iphone:clang:16.5:15.0
FINALPACKAGE = 1
include $(THEOS)/makefiles/common.mk
TWEAK_NAME = PulsarProbe
PulsarProbe_USE_MODULES = 0
PulsarProbe_FILES = Probe.mm
PulsarProbe_CFLAGS = -fobjc-arc
include $(THEOS_MAKE_PATH)/tweak.mk
