## Mobile music experience redesign

- Rebuilt the Z Music screen with a dark violet visual system, artwork-led track rows, clearer Library / Downloads / PC navigation, and improved offline-library status.
- Added a persistent mini-player above bottom navigation and a compact now-playing panel with seek and playback controls.
- Retained the existing Mobile Link streaming, desktop controls, playlist browsing, download queue, cached artwork, and offline playback paths.

# Changelog

## Unreleased

### Added
- New **mobile dashboard home** with a hero panel, search, category filters, quick-access pins, recent tools, and an adaptive tool grid for phones and tablets.
- Home customization mode that keeps the existing reorder behavior while adding pin / unpin support for favorite tools.

### Changed
- Refined the global dark theme with larger touch targets, rounded inputs, floating snack bars, adaptive page transitions, and improved chip / button styling for iOS and Android.
- Improved app-level scroll and system UI behavior to better match a polished mobile experience on both platforms.

### Fixed
- None in this source-only update; runtime verification is still required on real iOS and Android devices.

## 2.7.0+4 (2026-03-21)

### Added
- **Reminders** tab — dated reminders with early nudge notifications.
- **Clock** tab — alarms with built-in harsh tones or imported audio, repeat days, fullscreen stop UI.
- **Music** — artist play / shuffle, library shuffle & repeat, Apple Music–style now playing sheet with volume.
- **PC** tab — stream service, WoL, remote desktop (existing; grouped in nav).
- Scheduling help dialog (Android exact alarms / iOS Focus notes).
- Snooze for alarms (5 / 10 / 15 min) and reminders.
- Edit reminders in place (tap a row).

### Removed
- Unused PC **notification mirror** screen and API client (never in bottom nav; relied on a missing `notifications` port mapping).

### Fixed
- Restored a valid `.gitignore` (was accidentally overwritten).
- Android manifest patch registers `flutter_local_notifications` boot receivers so scheduled alerts can survive reboot.
- App re-schedules alarms/reminders on resume and startup.

### Notes
- Local alerts still work best when the app is not force-stopped; see in-app **Alarms & reminders** help.

## 2.6.0+3

Earlier remote features: Vault, Music, Notes, Games, YT, Send, Chat, Settings, device pairing, offline music cache.
