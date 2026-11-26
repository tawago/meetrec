BREW := $(shell brew --prefix 2>/dev/null || echo /opt/homebrew)
ARCH := $(shell uname -m)
APP  := MeetRec.app
# Sign with your Apple Development / Developer ID certificate if you have one: macOS then keeps the
# microphone and system audio permissions across rebuilds. Without one, ad-hoc (asks again after each build).
SIGN ?= $(shell security find-identity -v -p codesigning 2>/dev/null | grep -m1 -oE '[0-9A-F]{40} "(Developer ID Application|Apple Development)' | cut -c1-40)
SIGN := $(if $(SIGN),$(SIGN),-)

all: $(APP)

$(APP): MeetRec.swift Info.plist
	@test -f $(BREW)/lib/libmp3lame.a || { echo "LAME not found. Run: brew install lame"; exit 1; }
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS
	cp Info.plist $(APP)/Contents/
	swiftc -swift-version 5 -O -target $(ARCH)-apple-macos14.0 MeetRec.swift \
		-import-objc-header $(BREW)/include/lame/lame.h \
		$(BREW)/lib/libmp3lame.a $(BREW)/lib/libmpg123.a \
		-o $(APP)/Contents/MacOS/MeetRec || { rm -rf $(APP); exit 1; }
	codesign --force --sign $(SIGN) $(APP)

install: $(APP)
	-pkill -x MeetRec
	rm -rf /Applications/$(APP)
	cp -R $(APP) /Applications/
	open /Applications/$(APP)

uninstall:
	-pkill -x MeetRec
	rm -rf /Applications/$(APP)

clean:
	rm -rf $(APP)

.PHONY: all install uninstall clean
