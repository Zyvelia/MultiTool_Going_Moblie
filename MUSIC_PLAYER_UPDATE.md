# Music player update

## What's changed

- Reworked the now-playing area into an artwork-first player panel with a soft theme-aware gradient, larger cover art, clearer track/album labels, seek timeline, and a prominent play/pause control.
- Refined library and offline-download rows with rounded surfaces, larger artwork thumbnails, clearer metadata, and saved-state indicators.
- Added a **Download entire library** action that always requests the full desktop music catalog (`q=''`, `view='songs'`, no group), regardless of the active search, artist/album/folder view, or loaded page.
- Kept the existing filtered-download action for the current search or selection.
- Bulk downloads are deliberately sequential (one active audio transfer) to limit device, network, and desktop-server load. Existing saved tracks are skipped, pagination continues until the complete catalog is processed, and cancellation is supported.
- Reuses the existing Mobile Link artwork endpoint and local cache. The desktop endpoint reads the embedded front-cover tag, converts it to a bounded JPEG thumbnail, and the phone saves that cover beside the downloaded audio and metadata. No separate artwork-fetching system was introduced.

## Notes

- Existing playback, pairing, Tailscale/LAN transport, playlist actions, and offline-cache formats were left in place.
- The bulk operation downloads all tracks in the desktop music library, not only the currently visible page.
- Device storage remains the limiting factor. A download can be cancelled; already completed tracks remain saved.
- Flutter/Dart tooling was not available in the editing environment, so a Flutter build/test run could not be performed here. Static source checks and the desktop artwork contract test passed.

## Visual refresh — December 2026
- Reworked the music area into a deep navy / teal visual system with brighter mint accents, layered gradients, and more consistent contrast.
- Updated library and offline surfaces, browse chips, action buttons, mini-player, and full-screen Now Playing backdrop.
- Preserved existing playback, queue, offline cache, playlists, Mobile Link, and iOS background audio integrations.
