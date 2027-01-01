ARCHS := arm64
TARGET := iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES := PulsarInjector

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME := PulsarInjector

$(APPLICATION_NAME)_FILES := $(wildcard sources/*.m) $(wildcard sources/*.mm)
$(APPLICATION_NAME)_CFLAGS += -fobjc-arc -Wno-deprecated-declarations
$(APPLICATION_NAME)_FRAMEWORKS += UIKit Foundation
$(APPLICATION_NAME)_CODESIGN_FLAGS += -Slayout/entitlements.plist
$(APPLICATION_NAME)_RESOURCE_DIRS = ./Resources

include $(THEOS_MAKE_PATH)/application.mk

before-all::
	@$(MAKE) --no-print-directory -C probe THEOS_PROJECT_DIR="$(CURDIR)/probe" _THEOS_LOCAL_DATA_DIR="$(CURDIR)/probe/.theos" all
	@cp probe/.theos/obj/PulsarProbe.dylib Resources/PulsarProbe.dylib
	@$(MAKE) --no-print-directory -C internal THEOS_PROJECT_DIR="$(CURDIR)/internal" _THEOS_LOCAL_DATA_DIR="$(CURDIR)/internal/.theos" all
	@cp internal/.theos/obj/PulsarInternal.dylib Resources/PulsarInternal.dylib

after-all::
	@rm -rf packages
	@mkdir -p Payload
	@cp -R .theos/obj/$(APPLICATION_NAME).app Payload
	@find Payload -type d -exec chmod 0755 {} +
	@find Payload -type f -exec chmod 0644 {} +
	@chmod 0755 Payload/$(APPLICATION_NAME).app/$(APPLICATION_NAME)
	@zip -rq $(APPLICATION_NAME).tipa Payload
	@rm -rf Payload
	@mkdir -p packages
	@mv $(APPLICATION_NAME).tipa packages
