APP_NAME := AIQuotaBar
DISPLAY_NAME := TokenViewer
BUILD_DIR ?= /tmp/AIQuotaBar-build
DIST_DIR := dist
APP := $(BUILD_DIR)/$(APP_NAME).app
EXECUTABLE := $(APP)/Contents/MacOS/$(APP_NAME)
SOURCES := $(wildcard Sources/AIQuotaBar/*.swift)
ICON := $(BUILD_DIR)/$(DISPLAY_NAME).icns
ICON_SOURCE := Resources/TokenViewerIconSource.svg
INSTALLER_GUIDE := Resources/InstallerGuide.svg
DMG ?= $(DIST_DIR)/$(DISPLAY_NAME).dmg
CODESIGN_IDENTITY ?= -
# Keep the native architecture, but do not inherit the SDK's deployment floor.
MACOS_ARCH ?= $(shell uname -m)
MACOS_MIN_VERSION = $(shell /usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)
# The Codex helper imports quota.mjs, which starts quota-supervisor.mjs.
# Preserve this sibling layout without shipping the repository's tooling.
CODEX_RUNTIME_SOURCES := Scripts/codex-local-quota.mjs Experiments/NoBrowserQuota/quota.mjs Experiments/NoBrowserQuota/quota-supervisor.mjs
CODEX_RUNTIME_BUNDLE := $(APP)/Contents/Resources/Scripts
# Shipped inside the app for the user to install manually; tests stay out.
# Every file is a prerequisite of `app`: a missing one stops make before the
# build with "No rule to make target", and the packaged set is then checked.
DSH_EXTENSION_FILES := package.json cordis.patch.yml index.js receipt.js README.md
DSH_EXTENSION_SOURCES := $(addprefix Extensions/DeepSeekHarnessQuota/,$(DSH_EXTENSION_FILES))
DSH_EXTENSION_BUNDLE := $(APP)/Contents/Resources/Extensions/DeepSeekHarnessQuota
LOCALE_DIRS := en.lproj zh-Hans.lproj
LOCALE_FILES := $(addsuffix /Localizable.strings,$(LOCALE_DIRS))
BUNDLE_RESOURCES := $(DISPLAY_NAME).icns LICENSE README.md \
	$(addprefix Scripts/,$(notdir $(CODEX_RUNTIME_SOURCES))) \
	$(addprefix Extensions/DeepSeekHarnessQuota/,$(DSH_EXTENSION_FILES)) $(LOCALE_FILES)
BUNDLE_RESOURCE_DIRS := Extensions Extensions/DeepSeekHarnessQuota Scripts $(LOCALE_DIRS)

# Check shape as well as names: no symlinks, special files or extra directories.
# Run against the supplied bundle, including the exact private DMG stage copy.
define verify_bundle_resources
	( set -e; \
	bundle="$(1)"; resources="$$bundle/Contents/Resources"; \
	reject() { printf 'Bundle resource allowlist mismatch: %s (%s)\n' "$$resources" "$$1" >&2; exit 1; }; \
	for dir in "$$bundle" "$$bundle/Contents" "$$resources"; do \
		test -d "$$dir" && test ! -L "$$dir" || reject "expected directory: $$dir"; \
	done; \
	cd "$$resources"; \
	for dir in $(BUNDLE_RESOURCE_DIRS); do \
		test -d "$$dir" && test ! -L "$$dir" || reject "expected directory: $$dir"; \
	done; \
	for file in $(BUNDLE_RESOURCES); do \
		test -f "$$file" && test ! -L "$$file" || reject "expected regular file: $$file"; \
	done; \
	entries=$$(find . -mindepth 1 -print); \
	actual=$$(printf '%s\n' "$$entries" | LC_ALL=C sort); \
	expected=$$(printf '%s\n' $(addprefix ./,$(BUNDLE_RESOURCE_DIRS) $(BUNDLE_RESOURCES)) | LC_ALL=C sort); \
	test "$$actual" = "$$expected" || reject "unexpected entries" )
endef

.PHONY: all app test selftest benchmark snapshot dmg package-dmg check-deployment-target clean

all: app

app: $(ICON) Info.plist README.md LICENSE $(CODEX_RUNTIME_SOURCES) $(DSH_EXTENSION_SOURCES) $(addprefix Resources/,$(LOCALE_FILES))
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(CODEX_RUNTIME_BUNDLE)" "$(DSH_EXTENSION_BUNDLE)"
	swiftc -target "$(MACOS_ARCH)-apple-macos$(MACOS_MIN_VERSION)" -O $(SOURCES) -o "$(EXECUTABLE)" -framework AppKit -framework ApplicationServices -framework Security -framework JavaScriptCore
	cp Info.plist "$(APP)/Contents/Info.plist"
	cp "$(ICON)" "$(APP)/Contents/Resources/$(DISPLAY_NAME).icns"
	cp README.md LICENSE "$(APP)/Contents/Resources/"
	cp $(CODEX_RUNTIME_SOURCES) "$(CODEX_RUNTIME_BUNDLE)/"
	cp $(DSH_EXTENSION_SOURCES) "$(DSH_EXTENSION_BUNDLE)/"
	set -e; for locale in $(LOCALE_DIRS); do \
		mkdir -p "$(APP)/Contents/Resources/$$locale"; \
		cp "Resources/$$locale/Localizable.strings" "$(APP)/Contents/Resources/$$locale/"; \
	done
	$(call verify_bundle_resources,$(APP))
	xattr -cr "$(APP)"
	xattr -d com.apple.FinderInfo "$(APP)" 2>/dev/null || true
	xattr -d 'com.apple.fileprovider.fpfs#P' "$(APP)" 2>/dev/null || true
	codesign --force --deep --sign "$(CODESIGN_IDENTITY)" "$(APP)"

# 默认测试：完全本地、确定性，不触碰 Chrome、不读用户会话内容。
test: app
	plutil -lint "$(APP)/Contents/Info.plist"
	codesign --verify --deep --strict "$(APP)"
	"$(EXECUTABLE)" --version
	"$(EXECUTABLE)" --self-test -appDisplayLanguage en
	"$(EXECUTABLE)" --self-test -appDisplayLanguage zh-Hans
	swiftc Sources/AIQuotaBar/AppLocalization.swift Tests/LocalizationChecks.swift -o "$(BUILD_DIR)/localization-checks"
	"$(BUILD_DIR)/localization-checks" "$(APP)"
	node --test Experiments/NoBrowserQuota/quota.test.mjs Experiments/NoBrowserQuota/transport.test.mjs Extensions/DeepSeekHarnessQuota/test/extension.test.mjs

selftest: app
	"$(EXECUTABLE)" --self-test

# 本机统计性能基准：冷/热缓存耗时、读取字节、解析行数、峰值内存。只输出聚合值。
benchmark: app
	"$(EXECUTABLE)" --benchmark

# 本机额度和用量快照，不访问浏览器。
snapshot: app
	"$(EXECUTABLE)" --print-snapshot

dmg: app
	$(MAKE) package-dmg

# Verify the supplied bundle, including every architecture's macOS minimum.
define verify_deployment_target
	plist="$(1)/Contents/Info.plist"; \
	expected=$$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$$plist"); \
	bundle_executable=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$$plist"); \
	if [ "$$bundle_executable" != "$(APP_NAME)" ] || [ -z "$$expected" ]; then \
		echo "Invalid deployment metadata in $$plist" >&2; exit 1; \
	fi; \
	executable="$(1)/Contents/MacOS/$$bundle_executable"; \
	archs=$$(lipo -archs "$$executable"); \
	test -n "$$archs"; \
	for arch in $$archs; do \
		build=$$(vtool -arch "$$arch" -show-build "$$executable"); \
		actual=$$(printf '%s\n' "$$build" | awk '$$1 == "cmd" && $$2 == "LC_BUILD_VERSION" { commands++ } \
			$$1 == "platform" && $$2 == "MACOS" { macos++ } \
			$$1 == "minos" { versions++; version = $$2 } \
			END { if (commands == 1 && macos == 1 && versions == 1) print version }'); \
		if [ "$$actual" != "$$expected" ]; then \
			echo "Deployment target mismatch ($$arch): Mach-O minos $${actual:-unavailable}; LSMinimumSystemVersion $$expected" >&2; \
			exit 1; \
		fi; \
		echo "Deployment target verified ($$arch): macOS $$actual"; \
	done
endef

check-deployment-target:
	@set -e; $(call verify_deployment_target,$(APP))

# Build the Finder background alias on the same volume that users will mount.
package-dmg: check-deployment-target $(INSTALLER_GUIDE) Scripts/generate-installer-layout.py
	@set -e; \
	test -d "$(APP)"; \
	mkdir -p "$(dir $(DMG))"; \
	work=$$(mktemp -d /tmp/tokenviewer-dmg.XXXXXX); \
	mount="$$work/mount"; \
	trap 'if [ -e "$$mount/$(DISPLAY_NAME).app" ]; then hdiutil detach "$$mount" >/dev/null || exit 1; fi; rm -rf "$$work"' EXIT; \
	mkdir "$$work/stage" "$$mount"; \
	staged_app="$$work/stage/$(DISPLAY_NAME).app"; \
	ditto "$(APP)" "$$staged_app"; \
	$(call verify_deployment_target,$$staged_app); \
	$(call verify_bundle_resources,$$staged_app); \
	ln -s /Applications "$$work/stage/Applications"; \
	sips -s format png "$(INSTALLER_GUIDE)" --out "$$work/stage/.installer-guide.png" >/dev/null; \
	hdiutil create -fs HFS+ -volname "$(DISPLAY_NAME) Installer" -srcfolder "$$work/stage" -format UDRW "$$work/writable.dmg" >/dev/null; \
	hdiutil attach -nobrowse -noautoopen -mountpoint "$$mount" "$$work/writable.dmg" >/dev/null; \
	uv run --with 'ds-store==1.3.3' Scripts/generate-installer-layout.py "$$mount/.DS_Store" --background "$$mount/.installer-guide.png"; \
	hdiutil detach "$$mount" >/dev/null; \
	hdiutil convert "$$work/writable.dmg" -format UDZO -ov -o "$(DMG)"

$(ICON): Scripts/generate-app-icon.swift $(ICON_SOURCE)
	mkdir -p "$(BUILD_DIR)"
	sips -s format png "$(ICON_SOURCE)" --out "$(BUILD_DIR)/$(DISPLAY_NAME)IconSource.png"
	swift Scripts/generate-app-icon.swift "$(BUILD_DIR)"

clean:
	rm -rf "$(BUILD_DIR)" "$(DIST_DIR)"
