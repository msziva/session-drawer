// Menu bar list of Claude Code sessions: what each one is, what it is doing, since when.
// Clicking a session brings its Terminal tab to front.
import AppKit
import UserNotifications

final class MenuBarController: NSObject, NSMenuDelegate {
    private let store = SessionStore()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var timer: Timer?
    private var watcher: TerminalWatcher?
    private let search = SearchFieldView()
    /// Separator above "Quit": session rows go between the search field and this.
    private var footer: NSMenuItem?
    private var tabTitles: [String: String] = [:]
    /// Sessions matching the current search, in list order.
    private var matches: [Session] = []
    /// The app that was active when the menu opened, and whether a session (or another app)
    /// was opened from it.
    private var previousApp: NSRunningApplication?
    private var openedSession = false
    /// Sessions that needed you at the last update, to spot the ones that no longer do.
    private var attentionIDs: Set<String> = []
    /// Whether the status item got its fixed width yet.
    private var lengthFixed = false

    override init() {
        super.init()
        menu.delegate = self
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        search.onChange = { [weak self] query in self?.fill(query: query) }
        search.onSubmit = { [weak self] in self?.openFirstMatch() }
        search.onCancel = { [weak self] in self?.menu.cancelTracking() }
        refresh()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Switching to a finished or waiting session's tab yourself also counts as seeing it.
        watcher = TerminalWatcher(
            isWanted: { [weak self] in
                guard let store = self?.store else { return false }
                return store.sessions.contains(where: store.needsAttention)
            },
            onFrontTab: { [weak self] tty in self?.markSeen(tty: tty) })
    }

    func markSeen(tty: String) {
        store.reload()
        for session in store.sessions where session.tty == tty {
            store.markSeen(session)
        }
        updateButton()
    }

    /// For a session without a tab (Claude Desktop): many share the empty tty.
    func markSeen(sessionId: String) {
        store.reload()
        for session in store.sessions where session.sessionId == sessionId {
            store.markSeen(session)
        }
        updateButton()
    }

    /// Brings a session to front and counts it as seen.
    private func openSession(_ session: Session) {
        openedSession = true
        session.focus()
        if let tty = session.tty, !tty.isEmpty {
            markSeen(tty: tty)
        } else {
            markSeen(sessionId: session.sessionId)
        }
    }

    private func refresh() {
        store.reload()
        updateButton()
    }

    private func updateButton() {
        dismissHandledNotifications()
        guard let button = statusItem.button else { return }
        let count = store.attentionCount
        if !lengthFixed {
            // Keep the natural width of the idle icon for good: a status item that changes
            // width moves every icon to its left.
            button.image = idleImage()
            if button.frame.width > 0 {
                statusItem.length = button.frame.width
                lengthFixed = true
            }
        }
        // The count goes inside the icon, so it takes no extra room.
        // Orange when a session waits for an answer from you, green when they only finished.
        let waiting = store.sessions.contains { $0.status == "waiting" && store.needsAttention($0) }
        button.image = count == 0 ? idleImage() : countImage(count, color: waiting ? .systemOrange : .systemGreen)
        // Idle, the icon follows the menu bar's colour; with a count it keeps its own.
        button.image?.isTemplate = count == 0
    }

    /// Both icons are this size: as tall as the icons around it in the menu bar (the
    /// "terminal" system symbol is lower than those).
    private static let iconSize = NSSize(width: 21, height: 17)

