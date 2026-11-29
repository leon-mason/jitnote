#if GN_DEBUG_HOOKS
import AppKit
import WebKit

/// Test-only remote control, compiled in by `scripts/build-mac.sh --debug`: lets automated checks
/// drive the window and photograph it, on machines that grant no screen-recording or accessibility
/// access. Commands arrive as distributed notifications named "Jitnote.debug":
///   snapshot <path-prefix>   every visible window → <prefix>-<n>.png
///   account <login> <password>   connects an "other" account (real code path, token in Keychain)
///   import <url> [folder]    downloads a notebook with the first account (real code path), into [folder] or the default place
///   openfolder <folder>      opens a folder the user already works in as a notebook (real code path)
///   probe <url>              connects to a remote and counts its references, read-only (SSH key check)
///   relocate <name> <folder>  points a notebook whose folder is gone at the folder it was moved to (real code path)
///   redownload <name>         downloads a notebook whose folder is gone into its old place (real code path)
///   remove <name>             removes the notebook of that name from this Mac (real code path: the folder goes unless it was chosen)
///   forget-accounts           disconnects every account, removing their Keychain tokens
///   settings                  opens the Settings window
///   js <expression>           evaluates in the editor and logs the result
///   dump <path>               writes the window's accessibility text tree (sidebar, toolbar, ...)
///   select <note path> | folder <path to highlight in the tree> | sync   handled by the main window
///   settings | tab <general|notebooks|accounts|about>   opens Settings / picks its tab
///   tap <path>                the tree row handler, as a click on that row (folder opens/closes, file opens)
///   mode                      the preview/edit toggle (as the toolbar button)
///   mknote <name> | mkfolder <name>   create at the current location through the real handlers
///   rename <path> <new name> | delete <path>   the real rename and delete handlers
///   move <path> <folder or />   the real move handler, with its name check and picture warning ("/" is the notebook root)
///   newnote | cancel          opens / closes the new-note sheet (read its title with `state`)
///   state <file>              writes highlight, open note, mode, open folders, sheet title and visible rows
///   defaultmode <edit|preview>   the "打开笔记时默认为" setting
///   click <x> <y>             a real mouse click in the key window, x/y from the window's top-left (points)
///   key <char> [cmd]          activates the app, focuses the editor's web view, and sends a real key press (key equivalents go through the menu)
extension Notification.Name {
    static let debugCommand = Notification.Name("Jitnote.debugCommand")
}

enum DebugHooks {
    /// Debug-only results on disk, for checks run from a shell that cannot read the unified log.
    static func append(_ path: String, _ text: String) {
        let url = URL(fileURLWithPath: path)
        let data = text.data(using: .utf8) ?? Data()
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    static func install() {
        DistributedNotificationCenter.default().addObserver(forName: .init("Jitnote.debug"), object: nil, queue: .main) { note in
            guard let command = note.object as? String else { return }
            MainActor.assumeIsolated { run(command) }
        }
    }

    @MainActor
    private static func run(_ command: String) {
        let notebooks = AppModel.shared.notebooks
        let words = command.split(separator: " ").map(String.init)
        if command.hasPrefix("snapshot ") {
            snapshot(prefix: String(command.dropFirst("snapshot ".count)))
        } else if words.first == "account", words.count == 3 {
            Task { _ = try? await notebooks.addAccount(provider: .other, token: words[2], username: words[1], email: nil) }
        } else if words.first == "import", words.count == 2 || words.count == 3, let account = notebooks.state.accounts.first {
            let folder = words.count == 3 ? URL(fileURLWithPath: words[2], isDirectory: true) : nil
            Task {
                do {
                    let notebook = try await notebooks.importNotebook(url: words[1], account: account, name: "", folder: folder, onProgress: { _ in })
                    notebooks.setCurrent(notebook.id)
                    NSLog("debug import: \(notebooks.dir(notebook).path) chosen=\(notebook.folderChosen)")
                } catch {
                    NSLog("import failed: \(error)")
                }
            }
        } else if words.first == "probe", words.count == 2 {
            let url = words[1]
            DispatchQueue.global(qos: .userInitiated).async {
                let result: String
                do {
                    result = "\(try NotebookGit.probe(url: url)) refs"
                } catch {
                    // The wording a sync would use, SSH specifics included.
                    result = "failed: \((NotebookGit.classifySSH(error, url: url) ?? NotebookGit.classify(error)).message)"
                }
                NSLog("debug probe \(url): \(result)")
                // Also on disk: the unified log cannot be read from a sandboxed shell.
                DebugHooks.append("/tmp/jitnote-probe.txt", "\(url) -> \(result)\n")
            }
        } else if words.first == "openfolder", words.count == 2 {
            Task {
                do {
                    let notebook = try await notebooks.openLocalFolder(URL(fileURLWithPath: words[1], isDirectory: true))
                    notebooks.setCurrent(notebook.id)
                    NSLog("debug openfolder: \(notebooks.dir(notebook).path) kind=\(notebook.kind.rawValue) remote=\(notebook.remoteUrl ?? "-")")
                } catch {
                    NSLog("debug openfolder failed: \(error.localizedDescription)")
                }
            }
        } else if words.first == "relocate", words.count == 3, let notebook = notebooks.state.notebooks.first(where: { $0.name == words[1] }) {
            Task {
                do {
                    try await notebooks.relocate(notebook, to: URL(fileURLWithPath: words[2], isDirectory: true))
                    NSLog("debug relocate: done")
                } catch {
                    NSLog("debug relocate failed: \(error.localizedDescription)")
                }
            }
        } else if words.first == "redownload", words.count == 2, let notebook = notebooks.state.notebooks.first(where: { $0.name == words[1] }) {
            Task {
                do {
                    try await notebooks.redownload(notebook, onProgress: { _ in })
                    NSLog("debug redownload: done")
                } catch {
                    NSLog("debug redownload failed: \(error.localizedDescription)")
                }
            }
        } else if words.first == "remove", words.count == 2, let notebook = notebooks.state.notebooks.first(where: { $0.name == words[1] }) {
            Task {
                await notebooks.deleteLocal(notebook)
                NSLog("debug remove: done")
            }
        } else if words.first == "js" {
            let web = NSApp.windows.flatMap { $0.contentView.map(allSubviews) ?? [] }.compactMap { $0 as? WKWebView }.first
            NSLog("debug js: webView=\(web != nil) url=\(web?.url?.absoluteString ?? "-")")
            web?.evaluateJavaScript(String(command.dropFirst(3))) { result, error in
                NSLog("debug js result: \(String(describing: result)) error: \(String(describing: error))")
            }
        } else if words.first == "dump", words.count == 2 {
            var lines: [String] = []
            for window in NSApp.windows where window.isVisible { describe(window, depth: 0, into: &lines) }
            try? lines.joined(separator: "\n").write(toFile: words[1], atomically: true, encoding: .utf8)
        } else if words.first == "defaultmode", words.count == 2 {
            notebooks.setDefaultViewMode(words[1] == "preview" ? .preview : .edit)
        } else if words.first == "click", words.count == 3, let x = Double(words[1]), let y = Double(words[2]) {
            click(x: x, y: y)
        } else if words.first == "key", words.count >= 2 {
            key(words[1], command: words.count > 2)
        } else if command == "forget-accounts" {
            notebooks.state.accounts.forEach(notebooks.removeAccount)
        } else {
            NotificationCenter.default.post(name: .debugCommand, object: command)
        }
    }

    @MainActor
    private static func click(x: Double, y: Double) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let content = window.contentView else { return }
        // Window coordinates have their origin at the bottom left.
        let point = NSPoint(x: x, y: content.frame.height - y)
        NSLog("debug click: window=\(window.frame) content=\(content.frame) hit=\(String(describing: content.hitTest(content.convert(point, from: nil)).map { String(describing: type(of: $0)) }))")
        func send(_ type: NSEvent.EventType, number: Int) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 1,
                                                 pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(event)
        }
        // Like a real click: the pointer arrives, presses, and lets go a moment later.
        send(.mouseMoved, number: 0)
        send(.leftMouseDown, number: 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { send(.leftMouseUp, number: 1) }
    }

