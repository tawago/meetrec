BREW := $(shell brew --prefix 2>/dev/null || echo /opt/homebrew)
ARCH := $(shell uname -m)
APP  := MeetRec.app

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
	codesign --force --sign - $(APP)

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
