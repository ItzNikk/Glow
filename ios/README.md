# Glow for iOS

Glow is a native SwiftUI video and music client for iPhone and iPad, built with zero third-party Swift dependencies on top of Apple's own frameworks (`AVFoundation`, `AVKit`, `SwiftUI`, `MediaPlayer`, `NaturalLanguage`, `FoundationModels`, and `Compression`).

No Google account is required, no ads are served, and all history, subscriptions, profiles, playlists, and recommendation weights remain on your device.

> **Attribution:** Glow for iOS is an independent iOS port built from the design, client architecture, and recommendation concepts of **[Flow](https://github.com/Flow-Tube/Flow)** (originally created for Android under GPL-3.0). All credit for the original Flow project belongs to its author and contributors.

---

## Key Features

### Playback & Video Experience
- **Native `AVPlayer` playback** supporting adaptive HLS (1080p+), progressive MP4, and M4A/AAC audio streams via a direct InnerTube client ladder.
- **Compact in-video settings sheet** with dedicated subpages for Quality, Playback Speed, Captions (`.legible`), Audio Tracks (`Original` and dubbed languages via `AVMediaSelectionGroup` + adaptive M4A metadata), Lock Screen touch guard, and More.
- **Floating draggable mini player** with live video preview, play/pause, close, thin progress indicator, corner snapping, and edge-tucking (swipe into the left or right edge to collapse into a side handle without interrupting playback).
- **Optional Picture in Picture on exit** with automatic in-app restoration when returning from system PiP, plus AirPlay support.
- **Optional Continue Playing** with three modes: *Ask to Resume*, *Always Resume*, or *Start from Beginning*.
- **Full-screen vertical Shorts player** with edge swipe-back gesture, top-left back button, double-tap like, mute, manual refresh, and a three-dot action menu (Watch later, Open in Full Player, Save, Add to Playlist, Open Channel, Download, Share, Not Interested, Don't Recommend Channel).
- **Offline downloads** for both video and audio-only playback, including stored SponsorBlock segments.

### Privacy, Profiles & Data Control
- **Zero-account local library** for watch history, favorites, subscriptions, Watch later, custom playlists, and bookmarked Shorts.
- **Multiple local profiles** with isolated history, subscriptions, playlists, searches, notifications, and taste weights.
- **Incognito mode** that pauses watch history, search history, and taste learning while serving neutral feeds.
- **One-step Google Takeout import** (`.zip`) using a pure Swift ZIP reader (`Compression`), supporting subscriptions, full watch history, search history, and playlists, plus NewPipe subscriptions and JSON backups.
- **Face ID app lock** for protecting local library data.

### On-Device Intelligence & Community Integrations
- **GlowNeuro recommendation engine** ported from Flow's scoring model, combining topic relevance, channel affinity, completion ratios, freshness, and exploration—with full **manual taste customization** (add/boost topics, tune weights with sliders, mute topics, manage channel affinities, unblock hidden channels).
- **Full-context AI video assistant (`Ask`)** presented as a solid chat panel with multi-turn Q&A and clickable inline timestamps that seek playback directly. Uses Apple `FoundationModels` when available with a timestamp-aware `NaturalLanguage` fallback.
- **SponsorBlock** (SHA-256 prefix privacy lookup, per-category actions), **DeArrow** titles/thumbnails, **Return YouTube Dislike**, and **LRCLIB** synced lyrics.
- **Local upload notifications** via `BGAppRefreshTask` and `UserNotifications`.

### Native iOS Design
- Built for **iOS 26.0+** with native **iOS 26+ Liquid Glass** navigation and floating controls where available, and clean flat surfaces for content.
- Single-tap **Home** to scroll to the top; double-tap **Home** to scroll to the top and refresh.
- Keyboard auto-focus on **Search**, and swipe-back gestures throughout the app.

---

## Requirements

- **Runtime:** iOS 26.0 or later (iPadOS supported). Liquid Glass chrome activates automatically on iOS 26+. Apple Intelligence summarization requires a supported device with `FoundationModels` enabled.
- **Build:** macOS with Xcode 26+ (or Xcode 27+), `xcodegen`. No CocoaPods or Swift Package Manager dependencies.

---

## Building & Installing (Unsigned IPA via Sideloadly)

### Option 1: Automated CI Build (Recommended)

Both **Codemagic** (`codemagic.yaml`, `mac_mini_m2`) and **GitHub Actions** (`.github/workflows/ios.yml`, `macos-15`) are configured to generate unsigned Release `.ipa` files automatically on push:

1. Push to `feat/ios-liquid-glass` or `main`.
2. Download `Glow-iOS-1.0.<build>-<sha>.ipa` from **GitHub Releases** or **Codemagic Artifacts** (verify SHA-256 against `checksums.txt`).
3. Open **Sideloadly**, drag the `.ipa` into the window, sign in with your Apple ID, and click **Start**.
4. On iPhone: open **Settings → General → VPN & Device Management**, trust your developer certificate, and enable **Developer Mode** (Settings → Privacy & Security) if prompted.

### Option 2: Build Locally on macOS

```bash
cd ios
brew install xcodegen
xcodegen generate
open Glow.xcodeproj
```

Select the **Glow** scheme, choose your signing team under *Signing & Capabilities*, and run on your device or Simulator.

---

## Project Structure

```text
ios/
├── project.yml                  # XcodeGen project specification
└── Glow/
    ├── GlowApp.swift            # App entry point & audio session setup
    ├── Info.plist               # Background modes, Face ID & BGTask IDs
    ├── Assets.xcassets/         # App icon & accent color
    ├── Core/                    # Models, LocalStore, Theme, Formatters, Takeout ZIP importer
    ├── Engine/                  # GlowFeedEngine, GlowNeuroEngine, HomeFeedCache, Summarizer, Notifications
    ├── Networking/              # InnerTubeService, Parsers, ClientConfig, ImageLoader, SponsorBlock, DeArrow, RYD, Lyrics
    ├── Player/                  # GlowPlayerManager, VideoSurfaceView (PiP & AirPlay), DownloadManager
    └── Views/                   # SwiftUI screens (Home, Shorts, Music, You/Library, Search, Player, Settings)
```

---

## Credits & License

Glow for iOS is licensed under the **GNU General Public License v3.0 (GPL-3.0)**.

- **[Flow](https://github.com/Flow-Tube/Flow)** — Original Android application, architecture, InnerTube client strategy, and `FlowNeuroEngine` recommendation concepts. All credit for the original Flow project belongs to its author and contributors.
- **[SponsorBlock](https://sponsor.ajay.app/)** — Community-submitted sponsor segment skipping.
- **[DeArrow](https://dearrow.ajay.app/)** — Crowdsourced titles and thumbnails.
- **[Return YouTube Dislike](https://returnyoutubedislike.com/)** — Dislike count estimates.
- **[LRCLIB](https://lrclib.net/)** — Synced lyrics database.
