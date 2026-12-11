// AgentBeacon: показывает в строке меню, какой чат Claude или Gemini закончил задачу или ждёт ответа.
// Только читает локальные файлы состояния. Без хуков и без сети. Сборка: sh build.sh
import AppKit
import ServiceManagement
import SQLite3

enum State: String { case running, waiting, idle }

struct Chat {
    let key: String
    let agent: String
    let title: String
    let state: State
    // Ссылка на конкретный чат, если приложение её понимает.
    var link: String? = nil
    // Чат уже открывали после того, как он начал ждать.
    var seen = false
    // Когда чат последний раз открывали в приложении (только Claude).
    var focused = 0.0
    // Проект, в котором идёт чат; пусто, если чат без папки.
    var project: String? = nil

    var name: String { name(60, 60) }
    func name(_ projectMax: Int, _ titleMax: Int) -> String {
        (project.map { short($0, projectMax) + " / " } ?? "") + short(title, titleMax)
    }
}

// Подмена домашней папки нужна только для проверки на фиктивных данных.
let home = ProcessInfo.processInfo.environment["AGENTBEACON_HOME"] ?? NSHomeDirectory()

// Отпечаток файла (время изменения и размер): пока он тот же, файл не перечитываем.
struct Stamp: Equatable { var mtime = 0.0; var size: Int64 = 0 }

func stamp(_ path: String) -> Stamp {
    var info = Darwin.stat()
    guard stat(path, &info) == 0 else { return Stamp() }
    return Stamp(mtime: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9,
                 size: Int64(info.st_size))
}

func json(_ path: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func list(_ path: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: path))?.map { path + "/" + $0 } ?? []
}

// MARK: - Проект

// Имя как в боковой панели Claude: репозиторий из origin, иначе название папки.
var projectNames: [String: String] = [:]

func projectName(_ folder: String) -> String? {
    // Рабочая копия внутри проекта относится к самому проекту.
    let path = folder.components(separatedBy: "/.claude/worktrees/")[0]
    if path.isEmpty || path == home || path.contains("/scratch-workspaces/") { return nil }
    if let hit = projectNames[path] { return hit }
    var name = (path as NSString).lastPathComponent
    // Защищённые macOS папки не читаем, чтобы не появлялся запрос доступа.
    let guarded = ["Desktop", "Documents", "Downloads"].contains { path.hasPrefix(home + "/" + $0 + "/") }
    if !guarded, let config = try? String(contentsOfFile: path + "/.git/config", encoding: .utf8),
       let origin = config.range(of: "[remote \"origin\"]"),
       let line = config[origin.upperBound...].split(whereSeparator: \.isNewline)
           .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("url") }),
       var repo = line.split(whereSeparator: { "/:= \t".contains($0) }).last.map(String.init) {
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        if !repo.isEmpty { name = repo }
    }
    projectNames[path] = name
    return name
}

// MARK: - Claude

final class ClaudeSource {
    private struct Meta { let stamp: Stamp; let title: String?; let asksUser: Bool; let focused: Double; let edge: Double; let folder: String }
    private var metaPaths: [String: String] = [:]
    private var metaCache: [String: Meta] = [:]
    private var sessionCache: [String: (Stamp, [String: Any])] = [:]

    private func session(_ path: String) -> [String: Any]? {
        let now = stamp(path)
        if let hit = sessionCache[path], hit.0 == now { return hit.1 }
        guard let value = json(path) else { return sessionCache[path]?.1 }
        sessionCache[path] = (now, value)
        return value
    }

    private func metaPath(_ hostId: String) -> String? {
        if let path = metaPaths[hostId] { return path }
        for account in list(home + "/Library/Application Support/Claude/claude-code-sessions") {
            for org in list(account) {
                let path = org + "/" + hostId + ".json"
                if FileManager.default.fileExists(atPath: path) {
                    metaPaths[hostId] = path
                    return path
                }
            }
        }
        return nil
    }

    private func meta(_ hostId: String) -> Meta? {
        guard let path = metaPath(hostId) else { return nil }
        let now = stamp(path)
        if let hit = metaCache[path], hit.stamp == now { return hit }
        guard let data = json(path) else { return metaCache[path] }
        let value = Meta(stamp: now, title: data["title"] as? String, asksUser: asksUser(data),
                         focused: data["lastFocusedAt"] as? Double ?? 0,
                         edge: data["lastTurnEdgeAt"] as? Double ?? 0,
                         folder: data["originCwd"] as? String ?? data["cwd"] as? String ?? "")
        metaCache[path] = value
        return value
    }

