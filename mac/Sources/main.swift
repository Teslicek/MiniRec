import AppKit

MainActor.assumeIsolated {
    let app = App()

    NSApplication.shared.delegate = app
    NSApp.mainMenu = mainMenu()
    withExtendedLifetime(app) { NSApp.run() }
}

@MainActor
private func mainMenu() -> NSMenu {
    let menu = NSMenu()
    let groups: [(String, [(String, Selector, String)])] = [
        ("MiniRec", [("Hide MiniRec", #selector(NSApplication.hide), "h"), ("Quit MiniRec", #selector(NSApplication.terminate), "q")]),
        ("Edit", [("Cut", #selector(NSText.cut), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste), "v"), ("Select All", #selector(NSText.selectAll), "a")]),
        ("Window", [("Minimize", #selector(NSWindow.performMiniaturize), "m"), ("Close", #selector(NSWindow.performClose), "w")]),
    ]

    for (title, items) in groups {
        let group = NSMenu(title: title)

        items.forEach { group.addItem(withTitle: $0.0, action: $0.1, keyEquivalent: $0.2) }
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = group
    }

    return menu
}
