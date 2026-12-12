// Sorcery Check: point the iPhone at a card and see whether your collection has enough of it.
// Recognition is the Mac scanner's code (../Sources/SorceryScan/Shared); the collection is the
// copy sorcery-mcp writes to iCloud Drive after each change.

import SwiftUI

@main
struct SorceryCheckApp: App {
    var body: some Scene {
        WindowGroup { CheckView() }
    }
}