    /// A terminal screen with a prompt in it.
    private func idleImage() -> NSImage {
        let image = NSImage(size: Self.iconSize, flipped: false) { bounds in
            NSColor.black.setStroke()
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 3.5, yRadius: 3.5)
            outline.lineWidth = 1.5
            outline.stroke()
            let prompt = NSBezierPath()
            prompt.move(to: NSPoint(x: 5.5, y: 11.5))
            prompt.line(to: NSPoint(x: 9, y: 8.5))
            prompt.line(to: NSPoint(x: 5.5, y: 5.5))
            prompt.move(to: NSPoint(x: 10.5, y: 5.5))
            prompt.line(to: NSPoint(x: 15, y: 5.5))
            prompt.lineWidth = 1.5
            prompt.lineCapStyle = .round
            prompt.lineJoinStyle = .round
            prompt.stroke()
            return true
        }
        image.accessibilityDescription = "Claude sessions"
        return image
    }

    /// The screen of the terminal icon filled with colour, the count in it in place of the
    /// prompt: among the monochrome menu bar icons it is the one that stands out.
    private func countImage(_ count: Int, color: NSColor) -> NSImage {
        let image = NSImage(size: Self.iconSize, flipped: false) { bounds in
            let screen = bounds
            color.setFill()
            NSBezierPath(roundedRect: screen, xRadius: 4, yRadius: 4).fill()
            let text = String(min(count, 99))
            let font = NSFont.systemFont(ofSize: text.count > 1 ? 11 : 12.5, weight: .heavy)
            let string = NSAttributedString(string: text, attributes: [
                .font: font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): NSColor.white.cgColor])
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // Centre the drawn digits themselves: the line box has room for descenders the
            // digits do not have, so centring that leaves them off the middle.
            let line = CTLineCreateWithAttributedString(string)
            context.textPosition = .zero
            let ink = CTLineGetImageBounds(line, context)
            context.textPosition = CGPoint(x: screen.midX - ink.midX, y: screen.midY - ink.midY)
            CTLineDraw(line, context)
            return true
        }
        image.accessibilityDescription = "Claude sessions"
        return image
    }

    /// Removes the notification of a session once it no longer needs you: you opened it from
    /// the list or the notification, or answered it in Terminal.
    private func dismissHandledNotifications() {
        let current = Set(store.sessions.filter(store.needsAttention).map(\.sessionId))
        let handled = attentionIDs.subtracting(current)
        let added = current.subtracting(attentionIDs)
        attentionIDs = current
        if !handled.isEmpty {
            removeNotifications(of: handled)
            // The hook posts the notification a moment after it writes the state: one handled
            // this fast may not be delivered yet, so remove it once more.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                removeNotifications(of: handled.subtracting(attentionIDs))
            }
        }
        // A session that finished just now may already have its tab in front: the tab switch
        // came before this list knew there was something to mark.
        if !added.isEmpty { watcher?.scheduleCheck(force: true) }
    }

    private func removeNotifications(of sessionIDs: Set<String>) {
        guard !sessionIDs.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: sessionIDs.map { "session-" + $0 })
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        store.reload()
        updateButton()
        menu.removeAllItems()
        tabTitles = Terminal.tabTitles()

        let searchItem = NSMenuItem()
        searchItem.view = search
        search.clear()
        menu.addItem(searchItem)

        footer = NSMenuItem.separator()
        menu.addItem(footer!)
        // The two settings of the list switch in place and the list follows at once: a plain
        // menu item would close the menu.
        let grouping = NSMenuItem()
        grouping.view = ToggleRowView(title: "Group by Folder", isOn: groupByFolder) { [weak self] isOn in
            guard let self else { return }
            groupByFolder = isOn
            fill(query: search.text)
        }
        menu.addItem(grouping)
        let arrows = NSMenuItem()
        arrows.view = ToggleRowView(title: "Colored Arrows", isOn: colorArrows) { [weak self] isOn in
            guard let self else { return }
            colorArrows = isOn
            fill(query: search.text)
        }
        menu.addItem(arrows)
        let notifications = NSMenuItem(title: "Notification Settings…",
                                       action: #selector(openNotificationSettings), keyEquivalent: "")
        notifications.target = self
        menu.addItem(notifications)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Session Drawer",
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        fill(query: "")

        // Size the menu for every session row, collapsed or filtered out, so opening a group or
        // searching does not widen it (a wider menu gets moved left on screen).
        // The widest a row gets is under a group that is not its own folder: indented, and
        // with the folder name.
        let widest = store.sessions.compactMap { item(for: $0, under: "").attributedTitle?.size().width }.max() ?? 0
        menu.minimumWidth = max(widest + 40, 300)
    }

    /// Whether the top of the menu is grouped by folder (the default) or one flat list.
    private var groupByFolder: Bool {
        get { UserDefaults.standard.object(forKey: "groupByFolder") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "groupByFolder") }
    }

    /// Whether each group's arrow has the group's own colour (the default) or the text's.
    private var colorArrows: Bool {
        get { UserDefaults.standard.object(forKey: "colorArrows") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colorArrows") }
    }

    /// Whether and how notifications show is the system's setting: open it for this app.
    @objc private func openNotificationSettings() {
        // System Settings comes to front: do not hand the focus back to the app before it.
        openedSession = true
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// A text field in a menu only takes typing while its app is active, but a menu bar menu
    /// opens without activating it, and activating while it is open closes it. So activate
    /// first and open the menu once that is done. The app that was active gets the focus back.
    @objc private func statusItemClicked() {
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        if NSApp.isActive { showMenu(); return }
        var shown = false
        var observer: NSObjectProtocol?
        let show = { [weak self] in
            guard !shown else { return }
            shown = true
            if let observer { NotificationCenter.default.removeObserver(observer) }
            self?.showMenu()
        }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in show() }
        NSApp.activate(ignoringOtherApps: true)
        // Open it anyway if the activation does not come through.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { show() }
    }

    private func showMenu() {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func menuWillOpen(_ menu: NSMenu) {
        openedSession = false
        // The menu runs its own event loop while open; focus the field from inside it.
        RunLoop.main.perform(inModes: [.eventTracking, .default]) { [search] in
            search.focus()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        // The chosen row's action runs after this; let it go first.
        DispatchQueue.main.async { [self] in
            guard !openedSession, let previousApp else { return }
            if #available(macOS 14.0, *) { NSApp.yieldActivation(to: previousApp) }
            previousApp.activate()
        }
    }

    /// Replaces the rows between the search field and the footer: the grouped list when the
    /// query is empty, otherwise every session that matches it.
    private func fill(query: String) {
        guard let footer else { return }
        while menu.items.count > 1, menu.items[1] !== footer { menu.removeItem(at: 1) }
        var rows: [NSMenuItem] = []
        let words = normalize(query).split(separator: " ").map(String.init)

        if !words.isEmpty {
            matches = store.sessions.filter { session in
                let text = normalize(searchText(session))
                return words.allSatisfy { text.contains($0) }
            }
            rows = matches.map { item(for: $0) }
            if rows.isEmpty { rows = [disabled("No matching sessions")] }
        } else {
            matches = []
            let groups = group(store.sessions)
            if groups.current.isEmpty {
                rows = [disabled("No active sessions today")]
            } else {
                rows = groupByFolder ? folderRows(groups.current) : groups.current.map { item(for: $0) }
            }

            // Earlier sessions sit in groups that start collapsed and open in place;
            // using a session again moves it back to the top.
            let collapsed = groups.collapsed.filter { !$0.sessions.isEmpty }
            if !collapsed.isEmpty { rows.append(.separator()) }
            for (title, sessions) in collapsed {
                rows += section(title: "\(title)  (\(sessions.count))", items: sessions.map { item(for: $0) })
            }
        }
        for (offset, row) in rows.enumerated() { menu.insertItem(row, at: 1 + offset) }
    }

    /// A header row, and the rows it opens and closes in place. `onChange` hears whether it
    /// is open after each time it was opened or closed.
    private func section(title: String, detail: String = "", indent: String = "", arrowColor: NSColor? = nil,
                         toolTip: String? = nil, expanded: Bool = false, items: [NSMenuItem],
                         onChange: ((Bool) -> Void)? = nil) -> [NSMenuItem] {
        let header = NSMenuItem()
        let view = GroupHeaderView(title: title, detail: detail, indent: indent, arrowColor: arrowColor,
                                   isExpanded: expanded)
        view.toolTip = toolTip
        header.view = view
        view.onToggle = { [unowned view, weak menu, weak header] in
            guard let menu, let header else { return }
            if view.isExpanded {
                for (offset, item) in items.enumerated() {
                    menu.insertItem(item, at: menu.index(of: header) + 1 + offset)
                }
            } else {
                for item in items {
                    // A group inside this one takes its own rows along.
                    (item.view as? GroupHeaderView)?.collapse()
                    if item.menu != nil { menu.removeItem(item) }
                }
            }
            onChange?(view.isExpanded)
        }
        return expanded ? [header] + items : [header]
    }

    /// Indent of the rows under a folder header.
    private static let folderIndent = "     "

    /// Waiting, finished and not looked at yet, or working: what an open folder shows.
    private func isProminent(_ session: Session) -> Bool {
        store.needsAttention(session) || session.status == "working" || session.status == "waiting"
    }

    /// The group of each folder that has a live session: the folder itself when several
    /// sessions run in it, otherwise its parent folder, which gathers the sessions that run
    /// alone in theirs (and those that run in the parent itself). A home folder gathers
    /// nothing. Counted over all live sessions, not only those at the top of the menu, so a
    /// session does not change groups as the others in its folder grow old.
    private func groupPaths() -> [String: String] {
        var count: [String: Int] = [:]
        var noGroup: Set<String> = [NSHomeDirectory(), "/", ""]
        for session in store.sessions where !session.isEnded {
            if let cwd = session.cwd, !cwd.isEmpty { count[cwd, default: 0] += 1 }
            if let home = session.home { noGroup.insert(home) }
        }
        func parent(_ folder: String) -> String? {
            let parent = (folder as NSString).deletingLastPathComponent
            return noGroup.contains(parent) ? nil : parent
        }
        let gathering = Set(count.filter { $0.value == 1 }.keys.compactMap(parent))
        var paths: [String: String] = [:]
        for (folder, sessions) in count {
            let own = sessions > 1 || gathering.contains(folder)
            paths[folder] = own ? folder : parent(folder) ?? folder
        }
        return paths
    }

    /// Groups you opened by hand, by path. Such a group stays open, with all its sessions
    /// listed, until you close it by hand, whatever happens in it meanwhile.
    private var openedGroups: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "openedGroups") ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "openedGroups") }
    }

    /// For a group's header and its "more" row: opening either by hand keeps the group open,
    /// closing either ends that.
    private func keepOpen(_ group: String) -> (Bool) -> Void {
        { [weak self] isOpen in
            guard let self else { return }
            var groups = openedGroups
            if isOpen { groups.insert(group) } else { groups.remove(group) }
            openedGroups = groups
        }
    }

    /// Colours of the groups' arrows, to tell the groups apart. None of the colours that mean
    /// a state (green, orange).
    private static let groupColors: [NSColor] = [
        .systemBlue, .systemPurple, .systemPink, .systemBrown, .systemTeal, .systemIndigo, .systemGray]

    /// A group keeps the colour it got first; a new one takes a colour that no group in the
    /// list has, while there is one.
    private func groupColors(for groups: [String]) -> [String: NSColor] {
        var saved = UserDefaults.standard.dictionary(forKey: "groupColors") as? [String: Int] ?? [:]
        var used = Set(groups.compactMap { saved[$0] })
        let known = saved.count
        for group in groups where saved[group] == nil {
            let index = Self.groupColors.indices.first { !used.contains($0) } ?? saved.count % Self.groupColors.count
            saved[group] = index
            used.insert(index)
        }
        if saved.count != known { UserDefaults.standard.set(saved, forKey: "groupColors") }
        var colors: [String: NSColor] = [:]
        for group in groups {
            colors[group] = Self.groupColors[(saved[group] ?? 0) % Self.groupColors.count]
        }
        return colors
    }

    /// The top of the menu, in groups by folder (see `groupPaths`). Each group gets a header
    /// that sums its sessions up: open while one of them waits, has finished unseen or works,
    /// otherwise closed to that one line. An open group shows those sessions, and keeps the
    /// rest behind a "more" row once there are two of them. Sessions come sorted by urgency,
    /// so the groups follow their most urgent session.
    private func folderRows(_ sessions: [Session]) -> [NSMenuItem] {
        let paths = groupPaths()
        var order: [String] = []
        var byFolder: [String: [Session]] = [:]
        for session in sessions {
            let key = session.cwd.flatMap { paths[$0] } ?? ""
            if byFolder[key] == nil { order.append(key) }
            byFolder[key, default: []].append(session)
        }
        let colors = colorArrows ? groupColors(for: order.filter { !$0.isEmpty }) : [:]
        let opened = openedGroups
        var rows: [NSMenuItem] = []
        for key in order {
            let members = byFolder[key] ?? []
            guard !key.isEmpty else {  // folder unknown
                rows += members.map { item(for: $0) }
                continue
            }
            let prominent = members.filter(isProminent)
            let quiet = members.filter { !isProminent($0) }
            var counts: [String: Int] = [:]
            for session in members {
                // Finished ones count together, seen or not: the green mark is for the session
                // rows that want a look, and a header wearing it reads as one more of those.
                let icon = describe(session).0
                counts[icon == "✅" ? "✔︎" : icon, default: 0] += 1
            }
            var summary = ["⏳", "◐", "✔︎", "✳"].compactMap { icon in
                counts[icon].map { "\(icon) \($0)" }
            }
            if prominent.isEmpty, let newest = members.map(\.updatedAt).max() { summary.append(ago(newest)) }

            let pinned = opened.contains(key)
            var items = members.map { item(for: $0, under: key) }
            if !pinned, !prominent.isEmpty, quiet.count > 1 {
                items = prominent.map { item(for: $0, under: key) }
                    + section(title: "\(quiet.count) more", indent: Self.folderIndent,
                              items: quiet.map { item(for: $0, under: key) }, onChange: keepOpen(key))
            }
            rows += section(title: (key as NSString).lastPathComponent,
                            detail: summary.joined(separator: " · "), arrowColor: colors[key],
                            toolTip: key, expanded: pinned || !prominent.isEmpty, items: items,
                            onChange: keepOpen(key))
        }
        return rows
    }

    /// Opens the first match (Return in the search field).
    private func openFirstMatch() {
        guard let session = matches.first(where: { !$0.isEnded }) else { return }
        menu.cancelTracking()
        openSession(session)
    }

    private func searchText(_ session: Session) -> String {
        [session.label, tabTitle(session), session.cwd, session.account,
         session.lastPrompt, session.lastAnswer, session.message]
            .compactMap { $0 }.joined(separator: " ")
    }

    /// Case and accent insensitive, so "fozes" finds "Főzés".
    private func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private func tabTitle(_ session: Session) -> String? {
        session.tty.flatMap { tabTitles[$0] }
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Top of the menu: active today, waiting for you or working, however old.
    /// The rest goes into calendar groups by last activity (weeks start on Monday), and
    /// closed sessions into their own group.
    private func group(_ sessions: [Session]) -> (current: [Session], collapsed: [(title: String, sessions: [Session])]) {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        let now = Date()
        let today = calendar.startOfDay(for: now).timeIntervalSince1970
        let yesterday = today - 86400
        let week = calendar.dateInterval(of: .weekOfYear, for: now)?.start.timeIntervalSince1970 ?? yesterday

        var current: [Session] = []
        var (yesterdays, thisWeek, older, closed) = ([Session](), [Session](), [Session](), [Session]())
        for session in sessions {
            if session.isEnded {
                closed.append(session)
            } else if store.needsAttention(session) || session.status == "working" || session.updatedAt >= today {
                current.append(session)
            } else if session.updatedAt >= yesterday {
                yesterdays.append(session)
            } else if session.updatedAt >= week {
                thisWeek.append(session)
            } else {
                older.append(session)
            }
        }
        return (current, [("Yesterday", yesterdays), ("Earlier this week", thisWeek),
                          ("Older", older), ("Closed", closed)])
    }

    /// `group`: the path of the group the row sits under, indented. It then names its folder
    /// only when that is not the group's own.
    private func item(for session: Session, under group: String? = nil) -> NSMenuItem {
        let tabTitle = tabTitle(session)
        let indent = group != nil ? Self.folderIndent : ""
        let item = NSMenuItem(title: "", action: #selector(open(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = session.sessionId
        item.isEnabled = !session.isEnded

        let name = session.label ?? tabTitle ?? session.folder
        let (icon, state) = describe(session)

        let text = NSMutableAttributedString()
        let titleFont = NSFont.menuFont(ofSize: 0)
        let detailFont = NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)
        let primary: NSColor = session.isEnded ? .tertiaryLabelColor : .labelColor
        let secondary: NSColor = session.isEnded ? .tertiaryLabelColor : .secondaryLabelColor

        text.append(NSAttributedString(string: "\(indent)\(icon)  \(truncate(name, 60))", attributes: [
            .font: NSFont.boldSystemFont(ofSize: titleFont.pointSize), .foregroundColor: primary]))
        var meta = "   \(state) · \(ago(session.updatedAt))"
        if session.cwd != group, session.label != nil || tabTitle != nil {
            meta += " · \(truncateMiddle(session.folder, 24))"
        }
        if let account = session.account { meta += " · \(account)" }
        text.append(NSAttributedString(string: meta, attributes: [
            .font: detailFont, .foregroundColor: secondary]))

        var details: [String] = []
        if let prompt = session.lastPrompt, !prompt.isEmpty {
            details.append("› " + truncate(prompt, 90))
        }
        if session.status == "waiting", let message = session.message {
            details.append("⏳ " + truncate(message, 90))
        } else if let answer = session.lastAnswer, !answer.isEmpty {
            details.append("⤷ " + truncate(answer, 90))
        }
        for line in details {
            text.append(NSAttributedString(string: "\n      " + indent + line, attributes: [
                .font: detailFont, .foregroundColor: secondary]))
        }

        item.attributedTitle = text
        if let started = session.startedAt {
            item.toolTip = "Started \(ago(started)) ago · \(session.cwd ?? "")"
        }
        return item
    }

    private func describe(_ session: Session) -> (String, String) {
        if session.isEnded { return ("⚪", "ended") }
        switch session.status {
        case "waiting": return ("⏳", "waiting for you")
        case "working": return ("◐", "working")
        case "done": return store.isSeen(session) ? ("✔︎", "done") : ("✅", "done")
        default: return ("✳", "ready")
        }
    }

    @objc private func open(_ sender: NSMenuItem) {
        let id = sender.representedObject as? String ?? ""
        guard let session = store.sessions.first(where: { $0.sessionId == id }) else { return }
        openSession(session)
    }

    private func ago(_ timestamp: Double) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince1970 - timestamp))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86400)d"
        }
    }

    private func truncate(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    /// "drive-download-20261027T193805Z-1-001" -> "drive-download…5Z-1-001"
    private func truncateMiddle(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        let tail = (limit - 1) / 3
        return String(text.prefix(limit - 1 - tail)) + "…" + String(text.suffix(tail))
    }
}

