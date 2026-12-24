# Packaging

Follow the [build instructions](../README.md#build-and-run). Use a fresh checkout to avoid stale build products. XcodeGen sets macOS 14, manual ad hoc signing and hardened runtime. The helper ships inside Contents/Helpers. From the repository root after building:

```sh
app=build/DD/Build/Products/Release/ShadowNotes.app
codesign --verify --deep --strict --verbose=2 "$app"
spctl --assess --type execute --verbose=4 "$app"
ditto -c -k --keepParent "$app" build/ShadowNotes.zip
shasum -a 256 build/ShadowNotes.zip
```

Ad hoc builds are for local evaluation. For public distribution, obtain authorization, use Developer ID signing for the embedded helper and app with hardened runtime and timestamps, submit the packaged build with notarytool, check the result, staple and validate the ticket, repackage, then repeat signature, Gatekeeper and clean Mac checks. See [Apple’s notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
