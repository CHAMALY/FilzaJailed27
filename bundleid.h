#ifndef bundleid_h
#define bundleid_h

// Bundle ID tools for Filza (iOS 27 path).
//
// Adds an entry point inside Filza that lists every installed app with its
// bundle identifier, its bundle directory and its data container, and can
// rewrite an app into an .ipa that carries a different bundle identifier
// (identifier of the app itself, of its app extensions, its watch app and
// the companion identifiers that refer to it).
//
// The .ipa is written into Filza's Documents/BundleID folder and can be
// handed to any signer (Sideloadly, ESign, AppDB). Re-signing is required
// because changing a bundle identifier invalidates the old signature.
void BIDInstallHooks(void);

#endif
