# Insta360 Link Ctl — build & install

FRAMEWORKS = -framework IOKit -framework CoreFoundation -framework AppKit \
             -framework Foundation -framework QuartzCore -framework CoreMIDI
FLAGS = -O2 -fobjc-arc -Wno-deprecated-declarations
APP = Insta360LinkCtl.app

.PHONY: all clean install uninstall

all: $(APP)/Contents/MacOS/Insta360LinkCtl insta360-ptz insta360-wake

$(APP)/Contents/MacOS/Insta360LinkCtl: insta360-menubar.m
	@mkdir -p $(APP)/Contents/MacOS
	clang $(FRAMEWORKS) $(FLAGS) -o $@ $<
	@echo "Built $(APP)"

insta360-ptz: insta360-ptz.c
	clang -framework IOKit -framework CoreFoundation $(FLAGS) -o $@ $<

insta360-wake: insta360-wake.c
	clang -framework IOKit -framework CoreFoundation $(FLAGS) -o $@ $<

install: all
	cp -r $(APP) /Applications/
	@echo "Installed to /Applications/Insta360 Link Ctl.app"
	@echo "Open from Spotlight or Applications folder"

uninstall:
	rm -rf "/Applications/Insta360LinkCtl.app"
	@echo "Removed from /Applications"

clean:
	rm -f insta360-ptz insta360-wake
	rm -f $(APP)/Contents/MacOS/Insta360LinkCtl
