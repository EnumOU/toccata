<img src="Toccata/Assets.xcassets/AppIcon.appiconset/mac-128@1x.png" width="72" height="72" alt="">

# Toccata

Toccata is a native music player for [Jellyfin](https://jellyfin.org/) on iPhone, iPad and Mac, with a CarPlay interface on iPhone. Browse a local copy of your library, play a file from your device or download albums to listen offline.

[Download for Mac](https://enum.ee/apps.html#toccata) · [Release notes](https://github.com/EnumOU/toccata/releases)

## Start listening

Open **Jellyfin Account** in Settings and enter your server address, including any port and base path. Use a password or Quick Connect. Toccata assumes HTTPS unless you specify a scheme. The app stores the session in Keychain and checks the server identity before switching to an alternate address.

To try the player without a server, choose **Open Local File** on Home while signed out or in **Settings → Playback**.

- Browse synced artists, albums and playlists. Pull down on Home to refresh on iPhone or iPad. Use the refresh button on Mac.
- Open the player from the song thumbnail. Use **Up Next** to reorder the queue. Open **Playback Path** to inspect how a track is playing.
- Follow synchronized lyrics, tap a line to seek, or use translation on supported devices.
- Manage downloads and streaming preferences for different network connections.

## Help and feedback

[Get help](https://enum.ee/support.html?app=toccata) · [Send feedback privately](https://enum.ee/feedback.html?app=toccata) · [Support our work](https://enum.ee/contribute.html)

You can also send feedback in Settings. Leave out passwords, recovery phrases and other sensitive information.

## Build from source

Use Xcode 27 on macOS with the corresponding SDKs. Toccata targets iOS, iPadOS and macOS 26 or later.

1. Open [Toccata.xcodeproj](Toccata.xcodeproj). Xcode resolves the local [ToccataCore](ToccataCore) package and the pinned [Sparkle](https://github.com/sparkle-project/Sparkle) dependency for Mac updates.
2. Select the **Toccata** scheme and an iPhone or iPad simulator or **My Mac**. Build and run. The Mac updater stays inactive unless both a valid feed URL and verification key are configured.
3. For your own device, choose a signing team and set a unique `TOCCATA_APP_ID` in [Shared.xcconfig](Config/Shared.xcconfig). The widget identifier follows the app ID. The shared widget container, Siri and CarPlay require matching capabilities and provisioning for your team.

The following commands run the offline tests and build both platforms without signing.

```sh
swift test --package-path ToccataCore --no-parallel
xcodebuild -project Toccata.xcodeproj -scheme Toccata \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Toccata.xcodeproj -scheme Toccata \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

## Source guide

[Toccata](Toccata) contains the SwiftUI app, player views and system integrations. [ToccataCore](ToccataCore) handles the Jellyfin client, playback, offline storage, synchronization and queue state. [ToccataWidget](ToccataWidget) contains the Now Playing widget. [ToccataUITests](ToccataUITests) covers navigation.

The core tests generate audio signals locally and use a metadata-only sample library. The repository includes no recordings or album cover images.

## License

The code and documentation use the [MIT license](LICENSE). Toccata’s icons have [separate artwork terms](ARTWORK.md). Sparkle is a dependency with its [own license](https://github.com/sparkle-project/Sparkle/blob/2.11.1/LICENSE).
