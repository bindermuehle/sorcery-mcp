# Sorcery Scanner

A Mac app that recognises Sorcery: Contested Realm cards with a camera and collects them in a list, and an iPhone app that tells you whether you have enough of a card ([below](#iphone-app-sorcery-check)). You can copy the list as text (`3 Blink` lines, for a deck site or any app that imports deck lists) or, with [sorcery-mcp](../README.md) installed, add it to your collection.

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

For a release that opens on other Macs without a warning, sign it with an Apple Developer account's Developer ID certificate and let Apple notarize it:

```
xcrun notarytool store-credentials sorcery   # once: Apple ID, team ID, app-specific password
SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=sorcery ./build-app.sh --universal
```

This writes `Sorcery-Scanner.zip` for the GitHub release, with the bundle identifier `io.github.bindermuehle.sorceryscanner` (`BUNDLE_ID=…` for another).

Nothing has to be downloaded: the fingerprints of all cards and the official card database (`index/cards.json`: official slugs, type, rarity, printings) are in `index/` and go into the app.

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
| F | the last scanned copy is a foil (press again: normal) |
| 1, 2, 3 | when the scanner is unsure, add one of its three guesses |
| ⌘Z | undo the last change to the list |

The − and + in each line of the list fix a count; "Foil"/"Normal" switches the whole line.

Foils: the camera can't tell a foil from a normal copy. Mark them by hand: F for the last scanned copy, or turn on "Scanning foils" for a batch of foils. Foil copies are separate lines, `2 Blink (Foil)` as text. sorcery-db books the foil printing for them; sorcery-mcp has no finishes and counts them as copies of the card. The list is saved after every change and is still there after quitting.

When the list is complete:

- **Copy as text** copies `N Name` lines, ready to paste.
- **Add to library** (only with sorcery-mcp installed) adds the whole list to the chosen layer (owned, ordered, …) and empties the list.
- **Clear…** empties the list.

## iPhone app: Sorcery Check

Point the iPhone at a card and it tells you whether your collection has enough of it: "Need 1 more for Archimago", "Enough: you have 4, a deck takes 4", or "You don't have this card", with your copies per layer, the decks and lists that contain the card, the copy limit and the price. It recognises cards with the same code as the Mac app and works offline.

It needs [sorcery-mcp](../README.md): after every change, sorcery-mcp, sorcery-entry and this scanner's "Add to library" write a copy of the collection to `iCloud Drive/Sorcery/sorcery-collection.db`, and the app reads that copy. (`SORCERY_EXPORT=off` turns the copy off; `SORCERY_EXPORT=/some/path.db` writes it elsewhere.)

Install on your own iPhone (a free Apple ID is enough; the app then runs for 7 days and is reinstalled from Xcode with one click):

1. Open `scanner/iOS/SorceryCheck.xcodeproj` in Xcode.
2. Xcode → Settings → Accounts: sign in with your Apple ID.
3. Create `scanner/iOS/Signing.local.xcconfig` with your Apple team and a bundle identifier of your own (the default, `io.github.bindermuehle.sorcerycheck`, belongs to the team that publishes the app on TestFlight):
   ```
   DEVELOPMENT_TEAM = ABCDE12345
   PRODUCT_BUNDLE_IDENTIFIER = com.yourname.sorcery-check
   ```
   Your team ID is the `OU` in this command's output (after you have run any app from Xcode once; a paid account also shows it at developer.apple.com → Membership):
   ```
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```
   Git ignores this file, so the project stays unchanged. Don't set the team in Signing & Capabilities instead: Xcode would write it into the project.
4. Connect the iPhone by cable once and allow developer mode: Settings → Privacy & Security → Developer Mode (it appears after the first connection), then restart the phone.
5. Choose the iPhone as run destination and press Run (⌘R). The first time, trust the developer on the phone: Settings → General → VPN & Device Management.

In the app, tap "Sorcery folder" once and choose `iCloud Drive → Sorcery` (the folder, not the file inside: the app also writes to it). The app reads the collection again every time you open it; the top bar shows how old it is. Without network it uses the last copy.

The last recognised card stays on screen after you take it away. If the app is unsure, tap the right one of its three guesses. "✦ Scanning foils" marks new scans as foil; in the list, swipe a line to the right to switch it between foil and normal.

Every recognised card also goes on a list ("Scanned" in the top bar), with what the collection says about it. The same card counts again only after it was out of view for a moment; − and + fix counts. From the list:

- **Share** or **Copy** gives `N Name` lines.
- **Add to collection…** sends the cards to the Mac, for a layer you choose (owned, ordered, …), optionally only the cards you need (ones you don't have, or that a deck still misses). On the Mac, sorcery-mcp imports and then deletes them within 20 seconds while Claude is open, and so does sorcery-entry while it runs; until then the phone counts the lists still in the Inbox as part of the collection, in the layer they were sent for. Otherwise ask Claude to import your phone scans. The sent cards leave the phone's list.

## How it recognises cards

1. Apple's Vision framework finds the card's outline; Core Image straightens it.
2. Vision computes a fingerprint of the image and compares it with the fingerprints of all ~1700 card artworks.
3. If the two closest cards are too alike, it reads the card title with text recognition, and the title decides.
4. If it is still unsure, nothing is added; it shows its three best guesses.

On 2000 synthetic test photos: 84–87% recognised, 0 wrong, the rest unsure. Real photos have glare, sleeves and print differences, so expect somewhat less.

## Icon

`icon/draw.swift` draws the icon of both apps (`swift icon/draw.swift icon/icon-1024.png`); `build-app.sh` makes the Mac icon from it, the iPhone app has a copy in its asset catalog.

## Collections

Both apps can use sorcery-mcp, sorcery-db (through its existing API: collection export and booking), or any collection app that offers a small web interface. Choose it in the app (Mac: "Change…" next to "Collection"; iPhone: the gear). The interface and how to add more kinds of collections: [COLLECTIONS.md](COLLECTIONS.md).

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
