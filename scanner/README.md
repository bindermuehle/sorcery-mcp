# Sorcery Scanner

A Mac app that recognises Sorcery: Contested Realm cards with a camera and collects them in a list. You can copy the list as text (`3 Blink` lines, for a deck site or any app that imports deck lists) or, with [sorcery-mcp](../README.md) installed, add it to your collection.

It works best with an iPhone as the camera (Continuity Camera). The Mac's built-in camera also works.

## Requirements

- macOS 14 (Sonoma) or later, Apple Silicon or Intel
- To build it yourself: Xcode, or just the command line tools (`xcode-select --install`)

## Install

### Option 1: download

Download `Sorcery-Scanner.zip` from the [latest release](https://github.com/bindermuehle/sorcery-mcp/releases/latest), unzip it, and move `Sorcery Scanner.app` wherever you like.

The app is not signed with an Apple Developer ID, so macOS blocks it the first time ("Apple could not verify …"). Either:

- open it once, then go to System Settings → Privacy & Security and click "Open Anyway", or
- run this once in Terminal, in the folder with the app:
  ```
  xattr -dr com.apple.quarantine "Sorcery Scanner.app"
  ```

### Option 2: build from source

```
git clone https://github.com/bindermuehle/sorcery-mcp
cd sorcery-mcp/scanner
./build-app.sh
open "Sorcery Scanner.app"
```

`build-app.sh` builds for your Mac; `./build-app.sh --universal` builds for Apple Silicon and Intel. An app you build yourself is not blocked by macOS.

Nothing has to be downloaded: the fingerprints of all cards are in `index/` and go into the app.

## First start

- macOS asks for camera access: allow it. If you said no, allow it later in System Settings → Privacy & Security → Camera.
- To use the iPhone: same Apple ID on Mac and iPhone, Wi-Fi and Bluetooth on, iPhone close to the Mac and held still (a stand helps). It then appears in the Camera menu at the top of the window.

## Scanning

1. Put **one card on a white surface**, e.g. a sheet of paper. Sorcery cards have dark borders, which get lost on dark surfaces. The card should fill about half the picture.
2. A yellow outline shows the card was found; it turns green when the card is recognised. With "Add to the list automatically" on, the card goes on the list after three frames agree.
3. Take the card away, put the next one down. The same card is added again only after no card was in view for 1.5 seconds, so a card isn't counted twice while you move it. For several copies of one card, scan it once and press ↑ for each further copy.

Keys:

| Key | Does |
|---|---|
| Space | add the shown card to the list |
| ↑ / ↓ (or + / −) | one more / one less of the last scanned card, for several copies of a card |
| 1, 2, 3 | when the scanner is unsure, add one of its three guesses |
| ⌘Z | undo the last change to the list |

The − and + in each line of the list fix a count. The list is saved after every change and is still there after quitting.

When the list is complete:

- **Copy as text** copies `N Name` lines, ready to paste.
- **Add to library** (only with sorcery-mcp installed) adds the whole list to the chosen layer (owned, ordered, …) and empties the list.
- **Clear…** empties the list.

## How it recognises cards

1. Apple's Vision framework finds the card's outline; Core Image straightens it.
2. Vision computes a fingerprint of the image and compares it with the fingerprints of all ~1700 card artworks.
3. If the two closest cards are too alike, it reads the card title with text recognition, and the title decides.
4. If it is still unsure, nothing is added; it shows its three best guesses.

On 2000 synthetic test photos: 84–87% recognised, 0 wrong, the rest unsure. Real photos have glare, sleeves and print differences, so expect somewhat less.

## Command line

The app's program also has commands (`scan="Sorcery Scanner.app/Contents/MacOS/sorcery-scan"`):

| Command | Does |
|---|---|
| `"$scan" match photo.jpg` | recognise the card in a photo |
| `"$scan" fetch` | download the card list and reference images (~1700 files, ~180 MB) from the official card API and its public Google Drive folder |
| `"$scan" index index` | rebuild the fingerprints from the reference images and save them to `index/` |
| `"$scan" selftest 400` | accuracy on 400 synthetic photos (needs the reference images) |

When new cards come out, run `fetch`, then `index index` in this folder, rebuild the app and commit `index/`.

With the reference images downloaded, the window also shows a picture of the recognised card.

Data is stored in `~/Library/Application Support/sorcery-mcp/` (scan list; after `fetch`/`index` also the card list, images and an index that takes precedence over the one in the app).

## Troubleshooting

- **`open` does nothing:** an old copy may still be running without a window. Quit it from the Dock (right-click → Quit) and open the app again.
- **No iPhone in the Camera menu:** see "First start"; also check that Continuity Camera is on in the iPhone's Settings → General → AirPlay & Continuity (AirPlay & Handoff on older iOS).
- **The outline doesn't sit on the card's edges:** use a white surface and avoid strong reflections on the card.