    @MainActor
    private static func key(_ characters: String, command: Bool) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        // Virtual key codes matter: WebKit reads them for its own shortcuts (code 0 would be taken for ⌘A).
        let codes: [String: UInt16] = ["a": 0, "e": 14, "n": 45, "r": 15, "z": 6]
        // Put the cursor in the editor first, as when someone has been typing there.
        if let web = window.contentView.map(allSubviews)?.compactMap({ $0 as? WKWebView }).first { window.makeFirstResponder(web) }
        NSLog("debug key: first responder=\(String(describing: window.firstResponder.map { String(describing: type(of: $0)) }))")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: command ? [.command] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: codes[characters] ?? 0) else { continue }
            NSApp.sendEvent(event)
        }
    }

    @MainActor
    private static func snapshot(prefix: String) {
        let windows = NSApp.windows.filter { $0.isVisible && $0.frame.width > 50 }
        for (index, window) in windows.enumerated() {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(rep)
            let webViews = allSubviews(of: view).compactMap { $0 as? WKWebView }
            guard !webViews.isEmpty else {
                write(image, to: "\(prefix)-\(index).png")
                continue
            }
            // Web content is drawn out of process; take it separately and paint it in.
            var pending = webViews.count
            for web in webViews {
                web.takeSnapshot(with: nil) { picture, error in
                    if picture == nil { NSLog("debug snapshot of web view failed: \(String(describing: error))") }
                    if let picture {
                        let rect = web.convert(web.bounds, to: view)
                        image.lockFocus()
                        picture.draw(in: view.isFlipped ? NSRect(x: rect.minX, y: view.bounds.height - rect.maxY, width: rect.width, height: rect.height) : rect)
                        image.unlockFocus()
                    }
                    pending -= 1
                    if pending == 0 { write(image, to: "\(prefix)-\(index).png") }
                }
            }
        }
    }

    private static func describe(_ element: Any, depth: Int, into lines: inout [String]) {
        guard depth < 40, let element = element as? NSObject else { return }
        func attribute(_ name: NSAccessibility.Attribute) -> Any? { element.accessibilityAttributeValue(name) }
        let role = attribute(.role) as? String ?? "?"
        let text = [attribute(.title), attribute(.description), attribute(.value)]
            .compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: " | ")
        if !text.isEmpty { lines.append(String(repeating: "  ", count: depth) + "\(role): \(text)") }
        for child in attribute(.children) as? [Any] ?? [] { describe(child, depth: depth + 1, into: &lines) }
    }

    private static func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(allSubviews)
    }

    private static func write(_ image: NSImage, to path: String) {
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }
}
#endif
