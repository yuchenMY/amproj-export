# Makefile - Build release, cloud telemetry, and debug AMProjExport dylibs
# Requirements: macOS + Xcode CLT
# Usage: make

SDK  = $(shell xcrun --sdk iphoneos --show-sdk-path)
CC   = $(shell xcrun --sdk iphoneos -f clang)
RAW_CC = $(shell xcrun --sdk iphoneos -f clang)
SWIFT_LIBDIR = $(dir $(shell xcrun -f swiftc))../lib/swift/iphoneos
LEGACY_862 ?= 0
DIAGNOSTIC_BUILD_ID ?= $(shell git rev-parse --short=12 HEAD)-beta
RELEASE_CODE ?= 187
CLIENT_BUILD_ID ?= $(shell git rev-parse --short=12 HEAD)
CLIENT_RELEASE_DATE ?= $(shell TZ=Asia/Shanghai date +%Y%m%d)
CFLAGS = -arch arm64 -dynamiclib -isysroot $(SDK) \
         -miphoneos-version-min=14.0 -fobjc-arc -O2 \
         -DAMPROJ_RELEASE_CODE=$(RELEASE_CODE) -DAMPROJ_CLIENT_BUILD_ID='"$(CLIENT_BUILD_ID)"' \
         -DAMPROJ_CLIENT_RELEASE_DATE='"$(CLIENT_RELEASE_DATE)"'
LOADER_CFLAGS = -arch arm64 -dynamiclib -isysroot $(SDK) \
                -miphoneos-version-min=14.0 -O2
LDLIBS = -L$(SDK)/usr/lib/swift -L$(SWIFT_LIBDIR) -Wl,-rpath,/usr/lib/swift \
         -framework Foundation -framework UIKit -framework QuartzCore \
         -framework CoreGraphics -framework CoreVideo -framework Accelerate -framework Photos -framework AVFoundation -framework CoreMedia \
         -framework Metal -framework IOSurface -framework ImageIO \
         -framework UniformTypeIdentifiers -framework SafariServices -lz -lcompression

.PHONY: all clean legacy-loader

all: AMProjExport.dylib AMProjExportDebug.dylib AMHomeUI.dylib AMProjExportBeta.dylib

AMProjExportSource.o: AMProjExportSource.swift
	xcrun --sdk iphoneos swiftc -target arm64-apple-ios14.0 -sdk $(SDK) \
		-parse-as-library -O -emit-object -module-name AMProjExportSource $< -o $@

AMProjExport.dylib: AMProjExport.m AMProjArchiveWriter.h AMProjZIPWriter.m AMProjZIPWriter.h AMProjImportArchive.m AMProjImportArchive.h AMProjNativeImportBridge.m AMProjNativeImportBridge.h AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMProjV865ProjectFlow.h AMDebugTransport.m AMDebugTransport.h AMCloudSync.m AMCloudSync.h AMCloudPlugins.m AMCloudPlugins.h AMEditorCustomization.m AMEditorCustomization.h AMEditorPerformance.m AMEditorPerformance.h AMProjCrashReporter.m AMProjCrashReporter.h AMProjBetaDiagnostics.m AMProjBetaDiagnostics.h AMProjPerformancePolicy.h AMProjPerformanceReport.h AMProjThreadProbe.o
AMProjExport.dylib: AMCloudTabPolicy.h AMClientRelease.m AMClientRelease.h AMClientReleasePolicy.h AMClientPackageIdentity.h AMAppUpdate.m AMAppUpdate.h AMAppUpdatePolicy.h AMDeviceAuthorization.m AMDeviceAuthorization.h AMDeviceAuthorizationKey.m AMDeviceAuthorizationKey.h AMDeviceLeaseVerifier.h
	$(CC) $(CFLAGS) -DAMPROJ_ENABLE_LEGACY_862=$(LEGACY_862) -DAMPROJ_TELEMETRY=1 -DAMPROJ_CLOUD_SYNC=1 -DAMPROJ_ON_DEMAND_DIAGNOSTICS=1 -o $@ AMProjExport.m AMProjExportSource.o AMProjZIPWriter.m AMProjImportArchive.m AMProjNativeImportBridge.m AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMDebugTransport.m AMCloudSync.m AMClientRelease.m AMAppUpdate.m AMDeviceAuthorization.m AMDeviceAuthorizationKey.m AMCloudPlugins.m AMEditorCustomization.m AMEditorPerformance.m AMProjCrashReporter.m AMProjBetaDiagnostics.m AMProjThreadProbe.o $(LDLIBS) -framework Security -framework WebKit -install_name @rpath/AMProjExport.dylib
	@ls -la $@

