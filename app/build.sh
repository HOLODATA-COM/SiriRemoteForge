#!/bin/bash

# Build script for HyperVibe
# Make sure Xcode Command Line Tools are installed: xcode-select --install

set -e

echo "Building HyperVibe..."

SWIFT_FILES=(
    "main.swift"
    "Localization.swift"
    "SiriRemoteApp.swift"
    "MenuBarManager.swift"
    "UpdateManager.swift"
    "RemoteLog.swift"
    "RemoteDetector.swift"
    "RemoteInputHandler.swift"
    "GATTDiagnostics.swift"
    "NativePushToTalk.swift"
    "BuiltinMicFeeder.swift"
    "VoiceCredentials.swift"
    "VoiceAudioCapture.swift"
    "VoiceFeedbackSound.swift"
    "VoiceTranscriptionClient.swift"
    "VoiceHistory.swift"
    "VoiceTextProcessing.swift"
    "VoiceTextDelivery.swift"
    "VoiceDictationCoordinator.swift"
    "KeyboardDictationTrigger.swift"
    "VoicePipelinePresentation.swift"
    "VoicePipelineHUD.swift"
    "ThinkingOrbEngine.swift"
    "ThinkingOrbCanvasView.swift"
    "OrbDisplayLink.swift"
    "VoiceOrbHUD.swift"
    "VoiceInputSelfTest.swift"
    "RemoteEventSource.swift"
    "CursorController.swift"
    "FocusFollowsCursor.swift"
    "MediaController.swift"
    "MediaKeyInterceptor.swift"
    "TouchHandler.swift"
    "TouchSnapshot.swift"
    "TouchMonitor.swift"
    "AppWheel.swift"
    "CursorHighlighter.swift"
    "DragIndicator.swift"
    "HUDScreen.swift"
    "LayerHUD.swift"
    "StatusWidget.swift"
    "HoldAnimationGallery.swift"
    "HoldProgressHUD.swift"
    "ActionSymbolStyle.swift"
    "SystemControlState.swift"
    "ActionVisual.swift"
    # --- Settings UI (SwiftUI) ---
    "TuneSettings.swift"
    "SettingsModel.swift"
    "LaunchAtLogin.swift"
    "DeviceInfo.swift"
    "AccelCurveView.swift"
    "SettingsView.swift"
    "SettingsWindow.swift"
    "SystemReadiness.swift"
    "SetupWizard.swift"
    "RemoteView.swift"
    "DemoMode.swift"
    "ShortcutRecorder.swift"
    "LayoutView.swift"
    # --- Config engine integration (this fork) ---
    "KeyMap.swift"
    "MacActionExecutor.swift"
    "Spaces.swift"
    "WindowControl.swift"
    "Brightness.swift"
    "AppWatcher.swift"
    "ConfigStore.swift"
    "ConfigFileWatcher.swift"
    # --- SiriRemoteCore (pure engine, compiled into the binary) ---
    "../SiriRemoteCore/Sources/SiriRemoteCore/JSONC.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/Action.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/Config.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/ConfigLoader.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/ConfigWriter.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/Events.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/CircularScroll.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/HoldTiming.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/ShortcutCodec.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/MappingEngine.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/Controller.swift"
    "../SiriRemoteCore/Sources/SiriRemoteCore/Placeholder.swift"
)

# Find SDK path
SDK_PATH=$(xcrun --show-sdk-path --sdk macosx 2>/dev/null || echo "")

if [ -z "$SDK_PATH" ]; then
    echo "Error: macOS SDK not found. Please install Xcode Command Line Tools:"
    echo "  xcode-select --install"
    exit 1
fi

echo "Using SDK: $SDK_PATH"

# Keep Clang/Swift module artifacts in the ignored project cache. This also prevents `/tmp` and
# `/private/tmp` (the same directory on macOS) from being treated as two competing module caches.
MODULE_CACHE="$PWD/.build/module-cache"
mkdir -p "$MODULE_CACHE"

# The updater is a pinned binary framework because this project is compiled directly with swiftc
# rather than an Xcode project. prepare_sparkle.sh verifies the upstream archive before caching it.
SPARKLE_ROOT="$(./prepare_sparkle.sh)"

# Detect architecture
ARCH=$(uname -m)
if [ "$ARCH" == "arm64" ]; then
    TARGET="arm64-apple-macosx13.0"
else
    TARGET="x86_64-apple-macosx13.0"
fi

echo "Building for: $TARGET"

# Compile the narrow login-keychain compatibility bridge once for both executables. Its source
# scopes the deprecated declarations precisely; -Werror remains enabled for every other warning.
clang -c -O2 -Wall -Wextra -Werror \
    -isysroot "$SDK_PATH" \
    -mmacosx-version-min=13.0 \
    CredentialKeychainBridge.c \
    -o CredentialKeychainBridge.o

# Build the credential broker as a deterministic, version-stable executable. Its CDHash owns the
# login-keychain ACL, so ordinary HyperVibe UI changes must not alter this binary. The fixed output
# and module names plus fixed XPC Info.plist make ld's Mach-O UUID reproducible across builds.
swiftc \
    -O \
    -whole-module-optimization \
    -parse-as-library \
    -module-name HyperVibeCredentialBroker \
    -module-cache-path "$MODULE_CACHE" \
    -sdk "$SDK_PATH" \
    -target "$TARGET" \
    -o HyperVibeCredentialBroker \
    CredentialBroker/main.swift \
    CredentialKeychainBridge.o \
    -import-objc-header CredentialBroker/BridgingHeader.h \
    -framework Foundation \
    -framework LocalAuthentication \
    -framework Security

# C ring writer for the built-in-mic fallback (Phase 2b). Compiled by clang and linked
# into the Swift binary: C owns the C11 atomics of the shared-memory ABI (see
# mic/router/SiriRemoteMicRingWriter.c for the pattern this follows).
clang -c -O2 -Wall -Wextra -Werror \
    -isysroot "$SDK_PATH" \
    -mmacosx-version-min=13.0 \
    BuiltinMicRingWriter.c \
    -o BuiltinMicRingWriter.o

# Build
swiftc \
    -O \
    -whole-module-optimization \
    -module-cache-path "$MODULE_CACHE" \
    -sdk "$SDK_PATH" \
    -target "$TARGET" \
    -o HyperVibe \
    "${SWIFT_FILES[@]}" \
    BuiltinMicRingWriter.o \
    -import-objc-header SiriRemote-Bridging-Header.h \
    -F "$SPARKLE_ROOT" \
    -framework Sparkle \
    -Xlinker -rpath \
    -Xlinker '@executable_path/../Frameworks' \
    -F /System/Library/PrivateFrameworks \
    -framework IOKit \
    -framework CoreGraphics \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework AVFoundation \
    -framework Security \
    -framework Carbon \
    -framework AppKit \
    -framework CoreBluetooth \
    -framework SwiftUI \
    -framework MultitouchSupport

if [ $? -eq 0 ]; then
    echo ""
    echo "✓ Build successful!"
    echo ""
    echo "To create a proper macOS app bundle, run:"
    echo "  ./create_app_bundle.sh"
    echo ""
    echo "Or run directly with:"
    echo "  ./HyperVibe"
else
    echo ""
    echo "✗ Build failed!"
    exit 1
fi