/// Group header inside the menu: clicking it opens or closes the group in place,
/// without closing the menu.
final class GroupHeaderView: NSView {
    var onToggle: (() -> Void)?
    private(set) var isExpanded: Bool
    private let title: String
    /// Shown after the title, smaller and dimmed.
    private let detail: String
    /// Spaces before the arrow, for a group inside another one.
    private let indent: String
    /// Colour of the arrow, to tell the groups apart; nil for the text's colour.
    private let arrowColor: NSColor?
    private var isHighlighted = false
    private let label = NSTextField(labelWithString: "")

    init(title: String, detail: String = "", indent: String = "", arrowColor: NSColor? = nil,
         isExpanded: Bool = false) {
        self.title = title
        self.detail = detail
        self.indent = indent
        self.arrowColor = arrowColor
        self.isExpanded = isExpanded
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        autoresizingMask = [.width]
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 14, y: 3, width: 256, height: 16)
        label.autoresizingMask = [.width]
        addSubview(label)
        updateLabel()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = enclosingMenuItem?.isHighlighted ?? false
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        if highlighted != isHighlighted {
            isHighlighted = highlighted
            updateLabel()
        }
    }

    override func mouseUp(with event: NSEvent) {
        toggle()
    }

    /// Closes the group if it is open.
    func collapse() {
        if isExpanded { toggle() }
    }

    private func toggle() {
        isExpanded.toggle()
        updateLabel()
        onToggle?()
    }

    private func updateLabel() {
        // The indent in the session rows' title font, so the arrow lines up with their icons.
        let text = NSMutableAttributedString(string: indent, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize)])
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: isHighlighted ? NSColor.selectedMenuItemTextColor : NSColor.labelColor]
        // The full-size triangles (the small ones, ▸ ▾, carry too little of the group's colour),
        // a little under the title's size and lifted to its middle. U+FE0E keeps ▶ from
        // turning into the emoji.
        var arrowAttributes = titleAttributes
        arrowAttributes[.font] = NSFont.menuFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize - 2)
        arrowAttributes[.baselineOffset] = 1
        if let arrowColor, !isHighlighted { arrowAttributes[.foregroundColor] = arrowColor }
        text.append(NSAttributedString(string: isExpanded ? "▼" : "▶\u{FE0E}", attributes: arrowAttributes))
        text.append(NSAttributedString(string: "  " + title, attributes: titleAttributes))
        if !detail.isEmpty {
            text.append(NSAttributedString(string: "   " + detail, attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: isHighlighted ? NSColor.selectedMenuItemTextColor : NSColor.secondaryLabelColor]))
        }
        label.attributedStringValue = text
    }
}

