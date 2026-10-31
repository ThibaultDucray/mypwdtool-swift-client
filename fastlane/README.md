fastlane documentation
----

# Installation

Make sure you have the latest version of the Xcode command line tools installed:

```sh
xcode-select --install
```

For _fastlane_ installation instructions, see [Installing _fastlane_](https://docs.fastlane.tools/#installing-fastlane)

# Available Actions

## iOS

### ios deliver_metadata

```sh
[bundle exec] fastlane ios deliver_metadata
```

Upload App Store Connect text metadata (description, keywords, promotional text) for every locale under fastlane/metadata/, for both the iOS and macOS platforms of the app (same app record, same bundle ID) — does NOT touch screenshots, builds, or pricing. See fastlane/README.md for one-time API key setup.

----

This README.md is auto-generated and will be re-generated every time [_fastlane_](https://fastlane.tools) is run.

More information about _fastlane_ can be found on [fastlane.tools](https://fastlane.tools).

The documentation of _fastlane_ can be found on [docs.fastlane.tools](https://docs.fastlane.tools).