    // Ход закончен, но Claude задал вопрос и без ответа не продолжит.
    private func asksUser(_ meta: [String: Any]) -> Bool {
        if let wrap = meta["turnWrapUp"] as? [String: Any], let need = wrap["needsUser"],
           !(need is NSNull), (need as? Bool) != false { return true }
        if let summary = meta["postTurnSummary"] as? [String: Any],
           summary["status_category"] as? String == "blocked",
           summary["summarizes_uuid"] as? String == meta["lastAssistantUuid"] as? String { return true }
        return false
    }

    func poll() -> [Chat] {
        list(home + "/.claude/sessions").filter { $0.hasSuffix(".json") }.compactMap { path in
            guard let s = session(path),
                  let pid = s["pid"] as? Int, kill(pid_t(pid), 0) == 0,
                  s["kind"] as? String == "interactive",
                  let id = s["sessionId"] as? String,
                  let status = s["status"] as? String else { return nil }
            let host = s["hostSessionId"] as? String
            let info = host.flatMap(meta)
            let title = info?.title ?? s["name"] as? String ?? "Без названия"
            var state: State = status == "busy" ? .running : status == "waiting" ? .waiting : .idle
            if state == .idle, info?.asksUser == true { state = .waiting }
            // Время просмотра сравниваем с моментом, когда чат остановился.
            let since = max(info?.edge ?? 0, s["statusUpdatedAt"] as? Double ?? 0)
            return Chat(key: "claude:" + id, agent: "Claude", title: title, state: state,
                        link: host.map { "claude://code/continue?session=" + $0 },
                        seen: since > 0 && (info?.focused ?? 0) >= since,
                        focused: info?.focused ?? 0,
                        project: projectName(info?.folder ?? s["cwd"] as? String ?? ""))
        }
    }
}

// MARK: - Gemini (Antigravity)

func query(_ path: String, _ sql: String) -> [[String]] {
    // База в режиме WAL без файла -wal открывается только как immutable.
    let hasWal = FileManager.default.fileExists(atPath: path + "-wal")
    let uri = URL(fileURLWithPath: path).absoluteString + (hasWal ? "?mode=ro" : "?immutable=1")
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
    sqlite3_busy_timeout(db, 200)
    var st: OpaquePointer?
    defer { sqlite3_finalize(st) }
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
    var rows: [[String]] = []
    while sqlite3_step(st) == SQLITE_ROW {
        rows.append((0..<sqlite3_column_count(st)).map { i in
            sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
        })
    }
    return rows
}

final class GeminiSource {
    private let root = home + "/.gemini/antigravity"
    private var active: Set<String> = []
    private var summaryCache: ([Stamp], [[String]])?
    private var stepsCache: [String: ([Stamp], Set<String>)] = [:]
    private var notes: [String: (Stamp, String)] = [:]

    private func stamps(_ db: String) -> [Stamp] { [stamp(db), stamp(db + "-wal")] }

    private func recentlyWritten(_ db: String) -> Bool {
        let limit = Date().timeIntervalSince1970 - 600
        return stamps(db).contains { $0.mtime > limit }
    }

    private func summaryRows() -> [[String]] {
        let db = root + "/conversation_summaries.db"
        let now = stamps(db)
        if let hit = summaryCache, hit.0 == now { return hit.1 }
        let rows = query(db, """
            select conversation_id, title, substr(preview, 1, 120), status, not_fully_idle, workspace_uris
            from conversation_summaries where parent_conversation_id = ''
            order by last_modified_time desc limit 30
            """)
        // Пустой ответ от занятой базы не кэшируем.
        if rows.isEmpty { return summaryCache?.1 ?? [] }
        summaryCache = (now, rows)
        return rows
    }

    private func recentSteps(_ id: String) -> Set<String> {
        let db = "\(root)/conversations/\(id).db"
        let now = stamps(db)
        if let hit = stepsCache[id], hit.0 == now { return hit.1 }
        let rows = query(db, "select status from steps order by idx desc limit 20")
        if rows.isEmpty { return stepsCache[id]?.1 ?? [] }
        let value = Set(rows.map { $0[0] })
        stepsCache[id] = (now, value)
        return value
    }

