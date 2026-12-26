# GymMane on iOS

Based on GymMane by InlitX, imported from
[InlitX/GymMane](https://github.com/InlitX/GymMane) at `782a996` (2.9.0).
iOS 15 or later. Live Activities need iOS 16.2.

## Build

On a Mac with Xcode and Flutter 3.41.9:

```bash
flutter config --enable-swift-package-manager
flutter pub get
open ios/Runner.xcworkspace   # set your team on Runner and GymManeWidgets
flutter run --release
```

To sign with your own account, change the bundle id `com.gymmane.app` (and
`com.gymmane.app.widgets`) and the App Group `group.com.gymmane.app`. The group
is also written in both `.entitlements` files, `DeviceBridge.swift`, the widget
sources and `home_widget_bridge.dart`.

Without a Mac, run the **Build iOS** workflow on GitHub Actions. It produces an
unsigned IPA to re-sign and sideload.

## Different from Android

| Feature | On iOS |
|---|---|
| Heart rate monitor | Any strap with the standard Bluetooth profile, also with the screen locked |
| Automatic backups and folder sync | A folder picked in Files, including iCloud Drive. Runs while the app is open or as it closes |
| Recovery timers | Notifications only, no Live Activity |
| Live Activity | Shows the workout, without buttons |
| NFC tag | Missing: iOS doesn't open custom `gymmane://` links from a tag in the background |
| Direct Instagram Story button | Missing: needs a Meta app id. The share sheet works |
| Wear OS, LibrePods, quick settings tiles, notification sound picker | Android only |
