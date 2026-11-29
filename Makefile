# make test   unit + conformance tests (conformance needs ../meeting-archive)
# make app    build/Meeting Archive.app, ad-hoc signed
# make tour   run the app's scripted tour in a throwaway home; pictures in build/tour
# make preview    open the real app, from first-run setup, in a throwaway home
# make preview-dark   the same in dark mode
# make measure    memory and processor cost of app, helper and backup on a 3,000-meeting archive (~4 min)
# make release    the notarized DMG that goes on the website (docs/RELEASE.md); DRY_RUN=1 to rehearse
# make mcpb       build/Meeting Archive.mcpb, the file Claude installs with a double-click (untested in Claude)
# make store      the Mac App Store package (docs/APP_STORE.md); UPLOAD=1 to send it
# make store-drill    the sandboxed App Store build, run end to end on this Mac with a stand-in Granola
.PHONY: test app tour preview preview-dark measure mcpb release store store-drill clean

test:
	swift build --build-tests
	swift test

app:
	scripts/build-app.sh

# One sequential job: start the stand-in Granola, run the tour, stop the server.
tour: app
	@rm -rf build/tour-home build/tour && mkdir -p "build/tour-home/Library/Application Support/Claude" \
		"build/tour-home/Library/CloudStorage/GoogleDrive-you@example.com/My Drive" \
		"build/tour-home/Library/Mobile Documents/com~apple~CloudDocs"
	@python3 scripts/fake-granola.py 18765 & echo $$! > build/fake-granola.pid; sleep 1
	@-defaults delete com.kanetechgroup.MeetingArchive.testhome 2>/dev/null
	-MEETING_ARCHIVE_HOME="$(CURDIR)/build/tour-home" MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:18765 \
		MEETING_ARCHIVE_TOUR="$(CURDIR)/build/tour" "build/Meeting Archive.app/Contents/MacOS/MeetingArchive"
	@kill `cat build/fake-granola.pid`; rm build/fake-granola.pid
	@-defaults delete com.kanetechgroup.MeetingArchive.testhome 2>/dev/null
	@cat build/tour/tour.log; echo; ls build/tour

# Look at the app as a new user would, without touching the real archive, the
# Keychain or Claude's settings. The home has a stand-in Google Drive folder and
# a Claude settings folder so every setup step has something to do, and the
# stand-in Granola accepts any key starting "grn_test" (paste a long one to see
# it checked on paste). With a Dock icon, so it can be found and quit; the
# server stops when the app quits.
APPEARANCE ?= light
preview: app
	@rm -rf build/preview-home && mkdir -p "build/preview-home/Library/Application Support/Claude" \
		"build/preview-home/Library/CloudStorage/GoogleDrive-you@example.com/My Drive" \
		"build/preview-home/Library/Mobile Documents/com~apple~CloudDocs"
	@-defaults delete com.kanetechgroup.MeetingArchive.testhome 2>/dev/null
	@python3 scripts/fake-granola.py 18765 & echo $$! > build/fake-granola.pid; sleep 1
	-MEETING_ARCHIVE_HOME="$(CURDIR)/build/preview-home" MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:18765 \
		MEETING_ARCHIVE_DOCK=1 MEETING_ARCHIVE_APPEARANCE=$(APPEARANCE) "build/Meeting Archive.app/Contents/MacOS/MeetingArchive"
	@kill `cat build/fake-granola.pid`; rm build/fake-granola.pid
	@-defaults delete com.kanetechgroup.MeetingArchive.testhome 2>/dev/null

preview-dark:
	@$(MAKE) preview APPEARANCE=dark

measure: app
	@scripts/measure.sh

release:
	@scripts/release.sh

store:
	@scripts/store.sh

store-drill:
	@DRY_RUN=1 scripts/store.sh
	@scripts/store-drill.sh

mcpb: app
	@python3 scripts/make-mcpb.py "build/Meeting Archive.app" "build/Meeting Archive.mcpb"

clean:
	rm -rf .build build
