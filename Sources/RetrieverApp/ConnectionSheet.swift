import AppKit
import RetrieverCore

@MainActor
final class ConnectionSheet: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let history: ConnectionHistory
    private let alert = NSAlert()
    private let recents = NSTableView()
    private let newConnection = NSButton(title: "New Connection", target: nil, action: nil)
    private let emptyRecents = NSTextField(labelWithString: "No recent connections")
    private let forget = NSButton(title: "Forget", target: nil, action: nil)
    private let host = NSTextField(string: "")
    private let user = NSTextField(string: NSUserName())
    private let port = NSTextField(string: "22")
    private let folder = NSTextField(string: "")
    private var savedHosts: [SavedHost] = []
    private var selectedHost: SavedHost?

    init(history: ConnectionHistory) {
        self.history = history
        super.init()
        alert.messageText = "Open SFTP Connection"
        alert.informativeText = "Successful connections are saved on this Mac. Passwords are never saved."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        recents.setAccessibilityLabel("Recent connections")
        recents.headerView = nil
        recents.rowHeight = 38
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Connection"))
        recents.addTableColumn(column)
        recents.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        recents.dataSource = self
        recents.delegate = self
        recents.target = self
        recents.doubleAction = #selector(connectRecent(_:))
        let scroll = NSScrollView()
        scroll.documentView = recents
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.widthAnchor.constraint(equalToConstant: 236).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 188).isActive = true

        newConnection.target = self
        newConnection.action = #selector(startNewConnection(_:))
        forget.target = self
        forget.action = #selector(forgetHost(_:))
        forget.setAccessibilityLabel("Forget selected host")
        emptyRecents.textColor = .secondaryLabelColor
        let actions = NSStackView(views: [newConnection, forget])
        actions.spacing = 8
        let recentHeading = NSTextField(labelWithString: "Recent connections")
        recentHeading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let sidebar = NSStackView(views: [recentHeading, scroll, emptyRecents, actions])
        sidebar.orientation = .vertical
        sidebar.alignment = .leading
        sidebar.spacing = 8
        sidebar.widthAnchor.constraint(equalToConstant: 236).isActive = true
        let fields = NSStackView()
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        host.placeholderString = "Server hostname"
        folder.placeholderString = "Server home folder"
        folder.lineBreakMode = .byTruncatingMiddle
        for (label, field) in [("Server", host), ("Username", user), ("Port", port), ("Remote folder", folder)] {
            field.setAccessibilityLabel(label)
            field.delegate = self
            fields.addArrangedSubview(NSTextField(labelWithString: label))
            fields.addArrangedSubview(field)
            field.widthAnchor.constraint(equalToConstant: 270).isActive = true
        }
        let note = NSTextField(wrappingLabelWithString: "Reconnect where you left off, or leave Remote folder empty to start at home.")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.widthAnchor.constraint(equalToConstant: 270).isActive = true
        fields.addArrangedSubview(note)
        let split = NSStackView(views: [sidebar, fields])
        split.alignment = .top
        split.spacing = 20
        split.frame = NSRect(origin: .zero, size: split.fittingSize)
        alert.accessoryView = split
        reload()
    }

    private func reload() {
        savedHosts = history.hosts
        recents.reloadData()
        emptyRecents.isHidden = !savedHosts.isEmpty
        if savedHosts.isEmpty {
            recents.deselectAll(nil)
        } else {
            recents.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            recents.scrollRowToVisible(0)
        }
        populate(from: savedHosts.first)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { savedHosts.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let record = savedHosts[row]
        let settings = record.settings
        let host = settings.host.contains(":") ? "[\(settings.host)]" : settings.host
        let address = "\(settings.username)@\(host)" + (settings.port == 22 ? "" : ":\(settings.port)")
        let path = String(decoding: record.lastPath, as: UTF8.self)
        let label = NSTextField(labelWithString: address)
        label.lineBreakMode = .byTruncatingMiddle
        let detail = NSTextField(labelWithString: path)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingHead
        let cell = NSTableCellView()
        let labels = NSStackView(views: [label, detail])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        labels.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(labels)
        NSLayoutConstraint.activate([
            labels.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            labels.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            labels.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor)
        ])
        cell.toolTip = "\(address)\n\(path)"
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let index = recents.selectedRow
        if savedHosts.indices.contains(index) {
            populate(from: savedHosts[index])
        }
    }

    @objc private func startNewConnection(_ sender: Any?) {
        recents.deselectAll(nil)
        populate(from: nil)
        alert.window.makeFirstResponder(host)
    }

    @objc private func connectRecent(_ sender: Any?) {
        guard recents.clickedRow >= 0 else { return }
        alert.buttons[0].performClick(nil)
    }

    private func populate(from record: SavedHost?) {
        selectedHost = record
        host.stringValue = selectedHost?.settings.host ?? ""
        user.stringValue = selectedHost?.settings.username ?? NSUserName()
        port.stringValue = selectedHost.map { String($0.settings.port) } ?? "22"
        folder.stringValue = selectedHost.map { String(decoding: $0.lastPath, as: UTF8.self) } ?? ""
        forget.isEnabled = selectedHost != nil
    }

    @objc private func forgetHost(_ sender: Any?) {
        guard let selectedHost else { return }
        history.forget(selectedHost.settings)
        reload()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field !== folder else { return }
        // A changed identity must not inherit another server/account's folder.
        selectedHost = nil
        recents.deselectAll(nil)
        forget.isEnabled = false
        folder.stringValue = ""
    }

    func present(on window: NSWindow, completion: @escaping (ConnectionSettings?, Data?) -> Void) {
        alert.window.initialFirstResponder = selectedHost == nil ? host : recents
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else { completion(nil, nil); return }
            do {
                let settings = try ConnectionSettings(host: host.stringValue, username: user.stringValue, port: port.stringValue)
                let path: Data?
                if let selectedHost, settings == selectedHost.settings,
                   folder.stringValue == String(decoding: selectedHost.lastPath, as: UTF8.self) {
                    path = selectedHost.lastPath // Preserve filenames that aren't UTF-8.
                } else {
                    path = folder.stringValue.isEmpty ? nil : Data(folder.stringValue.utf8)
                }
                completion(settings, path)
            } catch {
                let failure = NSAlert(error: error)
                failure.beginSheetModal(for: window) { [weak self] _ in
                    self?.present(on: window, completion: completion)
                }
            }
        }
    }
}
