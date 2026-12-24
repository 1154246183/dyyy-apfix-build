TARGET = iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = Aweme

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DYYYAPFix
DYYYAPFix_FILES = DYYYAPFix.m fishhook.c
DYYYAPFix_CFLAGS = -fobjc-arc -Wno-unused-function -Wno-error
DYYYAPFix_FRAMEWORKS = Foundation UIKit MediaPlayer

include $(THEOS_MAKE_PATH)/tweak.mk