AMProjExportOffline.dylib: AMProjExport.m AMProjArchiveWriter.h AMProjZIPWriter.m AMProjZIPWriter.h AMProjImportArchive.m AMProjImportArchive.h AMProjNativeImportBridge.m AMProjNativeImportBridge.h AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMProjV865ProjectFlow.h AMEditorPerformance.m AMEditorPerformance.h AMProjCrashReporter.m AMProjCrashReporter.h
	$(CC) $(CFLAGS) -DAMPROJ_ENABLE_LEGACY_862=$(LEGACY_862) -o $@ AMProjExport.m AMProjExportSource.o AMProjZIPWriter.m AMProjImportArchive.m AMProjNativeImportBridge.m AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMEditorPerformance.m AMProjCrashReporter.m $(LDLIBS) -install_name @rpath/AMProjExportOffline.dylib
	@ls -la $@

AMProjExportDebug.dylib: AMProjExport.m AMProjArchiveWriter.h AMProjZIPWriter.m AMProjZIPWriter.h AMProjImportArchive.m AMProjImportArchive.h AMProjNativeImportBridge.m AMProjNativeImportBridge.h AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMProjV865ProjectFlow.h AMDebugTransport.m AMDebugTransport.h AMEditorPerformance.m AMEditorPerformance.h AMProjCrashReporter.m AMProjCrashReporter.h
	$(CC) $(CFLAGS) -DAMPROJ_ENABLE_LEGACY_862=$(LEGACY_862) -DAMPROJ_DEBUG=1 -o $@ AMProjExport.m AMProjExportSource.o AMProjZIPWriter.m AMProjImportArchive.m AMProjNativeImportBridge.m AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMDebugTransport.m AMEditorPerformance.m AMProjCrashReporter.m $(LDLIBS)
	@ls -la $@

AMMeowLoader.dylib: AMMeowLoader.c
	$(CC) $(LOADER_CFLAGS) -Wall -Wextra -Werror -o $@ $< -install_name @rpath/AMMeowLoader.dylib
	@ls -la $@

# Historical fallback only. Build 865 strongly loads AMProjExport.dylib and
# must not ship this loader, otherwise the release library can initialize twice.
legacy-loader: AMMeowLoader.dylib

AMHomeUI.dylib: AMHomeUI.m AMHomeUI.h AMDeviceLeaseVerifier.h
	$(CC) $(CFLAGS) -Wall -Wextra -Werror -o $@ AMHomeUI.m \
		-framework Foundation -framework UIKit -framework QuartzCore \
		-framework CoreGraphics -framework WebKit -framework CoreText -framework Security \
		-install_name @rpath/AMHomeUI.dylib
	@ls -la $@

AMProjThreadProbe.o: AMProjThreadProbe.c AMProjThreadProbe.h
	$(RAW_CC) $(filter-out -dynamiclib -fobjc-arc,$(CFLAGS)) -Wall -Wextra -Werror -c AMProjThreadProbe.c -o $@

AMProjExportBeta.dylib: AMProjExport.dylib AMEditorPerformance.m AMEditorPerformance.h AMProjBetaDiagnostics.m AMProjBetaDiagnostics.h AMProjPerformancePolicy.h AMProjPerformanceReport.h AMProjThreadProbe.o AMAppUpdate.m AMAppUpdate.h AMAppUpdatePolicy.h AMDeviceAuthorization.m AMDeviceAuthorization.h AMDeviceAuthorizationKey.m AMDeviceAuthorizationKey.h AMDeviceLeaseVerifier.h
	$(CC) $(CFLAGS) -DAMPROJ_ENABLE_LEGACY_862=$(LEGACY_862) -DAMPROJ_TELEMETRY=1 -DAMPROJ_CLOUD_SYNC=1 -DAMPROJ_BETA_DIAGNOSTICS=1 -DAMPROJ_DIAGNOSTIC_BUILD_ID='"$(DIAGNOSTIC_BUILD_ID)"' -o $@ AMProjExport.m AMProjExportSource.o AMProjZIPWriter.m AMProjImportArchive.m AMProjNativeImportBridge.m AMProjNativeImportBridge.S AMProjStabilityContract.S AMProjV865ProjectFlow.m AMDebugTransport.m AMCloudSync.m AMClientRelease.m AMAppUpdate.m AMDeviceAuthorization.m AMDeviceAuthorizationKey.m AMCloudPlugins.m AMEditorCustomization.m AMEditorPerformance.m AMProjCrashReporter.m AMProjBetaDiagnostics.m AMProjThreadProbe.o $(LDLIBS) -framework Security -framework WebKit -install_name @rpath/AMProjExport.dylib
	@ls -la $@

AMProjExport.dylib AMProjExportDebug.dylib AMProjExportOffline.dylib AMProjExportBeta.dylib: AMProjExportSource.o AMProjExportSource.h

clean:
	rm -f AMProjExportSource.o
	rm -f AMProjExportBeta.dylib AMProjThreadProbe.o
	rm -f AMProjExport.dylib AMProjExportOffline.dylib AMProjExportDebug.dylib AMMeowLoader.dylib AMHomeUI.dylib
