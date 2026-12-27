TARGET := iphone:clang:latest:16.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = MobileSafari

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SafariTranslate
SafariTranslate_FILES = Tweak.xm
SafariTranslate_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
SafariTranslate_FRAMEWORKS = UIKit WebKit

include $(THEOS_MAKE_PATH)/tweak.mk
