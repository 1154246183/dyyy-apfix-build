TARGET = iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DYYYAPFix
DYYYAPFix_FILES = DYYYAPFix.m
DYYYAPFix_CFLAGS = -fobjc-arc -Wno-unused-function
DYYYAPFix_FRAMEWORKS = Foundation UIKit

include $(THEOS_MAKE_PATH)/tweak.mk