    private func annotation(_ id: String) -> String {
        let path = "\(root)/annotations/\(id).pbtxt"
        let now = stamp(path)
        if let hit = notes[id], hit.0 == now { return hit.1 }
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        notes[id] = (now, text)
        return text
    }

    private func viewedAt(_ id: String) -> Double {
        let text = annotation(id)
        guard let start = text.range(of: "last_user_view_time:{seconds:") else { return 0 }
        return Double(text[start.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    private func annotationTitle(_ id: String) -> String? {
        let text = annotation(id)
        guard let start = text.range(of: "title:\""),
              let end = text[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(text[start.upperBound..<end])
    }

    // workspace_uris: JSON-массив вида ["file:///путь"].
    private func workspace(_ uris: String) -> String? {
        guard let list = (try? JSONSerialization.jsonObject(with: Data(uris.utf8))) as? [String],
              let url = list.first.flatMap(URL.init(string:)) else { return nil }
        return projectName(url.path)
    }

    func poll() -> [Chat] {
        let rows = summaryRows()
        var summaries: [String: [String]] = [:]
        for row in rows { summaries[row[0]] = row }
        // Новый диалог может появиться в conversations раньше, чем в сводке.
        var ids = Set(summaries.keys)
        for path in list(root + "/conversations") where path.hasSuffix(".db") && recentlyWritten(path) {
            ids.insert(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        }
        return ids.compactMap { id in
            let row = summaries[id]
            let db = "\(root)/conversations/\(id).db"
            // Коды CortexStepStatus: 1 pending, 2 running, 8 generating, 9 waiting.
            let steps = recentlyWritten(db) || active.contains(id) ? recentSteps(id) : []
            let summaryBusy = row.map { $0[3].hasSuffix("RUNNING") || $0[4] == "1" } ?? false
            let state: State = steps.contains("9") ? .waiting
                : summaryBusy || !steps.isDisjoint(with: ["1", "2", "8"]) ? .running : .idle
            if state == .idle { active.remove(id) } else { active.insert(id) }
            // Диалог без сводки и без активности: это дочерний или старый, пропускаем.
            if row == nil && state == .idle { return nil }
            let title = [row?[1], annotationTitle(id), row?[2]]
                .compactMap { $0 }.first { !$0.isEmpty } ?? "Новый чат"
            let written = stamps(db).map(\.mtime).max() ?? 0
            return Chat(key: "gemini:" + id, agent: "Gemini", title: title, state: state,
                        seen: state != .running && viewedAt(id) >= written.rounded(.down),
                        project: row.flatMap { workspace($0[5]) })
        }
    }
}

// MARK: - Отслеживание переходов

struct Event {
    let chat: Chat
    let done: Bool
}

// Событие объявляется, только когда новое состояние продержалось несколько секунд:
// между шагами агент на мгновение выглядит свободным.
final class Tracker {
    private struct Seen { var reported: State; var candidate: State; var since: Date }
    private var seen: [String: Seen] = [:]
    // Когда истечёт ближайшая выдержка: к этому моменту нужна повторная проверка.
    private(set) var nextDue: Date?

    func update(_ chats: [Chat]) -> [Event] {
        let now = Date()
        var events: [Event] = []
        nextDue = nil
        for chat in chats {
            guard var s = seen[chat.key] else {
                seen[chat.key] = Seen(reported: chat.state, candidate: chat.state, since: now)
                continue
            }
            if chat.state != s.candidate { s.candidate = chat.state; s.since = now }
            let hold: TimeInterval = chat.state == .running ? 0 : chat.agent == "Gemini" ? 5 : 2.5
            if s.candidate != s.reported && now.timeIntervalSince(s.since) >= hold {
                if s.candidate == .waiting { events.append(Event(chat: chat, done: false)) }
                else if s.candidate == .idle { events.append(Event(chat: chat, done: true)) }
                s.reported = s.candidate
            }
            if s.candidate != s.reported {
                let due = s.since.addingTimeInterval(hold)
                nextDue = min(nextDue ?? due, due)
            }
            seen[chat.key] = s
        }
        return events
    }
}

// MARK: - Наблюдение за файлами

// FSEvents будит приложение только при изменениях, в простое оно спит.
final class Watcher {
    private var stream: FSEventStreamRef?
    private let changed: () -> Void

    init(_ paths: [String], _ changed: @escaping () -> Void) {
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
            Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue().changed()
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.7,
           FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }
}

let watchedPaths = [home + "/.claude/sessions",
                    home + "/Library/Application Support/Claude/claude-code-sessions",
                    home + "/.gemini/antigravity"]

// Опрашивает источники по сигналу от файлов, по выдержке трекера и редким страховочным таймером.
final class Monitor {
    private let claude = ClaudeSource(), gemini = GeminiSource(), tracker = Tracker()
    private var watcher: Watcher?
    private var safety: Timer?
    private var due: Timer?
    private var last = Date.distantPast
    private var scheduled = false
    private let handler: ([Chat], [Event]) -> Void

    init(_ handler: @escaping ([Chat], [Event]) -> Void) {
        self.handler = handler
        watcher = Watcher(watchedPaths) { [weak self] in self?.request() }
        // Страховка на случай пропущенного события или аварийно закрытой сессии.
        safety = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.request() }
        safety?.tolerance = 10
        poll()
    }

    // Не чаще раза в секунду, даже если файлы пишутся непрерывно.
    private func request() {
        if scheduled { return }
        scheduled = true
        let delay = max(0, 1 - Date().timeIntervalSince(last))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.scheduled = false
            self?.poll()
        }
    }

    private func poll() {
        autoreleasepool {
            last = Date()
            let chats = claude.poll() + gemini.poll()
            let events = tracker.update(chats)
            due?.invalidate()
            due = tracker.nextDue.map { date in
                Timer.scheduledTimer(withTimeInterval: max(0.2, date.timeIntervalSinceNow + 0.05),
                                     repeats: false) { [weak self] _ in self?.request() }
            }
            handler(chats, events)
        }
    }
}

// MARK: - Строка меню

func short(_ text: String, _ max: Int) -> String {
    let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
    return line.count <= max ? line : line.prefix(max - 1).trimmingCharacters(in: .whitespaces) + "…"
}

func plural(_ n: Int) -> String {
    let m10 = n % 10, m100 = n % 100
    if m10 == 1 && m100 != 11 { return "\(n) задача закрыта" }
    if (2...4).contains(m10) && !(12...14).contains(m100) { return "\(n) задачи закрыто" }
    return "\(n) задач закрыто"
}

func pill(_ text: String, _ color: NSColor) -> NSImage {
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
    let size = (text as NSString).size(withAttributes: attrs)
    let image = NSImage(size: NSSize(width: ceil(size.width) + 16, height: 20), flipped: false) { rect in
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: NSPoint(x: 8, y: (rect.height - size.height) / 2), withAttributes: attrs)
        return true
    }
    image.isTemplate = false
    return image
}

// Запись в списке недавних; хранится между перезапусками.
struct Record: Codable {
    let date: Double
    let key, agent, title: String
    let project, link: String?
    let done: Bool
}

// Сколько хранить недавние: число часов или особое значение.
let keepToday = -1, keepAlways = -2
let keepChoices = [("Не копить", 0), ("1 час", 1), ("4 часа", 4), ("До конца дня", keepToday), ("Без очистки", keepAlways)]

// Уведомление в самом значке: отметка, проект и название в две строки.
func card(_ mark: String, _ head: String, _ detail: String, _ color: NSColor, _ maxWidth: CGFloat) -> NSImage {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    func attrs(_ size: CGFloat, _ weight: NSFont.Weight, _ alpha: CGFloat = 1) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: size, weight: weight),
         .foregroundColor: NSColor.white.withAlphaComponent(alpha), .paragraphStyle: style]
    }
    let icon = attrs(12, .bold), top = attrs(10, .semibold), bottom = attrs(9, .regular, 0.9)
    let natural = max((head as NSString).size(withAttributes: top).width,
                      (detail as NSString).size(withAttributes: bottom).width)
    let width = min(maxWidth, ceil(natural) + 30)
    let image = NSImage(size: NSSize(width: width, height: 22), flipped: false) { rect in
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        let size = (mark as NSString).size(withAttributes: icon)
        (mark as NSString).draw(at: NSPoint(x: 7, y: (rect.height - size.height) / 2), withAttributes: icon)
        (head as NSString).draw(in: NSRect(x: 22, y: 9.5, width: width - 28, height: 12), withAttributes: top)
        (detail as NSString).draw(in: NSRect(x: 22, y: 0.5, width: width - 28, height: 11), withAttributes: bottom)
        return true
    }
    image.isTemplate = false
    return image
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var monitor: Monitor?
    private let menu = NSMenu()
    private var shown = ""
    private var current: Event?
    private var flashId = 0
    // Чаты, отмеченные просмотренными из самого меню.
    private var acknowledged: Set<String> = []
    private let defaults = UserDefaults.standard
    private var chats: [Chat] = []
    private var queue: [Event] = []
    private var flashing = false
    // Законченные задачи, которые ещё не открывали: пока они есть, значок горит.
    private var unread: [String: Chat] = [:]

    private let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private var today: String { dayFormat.string(from: Date()) }
    private var closed: Int {
        get { defaults.string(forKey: "day") == today ? defaults.integer(forKey: "closed") : 0 }
        set { defaults.set(today, forKey: "day"); defaults.set(newValue, forKey: "closed") }
    }
    private var sound: Bool { defaults.object(forKey: "sound") as? Bool ?? true }
    private var showRecent: Bool { defaults.bool(forKey: "showRecent") }
    private var keep: Int { defaults.object(forKey: "keepRecent") as? Int ?? keepToday }
    private var records: [Record] {
        get {
            let data = defaults.data(forKey: "recent") ?? Data()
            return fresh((try? JSONDecoder().decode([Record].self, from: data)) ?? [])
        }
        set { defaults.set(try? JSONEncoder().encode(fresh(newValue)), forKey: "recent") }
    }

    // Отсеивает записи, вышедшие за выбранный срок хранения.
    private func fresh(_ list: [Record]) -> [Record] {
        let keep = self.keep, now = Date()
        return Array(list.filter { record in
            let date = Date(timeIntervalSince1970: record.date)
            if keep == keepAlways { return true }
            if keep == keepToday { return Calendar.current.isDate(date, inSameDayAs: now) }
            return now.timeIntervalSince(date) < Double(keep) * 3600
        }.prefix(15))
    }

    // Один чат занимает одну строку с последним состоянием.
    private func remember(_ event: Event) {
        let chat = event.chat
        let record = Record(date: Date().timeIntervalSince1970, key: chat.key, agent: chat.agent,
                            title: chat.title, project: chat.project, link: chat.link, done: event.done)
        records = [record] + records.filter { $0.key != chat.key }
    }

    private func chat(_ record: Record) -> Chat {
        Chat(key: record.key, agent: record.agent, title: record.title, state: .idle,
             link: record.link, project: record.project)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        item.menu = menu
        rest()
        monitor = Monitor { [weak self] chats, events in self?.apply(chats, events) }
    }

    private var pending: [Chat] {
        chats.filter { $0.state == .waiting && !$0.seen && !acknowledged.contains($0.key) }
    }

    // Чат, который сейчас перед глазами: Claude впереди, открыт этот чат и пользователь за компьютером.
    private var onScreen: String? {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                           eventType: CGEventType(rawValue: ~0)!)
        guard NSWorkspace.shared.frontmostApplication?.localizedName == "Claude", idle < 60 else { return nil }
        return chats.filter { $0.agent == "Claude" }.max { $0.focused < $1.focused }?.key
    }

    private func apply(_ updated: [Chat], _ events: [Event]) {
        chats = updated
        // Чат снова заработал, значит старая отметка о просмотре больше не действует.
        acknowledged.subtract(chats.filter { $0.state != .waiting }.map(\.key))
        for chat in chats where chat.seen || chat.state != .idle { unread[chat.key] = nil }
        let visible = events.isEmpty ? nil : onScreen
        for event in events {
            if event.done { closed += 1 }
            remember(event)
            if event.chat.key == visible { acknowledged.insert(event.chat.key) }
            else if event.done && !event.chat.seen { unread[event.chat.key] = event.chat }
            if event.done || !event.chat.seen { queue.append(event) }
            NSLog("event %@ %@", event.done ? "done" : "waiting", event.chat.key)
        }
        next()
        rest()
    }

    private let green = NSColor(srgbRed: 0.09, green: 0.50, blue: 0.24, alpha: 1)
    private let orange = NSColor(srgbRed: 0.76, green: 0.35, blue: 0.03, alpha: 1)

    // Значок узкий, чтобы всегда помещаться. Горит, пока есть что посмотреть.
    private func rest() {
        guard !flashing, let button = item.button else { return }
        let waiting = pending.count, done = unread.count
        // Перерисовываем значок только когда что-то поменялось.
        let key = "\(closed)/\(waiting)/\(done)"
        if key == shown { return }
        shown = key
        button.toolTip = plural(closed) + " сегодня"
        if waiting + done > 0 {
            let parts = [waiting > 0 ? "● \(waiting)" : nil, done > 0 ? "✓ \(done)" : nil].compactMap { $0 }
            button.image = pill(parts.joined(separator: "  "), waiting > 0 ? orange : green)
            button.imagePosition = .imageOnly
            button.title = ""
            button.setAccessibilityLabel("Ждут ответа: \(waiting), готово и не открыто: \(done)")
        } else {
            let image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: "AgentBeacon")
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.title = closed > 0 ? " \(closed)" : ""
            button.setAccessibilityLabel(plural(closed) + " сегодня")
        }
    }

    private func next() {
        guard !flashing, !queue.isEmpty, let button = item.button else { return }
        let event = queue.removeFirst()
        flashing = true
        current = event
        shown = ""
        flashId += 1
        let id = flashId
        let agent = event.chat.agent
        let head = event.chat.project.map { agent == "Claude" ? $0 : agent + " · " + $0 }
            ?? agent + (event.done ? " · готово" : " · ждёт")
        let color = event.done ? green : orange
        let mark = event.done ? "✓" : "●"
        let width = room()
        // Пока уведомление видно, клик по нему открывает чат, а не меню.
        item.menu = nil
        button.target = self
        button.action = #selector(openCurrent)
        button.title = ""
        button.imagePosition = .imageOnly
        button.image = width < 70 ? pill(mark, color) : card(mark, head, event.chat.title, color, width)
        button.setAccessibilityLabel("\(head): \(event.chat.title), \(event.done ? "готово" : "ждёт ответа")")
        if sound { NSSound(named: event.done ? "Glass" : "Ping")?.play() }
        // Два коротких мигания, затем уведомление держится и пропадает.
        for (i, alpha) in [0.45, 1, 0.45, 1].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18 * Double(i + 1)) { button.alphaValue = alpha }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finish(id) }
    }

    // Сколько значок может занять, не сдвигая соседей и не уезжая под вырез экрана
    // (слишком широкий значок macOS просто прячет).
    private func room() -> CGFloat {
        let widest: CGFloat = 240
        guard let window = item.button?.window, let screen = window.screen,
              let limit = screen.auxiliaryTopRightArea?.minX else { return widest }
        // Левый край самого левого значка справа от выреза; слой 25 занят значками строки меню.
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let edges = list.compactMap { info -> CGFloat? in
            guard info[kCGWindowLayer as String] as? Int == 25,
                  let box = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = box["X"], let y = box["Y"], let w = box["Width"],
                  y == 0, w < 500, x >= limit else { return nil }
            return x
        }
        let free = max(0, (edges.min() ?? window.frame.minX) - limit)
        // 16 пунктов система добавляет по бокам картинки; ещё около 30 у самого выреза она
        // занимать не даёт и вместо этого прячет соседний значок (измерено).
        return min(widest, window.frame.width + free - 48)
    }

    private func finish(_ id: Int) {
        guard id == flashId, flashing else { return }
        flashing = false
        current = nil
        item.button?.action = nil
        item.menu = menu
        rest()
        next()
    }

    private func go(_ chat: Chat) {
        acknowledged.insert(chat.key)
        unread[chat.key] = nil
        shown = ""
        if let link = chat.link, let url = URL(string: link) {
            NSWorkspace.shared.open(url)
            return
        }
        let app = chat.agent == "Claude" ? "Claude" : "Antigravity"
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/\(app).app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func openCurrent() {
        guard let event = current else { return }
        go(event.chat)
        finish(flashId)
    }

    // MARK: Меню

    private func add(_ menu: NSMenu, _ title: String, _ action: Selector? = nil, _ chat: Chat? = nil) {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.representedObject = chat?.key
        menu.addItem(entry)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add(menu, "Сегодня: " + plural(closed))
        let running = chats.filter { $0.state == .running }
        let done = unread.values.sorted { $0.name < $1.name }
        for (header, group) in [("Ждут ответа", pending), ("Готово, не открыто", done), ("Работают", running)]
        where !group.isEmpty {
            menu.addItem(.separator())
            add(menu, header)
            for chat in group {
                add(menu, "\(chat.agent): \(chat.name(24, 45))", #selector(open(_:)), chat)
            }
        }
        if !pending.isEmpty || !unread.isEmpty { add(menu, "Отметить всё просмотренным", #selector(markSeen)) }
        let recent = showRecent ? records : []
        if !recent.isEmpty {
            menu.addItem(.separator())
            add(menu, "Недавние")
            let f = DateFormatter()
            for record in recent {
                let date = Date(timeIntervalSince1970: record.date)
                f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "dd.MM HH:mm"
                let mark = record.done ? "✓" : "●"
                add(menu, "\(f.string(from: date))  \(mark) \(record.agent): \(chat(record).name(24, 40))",
                    #selector(open(_:)), chat(record))
            }
        }
        menu.addItem(.separator())
        add(menu, "Настройки")
        menu.items.last?.submenu = settings()
        add(menu, "Сбросить счётчик", #selector(reset))
        add(menu, "Выйти", #selector(quit))
    }

    private func settings() -> NSMenu {
        let sub = NSMenu()
        add(sub, "Звук", #selector(toggleSound))
        sub.items.last?.state = sound ? .on : .off
        add(sub, "Запускать при входе", #selector(toggleLogin))
        sub.items.last?.state = SMAppService.mainApp.status == .enabled ? .on : .off
        sub.addItem(.separator())
        add(sub, "Показывать недавние", #selector(toggleRecent))
        sub.items.last?.state = showRecent ? .on : .off
        sub.addItem(.separator())
        add(sub, "Хранить недавние")
        for (title, hours) in keepChoices {
            add(sub, title, #selector(setKeep(_:)))
            sub.items.last?.representedObject = hours
            sub.items.last?.state = keep == hours ? .on : .off
            sub.items.last?.indentationLevel = 1
        }
        add(sub, "Очистить недавние", #selector(clearRecent))
        return sub
    }

    func menuDidClose(_ menu: NSMenu) { rest() }

    @objc private func open(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let chat = chats.first(where: { $0.key == key })
                ?? records.first(where: { $0.key == key }).map(self.chat) else { return }
        go(chat)
        rest()
    }
    @objc private func markSeen() {
        acknowledged.formUnion(pending.map(\.key))
        unread = [:]
        rest()
    }
    @objc private func toggleSound() { defaults.set(!sound, forKey: "sound") }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Не удалось изменить автозапуск"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
    @objc private func toggleRecent() { defaults.set(!showRecent, forKey: "showRecent") }
    @objc private func setKeep(_ sender: NSMenuItem) {
        guard let hours = sender.representedObject as? Int else { return }
        let old = records
        defaults.set(hours, forKey: "keepRecent")
        records = old
    }
    @objc private func clearRecent() { defaults.removeObject(forKey: "recent") }
    @objc private func reset() { closed = 0; clearRecent(); queue = []; unread = [:]; shown = ""; rest() }
    @objc private func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--dump") {
    // Диагностика: что приложение видит прямо сейчас.
    for chat in ClaudeSource().poll() + GeminiSource().poll() {
        print(chat.agent, chat.state.rawValue, chat.seen ? "seen" : "-", chat.name(24, 40), separator: " | ")
    }
    exit(0)
}

if CommandLine.arguments.contains("--watch") {
    // Диагностика: печатает события без интерфейса.
    setbuf(stdout, nil)
    let monitor = Monitor { _, events in
        for e in events {
            print(e.done ? "done" : "waiting", e.chat.agent, e.chat.name(24, 40), separator: " | ")
        }
    }
    withExtendedLifetime(monitor) { RunLoop.main.run() }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
