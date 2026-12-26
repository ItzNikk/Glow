# Glow for iOS

A native SwiftUI YouTube and YouTube Music client for iPhone and iPad, with zero Google account required, no ads, and an on-device recommendation engine that keeps your data strictly on your phone.

Built with Apple's native frameworks (`SwiftUI`, `AVFoundation`, `AVKit`, `MediaPlayer`, `NaturalLanguage`, `FoundationModels`, and `Compression`) and no third-party Swift dependencies.

> **Credit & Attribution:** Glow for iOS is an independent iOS client inspired by and adapted from **[Flow](https://github.com/Flow-Tube/Flow)** (originally built for Android under GPL-3.0). All credit for the original Flow project, its architecture, and its recommendation concepts belongs to Flow's author and contributors.

---

## Features

### Video & Audio Playback
- **Adaptive native playback (`AVPlayer`)** supporting HLS (1080p+), progressive MP4, and M4A/AAC audio streams via a direct InnerTube client ladder.
- **Compact in-video settings menu** with dedicated subpages for Quality, Playback Speed, Captions, Audio Track (`Original` and dubbed languages), Lock Screen touch guard, and More.
- **Floating draggable mini player** with live video preview, play/pause, close, thin red progress indicator, corner snapping, and edge-tucking (swipe into either edge to collapse into a side handle without ending playback).
- **Optional Picture in Picture on exit** with seamless in-app restoration, plus AirPlay support.
- **Optional Continue Playing** — choose between *Ask to Resume*, *Always Resume*, or *Start from Beginning*.
- **Full-screen Shorts player** with edge swipe-back gesture, top-left back button, double-tap like, mute, manual refresh, taste- and subscription-aware feeds, and a three-dot action menu (Watch later, Open in Full Player, Save, Add to Playlist, Open Channel, Download, Share, Not Interested, Don't Recommend Channel).
- **Offline downloads** for video and audio-only playback, including stored SponsorBlock segments.

### Privacy, Profiles & Data Control
- **No account, no ads, no tracking** — watch history, favorites, subscriptions, Watch later, custom playlists, and bookmarked Shorts are stored locally.
- **Multiple local profiles** with isolated history, subscriptions, playlists, searches, notifications, and recommendation weights.
- **Incognito mode** that pauses history, search logging, and taste learning while serving neutral feeds.
- **Google Takeout `.zip` import** in one step using a pure Swift ZIP reader (`Compression`) — imports subscriptions, full watch history, search history, and playlists, plus NewPipe subscriptions and JSON backups.
- **Face ID app lock** for local library privacy.

### On-Device Intelligence & Integrations
- **GlowNeuro recommendation engine** (adapted from Flow's scoring model) — balances topic relevance, channel affinity, completion ratios, freshness, and exploration, with full **manual taste customization** (add or boost interests, adjust topic sliders, mute topics, tune channel affinities, unblock hidden channels).
- **Full-context video assistant (`Ask`)** in a solid chat panel with multi-turn Q&A and clickable inline timestamps that jump playback directly. Uses Apple `FoundationModels` when available, with a timestamp-aware `NaturalLanguage` fallback.
- **SponsorBlock**, **DeArrow**, **Return YouTube Dislike**, and **LRCLIB** synced lyrics.
- **Local upload notifications** via `BGAppRefreshTask` and `UserNotifications`.

### Design
- **iOS 18.0+** (iPadOS supported) with native **iOS 26+ Liquid Glass** navigation and floating controls where available, and clean flat surfaces for content.
- Single-tap **Home** to scroll to the top; double-tap **Home** to refresh.
- Auto-focused **Search** keyboard, swipe-back gestures throughout, and red default accent with selectable themes.

---

## Requirements

- **Device:** iOS 18.0 or later (Liquid Glass activates automatically on iOS 26+; Apple Intelligence summarization requires a supported device with `FoundationModels` enabled).
- **Build:** macOS with Xcode 26+ (or Xcode 27+) and `xcodegen`. No CocoaPods or Swift Package Manager dependencies.

---

## Installation (Unsigned IPA via Sideloadly)

Unsigned Release `.ipa` builds are produced automatically on every push by **Codemagic** (`codemagic.yaml`, `mac_mini_m2`) and **GitHub Actions** (`.github/workflows/ios.yml`, `macos-15`):

1. Download the latest `Glow-iOS-1.0.<build>-<sha>.ipa` from **Releases** or **Codemagic Artifacts** (verify SHA-256 against `checksums.txt`).
2. Drag the `.ipa` into **Sideloadly**, enter your Apple ID, and click **Start**.
3. On iPhone: open **Settings → General → VPN & Device Management**, trust your certificate, and enable **Developer Mode** (Settings → Privacy & Security) if prompted.

---

## Building Locally

```bash
cd ios
brew install xcodegen
xcodegen generate
open Glow.xcodeproj
```

Select the **Glow** scheme, configure your signing team under *Signing & Capabilities*, and run on your device or Simulator.

---

## Credits

- **[Flow](https://github.com/Flow-Tube/Flow)** — Original Android project and architecture that inspired Glow for iOS. All credit for the original Flow project belongs to its author and contributors.
- **[SponsorBlock](https://sponsor.ajay.app/)** — Community-submitted sponsor segment skipping.
- **[DeArrow](https://dearrow.ajay.app/)** — Crowdsourced titles and thumbnails.
- **[Return YouTube Dislike](https://returnyoutubedislike.com/)** — Dislike count estimates.
- **[LRCLIB](https://lrclib.net/)** — Synced lyrics database.

---

## License

Licensed under the **GNU General Public License v3.0 (GPL-3.0)**.
