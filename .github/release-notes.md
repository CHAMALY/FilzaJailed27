Filza 5.0.1 with the iOS 27 Terminus sandbox escape and a new **Bundle ID** tool.

Tap the **ID** bubble inside Filza (or the **Bundle ID** button on the Apps screen):

- every installed app is listed with its bundle identifier, bundle path and data container
- **Copy bundle ID** puts the current identifier on the clipboard
- **Change bundle ID…** repackages the app into `Documents/BundleID/<new id>-<App>.ipa`, with the new identifier applied to the app, its extensions, its watch app and the companion keys pointing at it
- the finished .ipa is offered through the share sheet, so it goes straight to Sideloadly / ESign / AppDB

Changing an identifier invalidates the old signature, so the produced .ipa is unsigned:
sign it with any signer and it installs next to the original app (the installed app is
never modified). Free-space note: the app bundle is copied, so keep room for it.

Requires iOS 27.0–27.2.1 on a supported device (A13–A20 Pro) and a signed install.