/// A setting in the menu, with a tick at the right while it is on. Clicking it switches it in
/// place, without closing the menu.
final class ToggleRowView: NSView {
    private var isOn: Bool
    private let onToggle: (Bool) -> Void
    private var isHighlighted = false
    private let label = NSTextField(labelWithString: "")
    private let tick = NSTextField(labelWithString: "")

    init(title: String, isOn: Bool, onToggle: @escaping (Bool) -> Void) {
        self.isOn = isOn
        self.onToggle = onToggle
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        autoresizingMask = [.width]
        label.stringValue = title
        label.frame = NSRect(x: 14, y: 3, width: 222, height: 16)
        label.autoresizingMask = [.width]
        tick.alignment = .right
        tick.frame = NSRect(x: 246, y: 3, width: 20, height: 16)
        tick.autoresizingMask = [.minXMargin]
        for field in [label, tick] {
            field.font = NSFont.menuFont(ofSize: 0)
            addSubview(field)
        }
        update()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = enclosingMenuItem?.isHighlighted ?? false
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        if highlighted != isHighlighted {
            isHighlighted = highlighted
            update()
        }
    }

    override func mouseUp(with event: NSEvent) {
        isOn.toggle()
        update()
        onToggle(isOn)
    }

    private func update() {
        tick.stringValue = isOn ? "✓" : ""
        let color: NSColor = isHighlighted ? .selectedMenuItemTextColor : .labelColor
        label.textColor = color
        tick.textColor = color
    }
}

/// Search field at the top of the menu. Typing filters the session rows, Return opens the first
/// match, Escape clears the field (or closes the menu when it is empty).
final class SearchFieldView: NSView, NSSearchFieldDelegate {
    var onChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    private let field = NSSearchField()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
        autoresizingMask = [.width]
        field.frame = NSRect(x: 12, y: 5, width: 276, height: 22)
        field.autoresizingMask = [.width]
        field.placeholderString = "Search sessions"
        field.sendsSearchStringImmediately = true
        field.delegate = self
        // The clear (x) button only sends the action, not a text change.
        field.target = self
        field.action = #selector(searchChanged)
        addSubview(field)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var text: String { field.stringValue }

    func clear() { field.stringValue = "" }

    func focus() { window?.makeFirstResponder(field) }

    func controlTextDidChange(_ notification: Notification) {
        onChange?(field.stringValue)
    }

    @objc private func searchChanged() {
        onChange?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onSubmit?()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if field.stringValue.isEmpty {
                onCancel?()
            } else {
                clear()
                onChange?("")
            }
            return true
        default:
            return false
        }
    }
}
