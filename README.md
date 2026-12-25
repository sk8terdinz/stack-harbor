# Stack Harbor

A calm stacking game for phone and desktop. Tap to drop the container from the swinging crane, stack ten to send the ship out, and spend coins on new harbors and container skins.

Play: https://sk8terdinz.github.io/stack-harbor/

## Install on a phone

- Android (Chrome): open the link and press **Install app** on the title screen.
- iPhone (Safari): open the link, tap **Share**, then **Add to Home Screen**.

The game works offline after it has been opened once.

## Controls

- Tap, click, or press Space to drop.
- M toggles sound.

## Files

- `index.html`: the whole game (canvas drawing, synthesised sound, shop).
- `manifest.webmanifest`, `sw.js`, `icons/`: install and offline support.

When a cached file changes, bump `VERSION` in `sw.js` so installed copies update.
