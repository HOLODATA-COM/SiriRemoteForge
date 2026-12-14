# HyperVibe 0.2.0-beta.11

This macOS update fixes a case where a paired Siri Remote could move the pointer while its buttons never lit up in Demo Remote or triggered their mappings. A user reported this on macOS 27.2.1 with a third-generation USB-C Siri Remote, after granting Input Monitoring.

## What changed since beta.10

- HyperVibe discovers HID devices and opens each recognized remote interface separately. An unsupported interface can no longer stop startup for every button or prevent detection of a remote connected later.
- The connection indicator now updates after a remote interface opens successfully. If opening an interface fails, the diagnostic log identifies its product, usage and IOKit error code. This makes a device failure distinguishable from a missing Input Monitoring grant.
- The button handler still tries shared access when exclusive access fails. Play/Pause and other mapped buttons can use the interfaces that open successfully.

## Updating from beta.10

On an existing beta installation, open the HyperVibe menu and choose **Check for Updates…**. This is an App-only fix. Existing microphone services can stay installed.

For a manual update, download `HyperVibe-0.2.0-beta.11-macOS-arm64.zip`. For a first installation with microphone support, use `HyperVibe-Full-Setup-0.2.0-beta.11-arm64.pkg`. The legacy Full Setup ZIP is also available. Requires Apple silicon and macOS 13 or later. Public App bundles are ad-hoc signed. The Installer is unsigned and the downloads are unnotarized.

## Checking the fix

Open **Demo Remote** from the menu bar and press a physical button that has a mapping. Its on-screen counterpart should light up while held, and the configured action should work. Automated tests replay the reported interface error, normal button mappings and reconnection. Confirmation from the original reporter is pending.
