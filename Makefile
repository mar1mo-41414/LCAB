ARCHS = arm64
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = LCAdBlocker LCAB-pixiv

# devタグを拾わないようvから始まるタグに限定する。例: v1.0.9 / v1.0.9-7-g1234567
LCAB_VERSION := $(shell git describe --tags --match 'v*' --always --dirty 2>/dev/null || echo unknown)

LCAdBlocker_FILES = $(wildcard Sources/*.m)
LCAdBlocker_CFLAGS = -fobjc-arc -Wall -ISources -DAB_TWEAK_VERSION=\"$(LCAB_VERSION)\"
LCAdBlocker_FRAMEWORKS = UIKit Foundation StoreKit AVFoundation
LCAdBlocker_LIBRARY_EXTENSION = .dylib
LCAdBlocker_INSTALL_PATH = /usr/lib

LCAB-pixiv_FILES = $(wildcard Plugins/pixiv/*.m)
LCAB-pixiv_CFLAGS = $(LCAdBlocker_CFLAGS)
LCAB-pixiv_FRAMEWORKS = UIKit Foundation
LCAB-pixiv_LIBRARY_EXTENSION = .dylib
LCAB-pixiv_INSTALL_PATH = /usr/lib

include $(THEOS_MAKE_PATH)/library.mk
