import AppKit
import Quartz
@testable import RetrieverCore

@main
@MainActor
struct BrowserChecks {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let uploadFinalization = CommandLine.arguments.contains("--upload-finalization")
        func makeBrowser(refuse: Bool = false) -> SFTPBrowser {
            SFTPBrowser(initialPath: Data(root.appendingPathComponent("files").path.utf8)) { settings, signal in
                if refuse { throw SFTPError.disconnected }
                let options = ["-F", "/dev/null", "-i", root.appendingPathComponent("client_key").path,
                               "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
                               "-o", "GlobalKnownHostsFile=/dev/null",
                               "-o", "UserKnownHostsFile=\(root.appendingPathComponent("known_hosts").path)"]
                if uploadFinalization {
                    return try SFTPSession(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["scripts/upload_fault_proxy.py", root.appendingPathComponent("upload-fault-mode").path, "/usr/bin/ssh"] + options + SFTPSession.sshArguments(settings), cancellation: signal)
                }
                return try SFTPSession(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: options + SFTPSession.sshArguments(settings), cancellation: signal)
            }
        }
        let browser = makeBrowser()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        AppMenu.install()
        let suite = "RetrieverBrowserChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = ConnectionHistory(defaults: defaults)
        let downloads = DownloadHistory(defaults: defaults)
        var extraSessions = 0
        let controller = MainWindowController(browser: browser, history: history, downloads: downloads) {
            extraSessions += 1
            return makeBrowser(refuse: extraSessions > 2)
        }
        let window = controller.window!
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        pump()
        controller.openConnection(nil)
        waitUntil("Connection sheet") { window.attachedSheet != nil }
        let sheet = window.attachedSheet!
        let fields = descendants(sheet.contentView!).compactMap { $0 as? NSTextField }
        for (label, value) in [("Server", "127.0.0.1"), ("Username", CommandLine.arguments[3]), ("Port", CommandLine.arguments[2])] {
            guard let field = fields.first(where: { $0.accessibilityLabel() == label }) else { fatalError("Missing \(label) field") }
            field.stringValue = value
        }
        sheet.makeFirstResponder(nil)
        guard let connect = descendants(sheet.contentView!).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Connect" }) else { fatalError("Missing Connect button") }
        connect.performClick(nil)
        guard let table = descendants(window.contentView!).compactMap({ $0 as? NSTableView }).first else { fatalError("Missing file table") }
        waitUntil("Authenticated file listing") { !controller.busy && table.numberOfRows == 2 }
        let folder = table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView
        precondition(folder?.textField?.stringValue.contains("Empty folder") == true)
        let outline = table as! NSOutlineView
        let emptyFolder = root.appendingPathComponent("files/Empty folder")
        let nestedFolder = emptyFolder.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: true)
        if uploadFinalization {
            try checkQueuedDrops(controller, outline: outline, root: root)
            precondition(extraSessions == 3)
            try checkUploadFinalization(controller, root: root)
            controller.disconnect(nil)
            waitUntil("Disconnect after upload checks") { !controller.busy }
            window.performClose(nil)
            return
        }
        let nestedData = Data("Nested file retrieval".utf8)
        try nestedData.write(to: nestedFolder.appendingPathComponent("nested.txt"))
        let rootPath = history.hosts[0].lastPath
        let parentItem = outline.item(atRow: 0)!
        let disclosure = descendants(outline.rowView(atRow: 0, makeIfNecessary: true)!).compactMap { $0 as? NSButton }.first { $0.identifier == NSOutlineView.disclosureButtonIdentifier }!
        disclosure.performClick(nil)
        waitUntil("Inline folder expansion") { !controller.busy && outline.numberOfRows == 3 }
        precondition(window.firstResponder === outline, "Disclosure click must return focus to the outline")
        func key(_ code: UInt16, _ characters: String, window target: NSWindow = window) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        outline.keyDown(with: key(125, "\u{f701}"))
        precondition(outline.selectedRow == 1, "Down arrow must select after expansion")
        outline.keyDown(with: key(124, "\u{f703}"))
        waitUntil("Nested expansion") { !controller.busy && outline.numberOfRows == 4 }
        precondition(history.hosts[0].lastPath == rootPath, "Expansion must not change the root location")
        precondition(outline.frameOfOutlineCell(atRow: 0).width >= 20)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        let nestedDestination = root.appendingPathComponent("nested-download.txt")
        controller.retrieveSelection(to: nestedDestination)
        waitUntil("Nested file download") { !controller.busy && FileManager.default.fileExists(atPath: nestedDestination.path) }
        let nestedActual = try Data(contentsOf: nestedDestination)
        precondition(nestedActual == nestedData)
        func contextMenu(row: Int) -> NSMenu? {
            let rect = table.rect(ofRow: row)
            let location = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let menu = table.menu(for: event)
            menu?.update()
            return menu
        }
        let blankLocation = table.convert(NSPoint(x: 20, y: table.bounds.maxY - 4), to: nil)
        let blankEvent = NSEvent.mouseEvent(with: .rightMouseDown, location: blankLocation, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        precondition(table.menu(for: blankEvent) == nil, "Empty space must not act on the prior selection")
        let folderMenu = contextMenu(row: 0)!
        precondition(folderMenu.items.map(\.title) == ["Download", "Preview", "Reconnect", "", "SSH into Folder"])
        precondition(folderMenu.items[0].isEnabled && !folderMenu.items[1].isEnabled, "Folders support download but not preview")
        precondition(folderMenu.items.last!.isEnabled, "Folders support SSH")
        precondition(table.allowsMultipleSelection)
        table.selectRowIndexes(IndexSet([0, 2]), byExtendingSelection: false)
        let multiMenu = contextMenu(row: 2)!
        precondition(table.selectedRowIndexes == IndexSet([0, 2]), "Right-click within selection must preserve all selected items")
        precondition(multiMenu.items[0].isEnabled && !multiMenu.items[1].isEnabled && !multiMenu.items.last!.isEnabled,
                     "Multiple items support Download, while Preview and SSH require one item")
        try capture(window)
        try Data(contentsOf: URL(fileURLWithPath: "artifacts/verification/authenticated-browser-content.png")).write(to: URL(fileURLWithPath: "artifacts/verification/multiple-selection.png"))
        _ = contextMenu(row: 3)
        precondition(table.selectedRowIndexes == IndexSet(integer: 3), "Right-click outside selection must select the pointed item")
        let fileMenu = contextMenu(row: 2)!
        precondition(table.selectedRow == 2 && fileMenu.items.filter { !$0.isSeparatorItem && $0.title != "Reconnect" }.allSatisfy(\.isEnabled), "Right click must target the pointed file")
        fileMenu.performActionForItem(at: 0)
        waitUntil("Context Download uses save panel") { window.attachedSheet is NSSavePanel }
        (window.attachedSheet as! NSSavePanel).cancel(nil)
        waitUntil("Context save cancellation") { window.attachedSheet == nil }
        table.keyDown(with: key(49, " "))
        precondition(contextMenu(row: 0) == nil, "Busy tree must not retarget a context action")
        waitUntil("Nested Quick Look preview") { !controller.busy && NSApp.windows.contains { $0.title == "nested.txt" && $0.isVisible } }
        let previewPanel = NSApp.windows.first { $0.title == "nested.txt" && $0.isVisible }!
        let preview = previewPanel.contentView as! QLPreviewView
        let previewURL = preview.previewItem.previewItemURL!
        let previewBytes = try Data(contentsOf: previewURL)
        precondition(previewBytes == nestedData, "Preview must fetch the pointed nested file")
        let previewFolder = previewURL.deletingLastPathComponent()
        precondition(history.hosts[0].lastPath == rootPath)
        for _ in 0..<15 { pump() }
        let previewShot = Process()
        previewShot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        previewShot.arguments = ["-x", "-D", "1", "artifacts/verification/file-preview.png"]
        try previewShot.run()
        previewShot.waitUntilExit()
        fileMenu.performActionForItem(at: 1)
        waitUntil("Replacement preview") { !controller.busy && !previewPanel.isVisible }
        precondition(!FileManager.default.fileExists(atPath: previewFolder.path), "Replacing preview removes its previous temporary file")
        let replacement = NSApp.windows.first { $0.title == "nested.txt" && $0.isVisible }!
        let replacementURL = (replacement.contentView as! QLPreviewView).previewItem.previewItemURL!
        replacement.sendEvent(key(53, "\u{1b}", window: replacement))
        precondition(!FileManager.default.fileExists(atPath: replacementURL.deletingLastPathComponent().path))
        precondition(!FileManager.default.fileExists(atPath: previewFolder.path), "Closing preview removes temporary files")
        precondition(table.numberOfRows == 4 && window.title == "127.0.0.1 — Retriever", "Closing preview must preserve the connection")
        try capture(window)
        try Data(contentsOf: URL(fileURLWithPath: "artifacts/verification/authenticated-browser-content.png")).write(to: URL(fileURLWithPath: "artifacts/verification/expanded-tree.png"))
        disclosure.performClick(nil)
        precondition(outline.numberOfRows == 2)
        outline.expandItem(parentItem)
        precondition(!controller.busy && outline.numberOfRows >= 3, "Loaded folders reopen immediately")
        try FileManager.default.removeItem(at: nestedFolder)
        controller.refresh(nil)
        waitUntil("Refresh resets tree") { !controller.busy && outline.numberOfRows == 2 }
        let refreshedFolder = outline.item(atRow: 0)!
        outline.expandItem(refreshedFolder)
        waitUntil("Empty expansion") { !controller.busy && !outline.isExpandable(refreshedFolder) }
        precondition(outline.numberOfRows == 2)
        try capture(window)
        let screenshot = Process()
        screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        screenshot.arguments = ["-x", "-D", "1", "artifacts/verification/authenticated-browser-display.png"]
        try screenshot.run()
        screenshot.waitUntilExit()
        precondition(screenshot.terminationStatus == 0, "Screen capture failed")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.openSelected(nil)
        waitUntil("Empty folder navigation") { !controller.busy && table.numberOfRows == 0 }
        precondition(history.hosts.count == 1)
        let savedPath = history.hosts[0].lastPath
        precondition(String(decoding: savedPath, as: UTF8.self).hasSuffix("/Empty folder"))
        controller.disconnect(nil)
        waitUntil("Disconnect before reconnect") { !controller.busy && window.title == "Retriever" }
        controller.openConnection(nil)
        waitUntil("Saved host sheet") { window.attachedSheet != nil }
        let savedSheet = window.attachedSheet!
        let controls = descendants(savedSheet.contentView!)
        let recents = controls.compactMap { $0 as? NSTableView }.first!
        precondition(recents.selectedRow == 0, "Most recent host must be selected")
        let savedFolder = controls.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Remote folder" }!
        precondition(savedFolder.stringValue == String(decoding: savedPath, as: UTF8.self))
        controls.compactMap { $0 as? NSButton }.first { $0.title == "New Connection" }!.performClick(nil)
        let savedServer = controls.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Server" }!
        precondition(savedServer.stringValue.isEmpty && savedFolder.stringValue.isEmpty, "New connection clears saved values")
        recents.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        savedServer.stringValue = "other-server"
        savedServer.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: savedServer))
        precondition(recents.selectedRow == -1 && savedFolder.stringValue.isEmpty, "Changed identity must clear another host's path")
        recents.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        pump()
        let originalSheetSize = savedSheet.contentView!.bounds.size
        let originalListSize = recents.enclosingScrollView!.bounds.size
        let originalFolderWidth = savedFolder.bounds.width
        savedSheet.setContentSize(NSSize(width: originalSheetSize.width + 140,
                                         height: originalSheetSize.height + 80))
        pump()
        precondition(recents.enclosingScrollView!.bounds.width > originalListSize.width)
        precondition(recents.enclosingScrollView!.bounds.height > originalListSize.height)
        precondition(savedFolder.bounds.width > originalFolderWidth)
        let savedScreenshot = Process()
        savedScreenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        savedScreenshot.arguments = ["-x", "-D", "1", "artifacts/verification/saved-hosts-sheet.png"]
        try savedScreenshot.run()
        savedScreenshot.waitUntilExit()
        precondition(savedScreenshot.terminationStatus == 0)
        controls.compactMap { $0 as? NSButton }.first { $0.title == "Connect" }!.performClick(nil)
        waitUntil("Reconnect to last folder") { !controller.busy && window.title == "127.0.0.1 — Retriever" }
        precondition(table.numberOfRows == 0, "Reconnect should restore the empty folder, not home")
        controller.goUp(nil)
        waitUntil("Parent navigation") { !controller.busy && table.numberOfRows == 2 }
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.downloadSelected(nil)
        waitUntil("Save panel") { window.attachedSheet is NSSavePanel }
        (window.attachedSheet as! NSSavePanel).cancel(nil)
        waitUntil("Save cancellation") { window.attachedSheet == nil }
        precondition(!controller.busy)
        // Native save confirmation cannot be driven by NSSavePanel.ok on this OS.
        // Exercise the same selected-file operation with an explicit destination.
        let destination = root.appendingPathComponent("ui-download.bin")
        controller.retrieveSelection(to: destination)
        waitUntil("UI download") { !controller.busy && FileManager.default.fileExists(atPath: destination.path) }
        let actual = try Data(contentsOf: destination)
        let expected = try Data(contentsOf: root.appendingPathComponent("files/payload.bin"))
        precondition(actual == expected, "UI download must preserve exact bytes")
        // Repeating the download must report the occupied destination, preserve
        // its bytes, and keep the session and listing usable.
        controller.retrieveSelection(to: destination)
        waitUntil("Existing destination confirmation") { controller.busy && window.attachedSheet != nil }
        for _ in 0..<5 { pump() }
        let conflictShot = Process()
        conflictShot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        conflictShot.arguments = ["-x", "-l", String(window.attachedSheet!.windowNumber), "artifacts/verification/transfer-conflict.png"]
        try conflictShot.run()
        conflictShot.waitUntilExit()
        precondition(conflictShot.terminationStatus == 0, "Conflict screenshot failed")
        let preserved = try Data(contentsOf: destination)
        precondition(preserved == expected, "Failed download changed existing file")
        precondition(table.numberOfRows == 2 && window.title == "127.0.0.1 — Retriever", "Local errors must preserve listing and connection")
        let download = window.toolbar!.items.first { $0.itemIdentifier.rawValue == "download" }!
        let open = window.toolbar!.items.first { $0.itemIdentifier.rawValue == "connect" }!
        descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Cancel Remaining" }!.performClick(nil)
        waitUntil("Download cancellation") { !controller.busy && window.attachedSheet == nil }
        pump()
        precondition(download.isEnabled && open.isEnabled, "A recoverable error must permit another download")
        try Data("replace me".utf8).write(to: destination)
        controller.retrieveSelection(to: destination, policy: .replaceApproved)
        waitUntil("Approved replacement") { !controller.busy }
        let replacedBytes = try Data(contentsOf: destination)
        precondition(replacedBytes == expected)
        precondition(downloads.entries.count == 3, "Only successful downloads belong in history")
        controller.showDownloads(nil)
        let downloadsWindow = NSApp.windows.first { $0.title == "Transfers — Retriever" }!
        let historyTable = descendants(downloadsWindow.contentView!).compactMap { $0 as? NSTableView }.first!
        precondition(historyTable.numberOfRows == 3)
        controller.showDownloads(nil)
        precondition(NSApp.windows.filter { $0.title == "Transfers — Retriever" }.count == 1)
        historyTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        precondition(descendants(downloadsWindow.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Show in Finder" }!.isEnabled)
        for _ in 0..<5 { pump() }
        let historyShot = Process()
        historyShot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        historyShot.arguments = ["-x", "-l", String(downloadsWindow.windowNumber), "artifacts/verification/downloads-history.png"]
        try historyShot.run()
        historyShot.waitUntilExit()
        precondition(historyShot.terminationStatus == 0)
        descendants(downloadsWindow.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Clear History…" }!.performClick(nil)
        waitUntil("Clear history confirmation") { downloadsWindow.attachedSheet != nil }
        descendants(downloadsWindow.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Clear History" }!.performClick(nil)
        waitUntil("History cleared") { downloads.entries.isEmpty && downloadsWindow.attachedSheet == nil }
        precondition(historyTable.numberOfRows == 0 && FileManager.default.fileExists(atPath: destination.path))
        downloadsWindow.performClose(nil)
        window.makeKeyAndOrderFront(nil)
        let temporary = FileManager.default.temporaryDirectory
        func previewFolders() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path).filter { $0.hasPrefix("Retriever-preview-") })
        }
        let existingPreviews = try previewFolders()
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.previewSelected(nil)
        window.sendEvent(key(53, "\u{1b}"))
        waitUntil("Cancelled preview") { !controller.busy }
        precondition(table.numberOfRows == 2, "Cancellation must preserve cached listing")
        let remainingPreviews = try previewFolders()
        precondition(remainingPreviews == existingPreviews, "Cancellation must remove temporary preview files")
        precondition(!NSApp.windows.contains { $0.isVisible && $0.contentView is QLPreviewView })
        // A genuine transport loss retains the snapshot and offers explicit reconnect.
        var disconnected = false
        Task { await browser.disconnect(); disconnected = true }
        waitUntil("Drop transport") { disconnected }
        controller.refresh(nil)
        waitUntil("Disconnected error") { !controller.busy && window.attachedSheet != nil }
        precondition(table.numberOfRows == 2 && window.title.contains("Disconnected"))
        descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "OK" }!.performClick(nil)
        waitUntil("Dismiss disconnected error") { window.attachedSheet == nil }
        controller.reconnect(nil)
        waitUntil("Explicit reconnect") { !controller.busy && window.title == "127.0.0.1 — Retriever" }
        // Large previews ask before transferring. A file that grows after listing
        // is also stopped by the streaming limit and asks before retrying.
        let payload = root.appendingPathComponent("files/payload.bin")
        try Data(repeating: 65, count: 1_000_001).write(to: payload)
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.previewSelected(nil)
        waitUntil("Grown file preview confirmation") { !controller.busy && window.attachedSheet != nil }
        descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }!.performClick(nil)
        waitUntil("Decline grown preview") { window.attachedSheet == nil }
        controller.refresh(nil)
        waitUntil("Refresh large file") { !controller.busy }
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.previewSelected(nil)
        precondition(!controller.busy && window.attachedSheet != nil, "Known large file must ask before transfer")
        descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Download and Preview" }!.performClick(nil)
        waitUntil("Approved large preview") { !controller.busy && NSApp.windows.contains { $0.isVisible && $0.contentView is QLPreviewView } }
        controller.closePreview()
        precondition(downloads.entries.isEmpty, "Previews must not enter cleared download history")
        controller.uploadSelected(nil)
        waitUntil("Upload picker") { window.attachedSheet is NSOpenPanel }
        let uploadPicker = window.attachedSheet as! NSOpenPanel
        precondition(uploadPicker.allowsMultipleSelection && uploadPicker.canChooseFiles && uploadPicker.canChooseDirectories,
                     "Upload picker must accept multiple files and folders")
        uploadPicker.cancel(nil)
        waitUntil("Upload picker cancellation") { window.attachedSheet == nil }
        precondition(!controller.busy)
        let cancelledSource = root.appendingPathComponent("cancel-upload.bin")
        try Data(repeating: 9, count: 1_000_000).write(to: cancelledSource)
        controller.uploadFile(cancelledSource)
        controller.cancel(nil)
        waitUntil("Cancelled upload") { !controller.busy }
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("files/cancel-upload.bin").path))
        precondition(table.numberOfRows == 2)
        if let sheet = window.attachedSheet {
            descendants(sheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "OK" }!.performClick(nil)
            waitUntil("Dismiss cancelled upload warning") { window.attachedSheet == nil }
        }
        let reconnect = window.toolbar!.items.first { $0.itemIdentifier.rawValue == "reconnect" }!
        if reconnect.isEnabled {
            controller.reconnect(nil)
            waitUntil("Reconnect after cancelled upload") { !controller.busy }
        }
        let uploadSource = root.appendingPathComponent("upload-test.txt")
        let uploadTarget = root.appendingPathComponent("files/upload-test.txt")
        let uploadBytes = Data("Uploaded with Retriever.".utf8)
        try uploadBytes.write(to: uploadSource)
        controller.uploadFile(uploadSource)
        waitUntil("Upload and refreshed listing") { !controller.busy }
        let uploadResult = try Data(contentsOf: uploadTarget)
        precondition(uploadResult == uploadBytes && table.numberOfRows == 3)
        precondition(table.selectedRow >= 0 && window.firstResponder === table)
        try Data("replacement upload".utf8).write(to: uploadSource)
        controller.uploadFile(uploadSource)
        waitUntil("Remote replacement confirmation") { controller.busy && window.attachedSheet != nil }
        descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Cancel Remaining" }!.performClick(nil)
        waitUntil("Upload cancellation") { !controller.busy && window.attachedSheet == nil }
        let unchangedUpload = try Data(contentsOf: uploadTarget)
        precondition(unchangedUpload == uploadBytes)
        controller.uploadFile(uploadSource)
        waitUntil("Second replacement confirmation") { controller.busy && window.attachedSheet != nil }
        descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Replace" }!.performClick(nil)
        waitUntil("Approved upload replacement") { window.attachedSheet == nil && !controller.busy && (try? Data(contentsOf: uploadTarget)) == Data("replacement upload".utf8) }
        let replacedUpload = try Data(contentsOf: uploadTarget)
        precondition(replacedUpload == Data("replacement upload".utf8))
        precondition(downloads.entries.filter { $0.uploaded == true }.count == 2, "Completed uploads enter transfer history")
        for _ in 0..<5 { pump() }
        let uploadShot = Process()
        uploadShot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        uploadShot.arguments = ["-x", "-l", String(window.windowNumber), "artifacts/verification/upload-browser.png"]
        try uploadShot.run()
        uploadShot.waitUntilExit()
        precondition(uploadShot.terminationStatus == 0)
        print("PASS: native upload picker cancellation, upload, refreshed selection, replacement approval and rejection")
        // The same batch path powers pickers and native file-promise fulfillment.
        let uploadTree = root.appendingPathComponent("Batch folder")
        try FileManager.default.createDirectory(at: uploadTree.appendingPathComponent("Nested/Empty"), withIntermediateDirectories: true)
        let batchBytes = Data("Recursive batch transfer".utf8)
        try batchBytes.write(to: uploadTree.appendingPathComponent("Nested/inside.txt"))
        let batchFile = root.appendingPathComponent("batch-file.txt")
        try batchBytes.write(to: batchFile)
        controller.uploadFiles([uploadTree, batchFile])
        waitUntil("Recursive multi-item upload") { !controller.busy }
        precondition(window.attachedSheet == nil, "Successful recursive upload should not show an error")
        let remoteTree = root.appendingPathComponent("files/Batch folder")
        precondition(FileManager.default.fileExists(atPath: remoteTree.appendingPathComponent("Nested/Empty").path))
        precondition(tryBytes(remoteTree.appendingPathComponent("Nested/inside.txt")) == batchBytes)
        func row(named name: String) -> Int {
            (0..<table.numberOfRows).first { row in
                (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == name
            }!
        }
        let treeRow = row(named: "Batch folder")
        let batchRow = row(named: "batch-file.txt")
        table.selectRowIndexes(IndexSet([treeRow, batchRow]), byExtendingSelection: false)
        controller.downloadSelected(nil)
        waitUntil("Multi-download destination picker") { window.attachedSheet is NSOpenPanel }
        let destinationPicker = window.attachedSheet as! NSOpenPanel
        precondition(destinationPicker.canChooseDirectories && !destinationPicker.canChooseFiles)
        destinationPicker.cancel(nil)
        waitUntil("Multi-download picker cancellation") { window.attachedSheet == nil }
        let batchDestination = root.appendingPathComponent("batch-download")
        try FileManager.default.createDirectory(at: batchDestination, withIntermediateDirectories: false)
        controller.retrieveSelections(to: batchDestination)
        waitUntil("Recursive multi-item download") { !controller.busy }
        precondition(window.attachedSheet == nil)
        precondition(tryBytes(batchDestination.appendingPathComponent("Batch folder/Nested/inside.txt")) == batchBytes)
        precondition(FileManager.default.fileExists(atPath: batchDestination.appendingPathComponent("Batch folder/Nested/Empty").path))
        precondition(tryBytes(batchDestination.appendingPathComponent("batch-file.txt")) == batchBytes)
        precondition(downloads.entries.filter { $0.uploaded != true }.count == 2, "Every completed file, but not a folder, belongs in history")
        let promiseDestination = root.appendingPathComponent("promised-download")
        try FileManager.default.createDirectory(at: promiseDestination, withIntermediateDirectories: false)
        let treePromise = controller.outlineView(outline, pasteboardWriterForItem: outline.item(atRow: treeRow)!) as! RemoteFilePromise
        let filePromise = controller.outlineView(outline, pasteboardWriterForItem: outline.item(atRow: batchRow)!) as! RemoteFilePromise
        var promiseResults: [Error?] = []
        treePromise.filePromiseProvider(treePromise, writePromiseTo: promiseDestination.appendingPathComponent("Batch folder")) { error in
            Task { @MainActor in promiseResults.append(error) }
        }
        waitUntil("First delayed promise finishes") { promiseResults.count == 1 && !controller.busy }
        precondition(window.attachedSheet == nil, "A drag group must not present results before remaining promises arrive")
        filePromise.filePromiseProvider(filePromise, writePromiseTo: promiseDestination.appendingPathComponent("batch-file.txt")) { error in
            Task { @MainActor in promiseResults.append(error) }
        }
        waitUntil("Sequential folder and file promises") { promiseResults.count == 2 && !controller.busy }
        precondition(promiseResults.allSatisfy { $0 == nil }, "Every promise must finish without errors")
        precondition(tryBytes(promiseDestination.appendingPathComponent("Batch folder/Nested/inside.txt")) == batchBytes)
        precondition(tryBytes(promiseDestination.appendingPathComponent("batch-file.txt")) == batchBytes)
        precondition(FileManager.default.fileExists(atPath: promiseDestination.appendingPathComponent("Batch folder/Nested/Empty").path))
        precondition(downloads.entries.filter { $0.uploaded != true }.count == 4)
        controller.finishFileDrag(operation: .copy)
        // Finder may request the next item only after the first completion returns.
        // Remember "Skip remaining" across that idle gap and delay the results sheet.
        let uploadRow = row(named: "upload-test.txt")
        table.selectRowIndexes(IndexSet([batchRow, uploadRow]), byExtendingSelection: false)
        let skipFirst = controller.outlineView(outline, pasteboardWriterForItem: outline.item(atRow: batchRow)!) as! RemoteFilePromise
        let skipSecond = controller.outlineView(outline, pasteboardWriterForItem: outline.item(atRow: uploadRow)!) as! RemoteFilePromise
        controller.finishFileDrag(operation: .copy)
        let conflictDestination = root.appendingPathComponent("promise-conflicts")
        try FileManager.default.createDirectory(at: conflictDestination, withIntermediateDirectories: false)
        let originalConflictBytes = Data("Keep these existing bytes".utf8)
        let firstConflict = conflictDestination.appendingPathComponent("batch-file.txt")
        let secondConflict = conflictDestination.appendingPathComponent("upload-test.txt")
        try originalConflictBytes.write(to: firstConflict)
        try originalConflictBytes.write(to: secondConflict)
        var skippedResults: [Error?] = []
        skipFirst.filePromiseProvider(skipFirst, writePromiseTo: firstConflict) { error in
            Task { @MainActor in skippedResults.append(error) }
        }
        waitUntil("First promise conflict") { controller.busy && window.attachedSheet != nil }
        let conflictControls = descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }
        conflictControls.first { $0.title == "Apply to remaining file conflicts" }!.state = .on
        conflictControls.first { $0.title == "Skip" }!.performClick(nil)
        waitUntil("First skipped promise returns idle") { skippedResults.count == 1 && !controller.busy }
        precondition(window.attachedSheet == nil, "Skipped first item must not show an early results sheet")
        skipSecond.filePromiseProvider(skipSecond, writePromiseTo: secondConflict) { error in
            Task { @MainActor in skippedResults.append(error) }
        }
        waitUntil("Delayed second promise reuses conflict choice") { skippedResults.count == 2 && !controller.busy }
        precondition(skippedResults.allSatisfy { $0 != nil }, "Skipped promises must report unsuccessful fulfillment")
        precondition(tryBytes(firstConflict) == originalConflictBytes && tryBytes(secondConflict) == originalConflictBytes)
        precondition(downloads.entries.filter { $0.uploaded != true }.count == 4, "Skipped items must not enter history")
        waitUntil("Drag group final results") { window.attachedSheet != nil }
        let resultControls = descendants(window.attachedSheet!.contentView!)
        precondition(resultControls.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("2 skipped") },
                     "One final results sheet must summarize both skipped promises")
        resultControls.compactMap { $0 as? NSButton }.first { $0.title == "OK" }!.performClick(nil)
        waitUntil("Dismiss drag results") { window.attachedSheet == nil }
        outline.expandItem(outline.item(atRow: treeRow))
        waitUntil("Show recursive uploaded folder") { !controller.busy && outline.isItemExpanded(outline.item(atRow: treeRow)) }
        let nestedRow = row(named: "Nested")
        outline.expandItem(outline.item(atRow: nestedRow))
        waitUntil("Show recursive upload contents") { !controller.busy && outline.isItemExpanded(outline.item(atRow: nestedRow)) }
        try capture(window)
        try Data(contentsOf: URL(fileURLWithPath: "artifacts/verification/authenticated-browser-content.png")).write(to: URL(fileURLWithPath: "artifacts/verification/recursive-transfers.png"))
        print("PASS: multiple selection, recursive batches, empty folders, delayed file promises and retained conflict decisions")
        try checkPreviewNavigation(controller, outline: outline, root: root, downloads: downloads)
        controller.disconnect(nil)
        waitUntil("Disconnect") { !controller.busy && table.numberOfRows == 0 }
        controller.openConnection(nil)
        waitUntil("Forget host sheet") { window.attachedSheet != nil }
        let forgetSheet = window.attachedSheet!
        let forgetControls = descendants(forgetSheet.contentView!)
        forgetControls.compactMap { $0 as? NSButton }.first { $0.title == "Forget" }!.performClick(nil)
        precondition(history.hosts.isEmpty, "Forget must remove persisted host")
        precondition(forgetControls.compactMap { $0 as? NSTableView }.first!.numberOfRows == 0)
        forgetControls.compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }!.performClick(nil)
        waitUntil("Forget sheet dismissal") { window.attachedSheet == nil }
        window.performClose(nil)
        print("PASS: authenticated native connection sheet, navigation, save cancellation, exact download, existing-file preservation, error state, saved-folder reconnect, forget and disconnect")
    }

    private static func checkPreviewNavigation(_ controller: MainWindowController, outline: NSOutlineView,
                                               root: URL, downloads: DownloadHistory) throws {
        let window = controller.window!
        let fixture = root.appendingPathComponent("files/Preview navigation")
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent("A folder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent("B folder"), withIntermediateDirectories: true)
        let firstBytes = Data("First preview\n".utf8)
        let secondBytes = Data("Second preview\n".utf8)
        try firstBytes.write(to: fixture.appendingPathComponent("A folder/first.txt"))
        let secondFile = fixture.appendingPathComponent("second.txt")
        try secondBytes.write(to: secondFile)
        try Data(repeating: 65, count: 1_000_001).write(to: fixture.appendingPathComponent("third-large.txt"))
        try FileManager.default.createSymbolicLink(at: fixture.appendingPathComponent("between-link.txt"), withDestinationURL: secondFile)
        let historyCount = downloads.entries.count
        func row(_ name: String) -> Int {
            (0..<outline.numberOfRows).first {
                (outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == name
            }!
        }
        func select(_ name: String) { outline.selectRowIndexes(IndexSet(integer: row(name)), byExtendingSelection: false) }
        func panel(_ name: String) -> NSWindow {
            NSApp.windows.first { $0.isVisible && $0.title == name && $0.contentView is QLPreviewView }!
        }
        func waitPreview(_ name: String) {
            waitUntil("Preview \(name)") { !controller.busy && NSApp.windows.contains { $0.isVisible && $0.title == name && $0.contentView is QLPreviewView } }
        }
        func url(_ panel: NSWindow) -> URL { (panel.contentView as! QLPreviewView).previewItem.previewItemURL! }
        func arrow(_ panel: NSWindow, down: Bool) {
            panel.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: down ? "\u{f701}" : "\u{f700}",
                charactersIgnoringModifiers: down ? "\u{f701}" : "\u{f700}", isARepeat: false, keyCode: down ? 125 : 126)!)
        }
        func confirm(_ title: String) {
            descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == title }!.performClick(nil)
        }
        controller.refresh(nil)
        waitUntil("Navigation fixture appears") { !controller.busy }
        select("Preview navigation")
        controller.openSelected(nil)
        waitUntil("Open navigation fixture") { !controller.busy && outline.numberOfRows == 5 }
        outline.expandItem(outline.item(atRow: row("A folder")))
        waitUntil("Expand first preview folder") { !controller.busy && outline.numberOfRows == 6 }
        select("first.txt")
        controller.previewSelected(nil)
        waitPreview("first.txt")
        var first = panel("first.txt")
        first.setContentSize(NSSize(width: 610, height: 390))
        let frame = first.frame
        let originalURL = url(first)
        arrow(first, down: false)
        precondition(!controller.busy && outline.selectedRow == row("first.txt"), "Up at first file must not wrap or preview a folder")
        arrow(first, down: true)
        precondition(controller.busy && first.isVisible && FileManager.default.fileExists(atPath: originalURL.path))
        precondition(outline.selectedRow == row("second.txt"), "Skip the intervening folder and symbolic link")
        arrow(first, down: false)
        precondition(outline.selectedRow == row("second.txt"), "Busy preview must not start another navigation")
        waitPreview("second.txt")
        var second = panel("second.txt")
        precondition(second.frame == frame && tryBytes(url(second)) == secondBytes, "Preserve frame and retrieve the selected file")
        precondition(!FileManager.default.fileExists(atPath: originalURL.deletingLastPathComponent().path))
        arrow(second, down: false)
        waitPreview("first.txt")
        precondition(outline.selectedRow == row("first.txt"))
        // The outline also advances previews when it has keyboard focus.
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(outline)
        outline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
            isARepeat: false, keyCode: 125)!)
        waitPreview("second.txt")
        second = panel("second.txt")
        let secondURL = url(second)
        arrow(second, down: true)
        precondition(!controller.busy && window.attachedSheet != nil && second.isVisible, "Large file requires approval before transfer")
        arrow(second, down: false)
        precondition(outline.selectedRow == row("third-large.txt"), "Do not navigate while confirming")
        confirm("Cancel")
        waitUntil("Decline large navigation") { window.attachedSheet == nil }
        precondition(second.isVisible && FileManager.default.fileExists(atPath: secondURL.path), "Decline must preserve the existing preview")
        select("second.txt")
        arrow(second, down: true)
        confirm("Download and Preview")
        waitPreview("third-large.txt")
        let large = panel("third-large.txt")
        precondition(tryBytes(url(large)).count == 1_000_001)
        arrow(large, down: true)
        precondition(!controller.busy && large.isVisible, "Down at last file must not wrap")
        arrow(large, down: false)
        waitPreview("second.txt")
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-l", String(panel("second.txt").windowNumber), "artifacts/verification/preview-arrow-navigation.png"]
        try shot.run(); shot.waitUntilExit()
        precondition(shot.terminationStatus == 0)
        arrow(panel("second.txt"), down: false)
        waitPreview("first.txt")
        first = panel("first.txt")
        let retainedURL = url(first)
        try FileManager.default.removeItem(at: secondFile)
        arrow(first, down: true)
        waitUntil("Failed replacement preview") { !controller.busy && window.attachedSheet != nil }
        precondition(first.isVisible && tryBytes(retainedURL) == firstBytes, "Failed retrieval must preserve the previous preview")
        confirm("OK")
        waitUntil("Dismiss preview error") { window.attachedSheet == nil }
        try secondBytes.write(to: secondFile)
        select("first.txt")
        arrow(first, down: true)
        first.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: first.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53)!)
        waitUntil("Cancel replacement preview") { !controller.busy }
        precondition(first.isVisible && tryBytes(retainedURL) == firstBytes)
        select("first.txt")
        arrow(first, down: true)
        first.performClose(nil)
        waitUntil("Close during replacement preview") { !controller.busy }
        precondition(!NSApp.windows.contains { $0.isVisible && $0.contentView is QLPreviewView }, "Close must cancel pending preview without reopening it")
        precondition(!FileManager.default.fileExists(atPath: retainedURL.deletingLastPathComponent().path))
        precondition(downloads.entries.count == historyCount, "Preview navigation must not add download history")
        print("PASS: preview Up/Down, outline navigation, folder/symlink skipping, bounds, frame preservation, large-file approval/decline, errors, cancellation and cleanup")

    }

    private static func checkQueuedDrops(_ controller: MainWindowController, outline: NSOutlineView, root: URL) throws {
        let folder = root.appendingPathComponent("files")
        let marker = root.appendingPathComponent("upload-fault-mode")
        let payloadRow = (0..<outline.numberOfRows).first {
            (outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == "payload.bin"
        }!
        outline.selectRowIndexes(IndexSet(integer: payloadRow), byExtendingSelection: false)
        let heldDownload = root.appendingPathComponent("held-download.bin")
        try "hold-read".write(to: marker, atomically: true, encoding: .utf8)
        controller.retrieveSelection(to: heldDownload)
        let concurrent = root.appendingPathComponent("concurrent-upload")
        try Data([8, 9]).write(to: concurrent)
        controller.uploadFile(concurrent)
        let queued = root.appendingPathComponent("queued-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: queued, withIntermediateDirectories: false)
        controller.uploadFile(queued)
        try captureRendered(controller.window!, filename: "queued-file-drops.png")
        waitUntil("Parallel upload finishes before held download") {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("concurrent-upload").path)
        }
        precondition(!FileManager.default.fileExists(atPath: heldDownload.path))
        try FileManager.default.removeItem(at: marker)
        waitUntil("Queued folder finishes") { !controller.busy && FileManager.default.fileExists(atPath: folder.appendingPathComponent("queued-folder").path) }
        precondition(tryBytes(heldDownload) == tryBytes(folder.appendingPathComponent("payload.bin")))
        for attempt in 1...2 {
            let source = root.appendingPathComponent("held-\(attempt)")
            let target = folder.appendingPathComponent(source.lastPathComponent)
            try Data([1, 2, 3]).write(to: source)
            try "hold-close".write(to: marker, atomically: true, encoding: .utf8)
            controller.uploadFile(source)
            waitUntil("Held foreground upload") {
                descendants(controller.window!.contentView!).compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("Finishing upload…") }
            }
            let row = (0..<outline.numberOfRows).first {
                (outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == "payload.bin"
            }!
            let promise = controller.outlineView(outline, pasteboardWriterForItem: outline.item(atRow: row)!) as! RemoteFilePromise
            controller.finishFileDrag(operation: .copy)
            let destination = root.appendingPathComponent("promised-\(attempt)")
            var callbacks = 0
            promise.filePromiseProvider(promise, writePromiseTo: destination) { error in
                precondition(error == nil)
                Task { @MainActor in callbacks += 1 }
            }
            if attempt == 1 {
                waitUntil("Parallel Finder download before upload publishes") { callbacks == 1 }
                precondition(!FileManager.default.fileExists(atPath: target.path))
            }
            let extra = root.appendingPathComponent("queued-\(attempt)")
            try Data([4, 5]).write(to: extra)
            controller.uploadFiles([extra], to: Data(folder.appendingPathComponent("Empty folder").path.utf8))
            try FileManager.default.removeItem(at: marker)
            waitUntil("Queue drained") { !controller.busy && callbacks == 1 }
            precondition(tryBytes(destination) == tryBytes(folder.appendingPathComponent("payload.bin")))
            precondition(tryBytes(folder.appendingPathComponent("Empty folder/queued-\(attempt)")) == Data([4, 5]))
        }
        print("PASS: concurrent Finder promise, queued drops and serial fallback")
    }

    private static func checkUploadFinalization(_ controller: MainWindowController, root: URL) throws {
        let window = controller.window!
        controller.refresh(nil)
        waitUntil("Ready for upload finalization") { !controller.busy }
        let finishingSource = root.appendingPathComponent("finishing-upload.txt")
        try Data("Finalization fixture".utf8).write(to: finishingSource)
        let faultMode = root.appendingPathComponent("upload-fault-mode")
        try "delay".write(to: faultMode, atomically: true, encoding: .utf8)
        controller.uploadFile(finishingSource)
        waitUntil("Finishing upload status") {
            descendants(window.contentView!).compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("Finishing upload…") }
        }
        precondition(controller.busy)
        try capture(window)
        try captureRendered(window, filename: "upload-finishing-content.png")
        waitUntil("Finalized upload") { !controller.busy }
        precondition(window.attachedSheet == nil)
        let retrySource = root.appendingPathComponent("retry-upload.txt")
        try Data("Retry fixture".utf8).write(to: retrySource)
        try "drop".write(to: faultMode, atomically: true, encoding: .utf8)
        controller.uploadFile(retrySource)
        waitUntil("Lost close response") { !controller.busy && window.attachedSheet != nil }
        func press(_ title: String) {
            let button = descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first { $0.title == title }!
            button.performClick(nil)
        }
        // A destination appearing after failure must still require replacement approval.
        let retryTarget = root.appendingPathComponent("files/retry-upload.txt")
        try Data("Existing destination".utf8).write(to: retryTarget)
        press("Retry Failed Uploads…")
        waitUntil("Confirm upload retry") {
            window.attachedSheet.map { descendants($0.contentView!).compactMap { $0 as? NSButton }.contains { $0.title == "Retry Uploads" } } ?? false
        }
        press("Retry Uploads")
        waitUntil("Retry replacement approval") {
            window.attachedSheet.map { descendants($0.contentView!).compactMap { $0 as? NSButton }.contains { $0.title == "Replace" } } ?? false
        }
        let beforeApproval = try Data(contentsOf: retryTarget)
        precondition(beforeApproval == Data("Existing destination".utf8))
        press("Replace")
        waitUntil("Reconnect and retry upload") {
            !controller.busy && window.attachedSheet == nil && FileManager.default.fileExists(atPath: root.appendingPathComponent("files/retry-upload.txt").path)
        }
        let retriedBytes = try Data(contentsOf: root.appendingPathComponent("files/retry-upload.txt"))
        precondition(retriedBytes == Data("Retry fixture".utf8))
        let resumeSource = root.appendingPathComponent("resume-upload.bin")
        let resumeTarget = root.appendingPathComponent("files/resume-upload.bin")
        let resumeBytes = Data((0..<131_123).map { UInt8(truncatingIfNeeded: $0) })
        try resumeBytes.write(to: resumeSource)
        try "drop-write".write(to: faultMode, atomically: true, encoding: .utf8)
        controller.uploadFile(resumeSource)
        waitUntil("Interrupted write") { !controller.busy && window.attachedSheet != nil }
        try "verify-resumed-write".write(to: faultMode, atomically: true, encoding: .utf8)
        press("Show in Transfers")
        let transfers = NSApp.windows.first { $0.title == "Transfers — Retriever" }!
        try captureRendered(transfers, filename: "transfer-recovery.png")
        descendants(transfers.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Resume" }!.performClick(nil)
        waitUntil("Existing upload verification") {
            descendants(window.contentView!).compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("Checking existing upload") }
        }
        try captureRendered(window, filename: "upload-resume-verification.png")
        waitUntil("Resumed upload") { !controller.busy && window.attachedSheet == nil && FileManager.default.fileExists(atPath: resumeTarget.path) }
        precondition(!FileManager.default.fileExists(atPath: faultMode.path), "Expected a write at the retained partial length")
        let resumedBytes = try Data(contentsOf: resumeTarget)
        precondition(resumedBytes == resumeBytes)

        let outline = descendants(window.contentView!).compactMap { $0 as? NSOutlineView }.first!
        let payloadRow = (0..<outline.numberOfRows).first {
            (outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == "payload.bin"
        }!
        outline.selectRowIndexes(IndexSet(integer: payloadRow), byExtendingSelection: false)
        let pausedDownload = root.appendingPathComponent("paused-download.bin")
        try "delay-read".write(to: faultMode, atomically: true, encoding: .utf8)
        controller.retrieveSelection(to: pausedDownload)
        let pauseButton = descendants(window.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Pause" }!
        waitUntil("Pause enabled during download") { controller.busy && !pauseButton.isHidden }
        try captureRendered(window, filename: "transfer-pause.png")
        pauseButton.performClick(nil)
        waitUntil("Paused download") { !controller.busy && window.attachedSheet == nil }
        controller.showDownloads(nil)
        let historyTable = descendants(transfers.contentView!).compactMap { $0 as? NSTableView }.first!
        let row = (0..<historyTable.numberOfRows).first {
            (historyTable.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTextField)?.stringValue.contains("paused-download.bin") == true
        }!
        historyTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        descendants(transfers.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Resume" }!.performClick(nil)
        waitUntil("Download resumed from Transfers") { !controller.busy && FileManager.default.fileExists(atPath: pausedDownload.path) }
        outline.selectRowIndexes(IndexSet(integer: payloadRow), byExtendingSelection: false)
        let cancelledDownload = root.appendingPathComponent("cancelled-download.bin")
        try "delay-read".write(to: faultMode, atomically: true, encoding: .utf8)
        controller.retrieveSelection(to: cancelledDownload)
        waitUntil("Download waiting for response") { controller.busy && !FileManager.default.fileExists(atPath: faultMode.path) }
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        window.sendEvent(escape)
        waitUntil("Escape cancels download") { !controller.busy }
        precondition(window.attachedSheet == nil, "Cancellation must not block the file view with a sheet")
        precondition(!FileManager.default.fileExists(atPath: cancelledDownload.path))
        precondition(outline.isEnabled && window.firstResponder === outline)
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        precondition(outline.selectedRow == 0)
        let point = outline.convert(NSPoint(x: 50, y: outline.rect(ofRow: payloadRow).midY), to: nil)
        let rightClick = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        let context = outline.menu(for: rightClick)
        precondition(context != nil && outline.selectedRow == payloadRow)
        let reconnect = context!.items.first { $0.title == "Reconnect" }!
        precondition(controller.validateMenuItem(reconnect), "Interrupted protocol exchange must offer Reconnect")
        try captureRendered(window, filename: "cancelled-download-content.png")
        controller.reconnect(nil)
        waitUntil("Reconnect after Escape") { !controller.busy }
        precondition(window.attachedSheet == nil)
        controller.refresh(nil)
        waitUntil("Browse after cancelled download") { !controller.busy }
        print("PASS: verified upload resume, Escape cancellation, interactive file view, context menu and reconnect")
        print("PASS: finishing upload status, lost close response, explicit reconnect and retry")
    }

    private static func captureRendered(_ window: NSWindow, filename: String) throws {
        try capture(window)
        // Composite the native view bitmap over the window background: layer-backed
        // labels otherwise have transparent backgrounds in offscreen captures.
        let captured = NSImage(contentsOfFile: "artifacts/verification/authenticated-browser-content.png")!
        let rendered = NSImage(size: captured.size)
        rendered.lockFocus()
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: captured.size).fill()
        captured.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
        rendered.unlockFocus()
        try NSBitmapImageRep(data: rendered.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "artifacts/verification/" + filename))
    }

    private static func tryBytes(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
    private static func pump() {
        let deadline = Date().addingTimeInterval(0.1)
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }
    private static func waitUntil(_ reason: String, condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { pump() }
        precondition(condition(), "Timed out: \(reason)")
    }
    private static func capture(_ window: NSWindow) throws {
        let view = window.contentView!
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("Cannot render connected browser") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let directory = URL(fileURLWithPath: "artifacts/verification", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("authenticated-browser-content.png"))
    }
}
