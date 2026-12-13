# Collections for the scanner apps

The Mac scanner and the iPhone app (Sorcery Check) can work with different collections. Choose one in the app: on the Mac with "Change…" next to "Collection" in the side panel, on the iPhone with the gear in the top bar.

| Kind | Mac scanner | iPhone app |
|---|---|---|
| sorcery-mcp | Reads and writes the sorcery-mcp database on the Mac | Reads sorcery-mcp's copy in `iCloud Drive/Sorcery`; added cards go to `Sorcery/Inbox`; sorcery-mcp (while Claude runs) and sorcery-entry import them within 20 seconds |
| sorcery-db | Downloads its collection export; books per printing | Same, live, with the last download kept for offline use |
| Web service | Asks and adds over HTTP | Asks and adds over HTTP, live (the phone must reach the service, e.g. VPN on) |

## sorcery-db

sorcery-db through its existing API, nothing changes there. Choose "sorcery-db" with its address, e.g. `http://10.8.0.1:5180` (over WireGuard).

- Status: the apps download `GET /api/export` (the collection as CSV, one line per printing with its official slug) and keep it, so they also work offline with the last copy. The card database shipped with the apps (`index/cards.json`) maps printing slugs to cards and gives the copy limit. The status shows copies per finish and whether that is a playset.
- Not available: sorcery-db's decks and wants (its API doesn't offer them), so no "Need N more for <deck>"; and prices.
- Trade piles (Mac scanner): sorcery-db puts copies above the deck limit onto its trade list when booking (per finish over all sets: Ordinary 4, Exceptional 3, Elite 2, Unique 1, Avatar 1, 4 without rarity, tokens never). The scanner works that out from the export for every scanned copy and shows COLLECTION (green, "Tink") or TRADE (orange, "Submarine") over the camera, so the cards can go onto two piles while scanning. The list shows each line's split and the totals. Undo and − take a trade copy first. The first scan of a new list loads the export again if it is older than two minutes; "Refresh" next to its date does it any time. After adding, the message says how many copies sorcery-db put onto the trade list (from its answers) and names cards where that differs from the piles, e.g. cards of decks marked "keep together" there, which the export doesn't show.
- Adding: the apps pick the printing as sorcery-db's quick entry does without a set (the newest booster printing; the foil one for lines marked foil) and book it with `POST /api/bestand { printing, delta }`, one request per card. If one fails, the message lists the cards booked before it.

`SORCERY_DB_TEST_URL=http://127.0.0.1:5180 swift test --filter SorceryDBTests` runs a test against a running sorcery-db (it books one foil Wyvern).

## Other collections

A new kind of collection either implements the web interface below (no change to the apps), or gets a case in `CollectionKind` and a type conforming to `CardCollection` in `Sources/SorceryScan/Shared/Collections.swift`.

## Web interface

Three requests below a base URL, e.g. `http://10.8.0.1:5180/api/collection`. JSON, UTF-8. No authentication: the apps expect the service to be reachable only where it should be (e.g. VPN). Plain `http` is allowed.

Card names are the official English names from api.sorcerytcg.com, as printed on the card (`Maelström`, `13 Treasures of Britain`).

`web-collection-example.py` implements all three with made-up data.

### `GET {base}/status?card=<name>`

What the collection says about one card. `404` if the service doesn't know the card.

```json
{
  "card": "Magic Missiles",
  "holdings": [{ "layer": "Standard", "qty": 1 }, { "layer": "Foil", "qty": 1 }],
  "limit": 3,
  "needs": [{ "list": "Feuer-Deck", "kind": "deck", "need": 3 }],
  "price": { "eur": 0.06, "set": "Beta" }
}
```

| Field | Required | Meaning |
|---|---|---|
| `card` | yes | The card's name |
| `holdings` | yes | Copies per layer; any layer names (owned/ordered, Standard/Foil, …). Empty list: none. All layers count towards "enough" |
| `limit` | no | Copies a deck may have (Ordinary 4, Exceptional 3, Elite 2, Unique 1, Avatar 1); `null` or absent: no limit |
| `needs` | no | Decks or lists containing the card and how many copies each needs (all sections together). Leave out lists that don't want the card, e.g. sell lists |
| `price` | no | Price per copy in EUR, and the set it applies to (`set` may be absent) |

The apps show "Need N more for <list>" when a list needs more than the copies in all layers, else "Enough" when the copies reach `limit`, else how many there are.

### `GET {base}/layers`

The layers cards can be added to, the first is the default: `["owned", "ordered"]`. A collection without layers returns one, e.g. `["Sammlung"]`.

### `POST {base}/add`

Adds scanned cards. Body:

```json
{ "layer": "owned", "cards": [{ "card": "Blink", "qty": 2 }, { "card": "Wyvern", "qty": 1, "foil": true }] }
```

`foil` is only sent for copies marked as foil (the camera can't tell); a service without finishes can ignore it.

Answer `200` with `{ "added": 3 }`, optionally with `"message": "…"` to show instead of the apps' own. All or nothing: on any error answer non-2xx with a short text; the apps show it and keep the cards on their list.

The apps send card names only, and whether a copy is foil. A collection that tracks printings chooses one itself, e.g. the newest booster printing.
